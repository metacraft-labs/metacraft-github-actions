#!/usr/bin/env python3
"""The consumer replay pattern: README.md, "Naming these actions by commit,
and replaying a run", and its canonical copy replay/example-workflow.yml.

Checks that

* the README quotes the example's `# BEGIN mga-ref` .. `# END mga-ref` block
  byte for byte, so a consumer copying either copies the same thing;
* the example declares the `mga-ref` dispatch input with default `dev`,
  checks this repository out at `inputs.mga-ref || 'dev'` into `.mga` without
  persisting credentials, and runs only actions that exist here from `.mga`;
* no action of this repository runs another one of this repository by a
  ref other than a full commit, which would resolve at replay time instead
  of at mga-ref;
* the steps before that checkout, run by bash, accept `dev` and a full commit
  id and refuse every other value, and an empty input means `dev`;
* the report step, run by bash against a real checkout of this repository at
  HEAD (what actions/checkout leaves in `.mga`), prints
  `mga-ref '<ref>' (SHA:<HEAD>)`, writes the replay line to the step summary,
  refuses a checkout that is not at a requested full SHA or whose commit is
  on neither `dev` nor `agents`, and excludes
  `/.mga/` from the caller's `git status` exactly once;
* the `grep -oE` pattern the README documents extracts the same SHA from the
  report line and from the runner's real `Download action repository` line,
  and not from the lines of nested actions pinned by commit.

It needs only the HEAD commit, so it runs in a depth-1 checkout.
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
EXAMPLE = HERE / 'example-workflow.yml'
README = REPO / 'README.md'

BEGIN = '# BEGIN mga-ref\n'
END = '# END mga-ref\n'
CHECKOUT_REF = "${{ inputs.mga-ref || 'dev' }}"

# The README's extraction pattern, as given to `grep -oE`.
README_GREP = re.compile(r'''grep -oE "([^"]+)"''')

# An action's `uses:` of another action of this repository, and its ref.
NESTED_USE = re.compile(
    r'(?m)^\s+(?:- )?uses: metacraft-labs/metacraft-github-actions/'
    r'[A-Za-z0-9_-]+@(\S+)\s*$')

# Real lines from metacraft-labs/gosti run 46415156918, job 141835927282
# (Set up job, 2026-11-30): the `@dev` resolution and a nested action that
# setup-dev-env pins by commit.
RUNNER_DEV_LINE = (
    "2026-11-30T12:05:05.3210251Z Download action repository "
    "'metacraft-labs/metacraft-github-actions@dev' "
    "(SHA:dd913dd7278ffbba3db809ca19d2c3c43970f70e)")
RUNNER_PINNED_LINE = (
    "2026-11-30T12:05:07.9390062Z Download action repository "
    "'metacraft-labs/metacraft-github-actions@be69c8205369c2cab7dae04d83edc145634e7273' "
    "(SHA:be69c8205369c2cab7dae04d83edc145634e7273)")


def block(text: str, where: str) -> str:
    """The mga-ref block, dedented: the README's copy is at the indentation
    prettier gives a fenced YAML block, the example's at a step's."""
    begin = re.search(r'(?m)^ *# BEGIN mga-ref\n', text)
    if begin is None:
        raise AssertionError(f'{where} has no mga-ref block')
    end = re.compile(r'(?m)^ *# END mga-ref\n').search(text, begin.end())
    if end is None:
        raise AssertionError(f'{where} has an unterminated mga-ref block')
    if re.compile(r'(?m)^ *# BEGIN mga-ref$').search(text, end.end()):
        raise AssertionError(f'{where} has more than one mga-ref block')
    snippet = textwrap.dedent(text[begin.start():end.end()])
    # prettier puts a blank line between a block scalar and a comment that
    # follows it at a lower indentation in a Markdown fence, and not in a
    # YAML file.
    return re.sub(r'\n\n+(?=# END mga-ref\n\Z)', '\n', snippet)


def step(snippet: str, name: str) -> str:
    """The text of the step called `name`, up to the next step."""
    parts = re.split(r'(?m)^(?=- name: )', snippet)
    for part in parts:
        if part.startswith(f'- name: {name}\n'):
            return part
    raise AssertionError(f'no step {name!r}')


def run_body(step_text: str) -> str:
    body = step_text.split('  run: |\n', 1)[1]
    lines = []
    for line in body.splitlines(keepends=True):
        if line.strip() and not line.startswith('    '):
            break
        lines.append(line[4:] if line.strip() else '\n')
    return ''.join(lines)


def git(*args: str, cwd: Path | None = None) -> str:
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    return subprocess.run(['git', *args], cwd=cwd, env=env, text=True,
                          capture_output=True, check=True, timeout=60).stdout.strip()


class Snippet(unittest.TestCase):
    def setUp(self):
        self.example = EXAMPLE.read_text()
        self.snippet = block(self.example, str(EXAMPLE))

    def test_readme_quotes_the_example_exactly(self):
        self.assertEqual(block(README.read_text(), str(README)), self.snippet)

    def test_readme_quotes_the_dispatch_input(self):
        inputs = self.example.split('  workflow_dispatch:\n', 1)[1].split('\njobs:', 1)[0]
        self.assertIn('  workflow_dispatch:\n' + inputs.rstrip('\n') + '\n', README.read_text())

    def test_dispatch_input_defaults_to_dev(self):
        decl = self.example.split('  workflow_dispatch:\n', 1)[1].split('\njobs:', 1)[0]
        self.assertRegex(decl, r'(?m)^      mga-ref:\n')
        self.assertRegex(decl, r'(?m)^        type: string$')
        self.assertRegex(decl, r'(?m)^        default: dev$')

    def test_checkout_step(self):
        text = step(self.snippet, 'Check out metacraft-github-actions at mga-ref')
        self.assertIn('  uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0\n', text)
        self.assertIn('    repository: metacraft-labs/metacraft-github-actions\n', text)
        self.assertIn(f'    ref: {CHECKOUT_REF}\n', text)
        self.assertIn('    path: .mga\n', text)
        self.assertIn('    persist-credentials: false\n', text)
        # The report step finds the commit in the branches' history.
        self.assertIn('    fetch-depth: 0\n', text)

    def test_report_reads_the_same_ref_through_the_environment(self):
        text = step(self.snippet, 'Report the metacraft-github-actions revision')
        self.assertIn(f'    MGA_REF: {CHECKOUT_REF}\n', text)
        # The input reaches the script only through the environment, never as
        # interpolated shell text.
        self.assertNotIn('${{', run_body(text))

    def test_every_step_reads_the_same_default(self):
        # An empty input is the default: `''` is false in an expression.
        self.assertEqual(self.snippet.count('inputs.mga-ref'), 3)
        self.assertEqual(self.snippet.count(CHECKOUT_REF), 3)

    def test_local_uses_name_actions_of_this_repository(self):
        local = re.findall(r'(?m)^\s+(?:- )?uses: \./\.mga/([A-Za-z0-9_-]+)\s*$', self.example)
        self.assertIn('setup-reprobuild', local)
        self.assertIn('setup-dev-env', local)
        for name in local:
            self.assertTrue((REPO / name / 'action.yml').is_file(), name)
        self.assertNotRegex(self.example, r'metacraft-labs/metacraft-github-actions/[A-Za-z0-9_-]+@')
        self.assertLess(self.example.index('# END mga-ref'), self.example.index('uses: ./.mga/'))

    def test_actions_here_run_this_repository_only_by_commit(self):
        # A replay runs the actions from `.mga` at mga-ref. An action that
        # runs another action of this repository by a ref such as `@dev`
        # would run that one at whatever the ref names at replay time, so
        # every such nested use must name a full commit.
        found = 0
        for manifest in sorted(REPO.glob('*/action.yml')):
            for ref in NESTED_USE.findall(manifest.read_text()):
                found += 1
                where = manifest.relative_to(REPO)
                self.assertRegex(
                    ref, r'^[0-9a-f]{40}$',
                    f'{where} runs an action of this repository at {ref!r}')
        self.assertGreater(found, 0)

    def test_callers_checkout_comes_first(self):
        first = self.example.index('      - uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0\n')
        self.assertLess(first, self.example.index('# BEGIN mga-ref'))


class RefCheck(unittest.TestCase):
    """The block's own steps before its checkout, run by bash."""

    COMMIT = '0123456789abcdef0123456789abcdef01234567'

    def setUp(self):
        self.snippet = block(EXAMPLE.read_text(), str(EXAMPLE))
        before = self.snippet.split('- name: Check out metacraft-github-actions at mga-ref\n', 1)[0]
        steps = re.split(r'(?m)^(?=- name: )', before)
        self.bodies = [run_body(part) for part in steps if '  run: |\n' in part]

    def check(self, ref: str) -> tuple[bool, str]:
        """Whether the job reaches the checkout with this value, and the log."""
        log = ''
        for body in self.bodies:
            self.assertNotIn('${{', body)
            result = subprocess.run(['bash', '-c', body], env={**os.environ, 'MGA_REF': ref},
                                    text=True, capture_output=True, timeout=60)
            log += result.stdout
            if result.returncode != 0:
                return False, log
        return True, log

    def test_dev_and_a_full_commit_id_pass(self):
        for ref in ('dev', self.COMMIT):
            with self.subTest(ref=ref):
                self.assertEqual(self.check(ref), (True, ''))

    def test_every_other_value_is_refused(self):
        for ref in ('agents', 'main', 'feature/x', 'v1.2.3', 'refs/heads/dev', 'DEV', 'dev ', ' dev',
                    'dev\n', self.COMMIT[:7], self.COMMIT[:39], self.COMMIT + '0', self.COMMIT.upper(),
                    self.COMMIT[:39] + 'F', self.COMMIT[:39] + 'g', self.COMMIT + ' ', ' ' + self.COMMIT,
                    self.COMMIT + '\n', 'x\n' + self.COMMIT, '', ' ', '*'):
            with self.subTest(ref=ref):
                passed, log = self.check(ref)
                self.assertFalse(passed)
                self.assertIn("::error::mga-ref must be 'dev' or a full commit id", log)

    def test_the_message_is_one_line(self):
        # A line of the value must not reach the runner as a command.
        passed, log = self.check('x\n::add-mask::y')
        self.assertFalse(passed)
        self.assertEqual(log.count('\n'), 1, log)
        self.assertTrue(log.startswith('::error::'), log)


class ReportStep(unittest.TestCase):
    """The report step's bash against a real checkout of this repository."""

    def setUp(self):
        self.body = run_body(step(block(EXAMPLE.read_text(), str(EXAMPLE)),
                                  'Report the metacraft-github-actions revision'))
        self.head = git('rev-parse', 'HEAD', cwd=REPO)
        self.tmp = Path(tempfile.mkdtemp(prefix='mga-replay-'))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.workspace = self.tmp / 'workspace'
        self.workspace.mkdir()
        git('init', '--quiet', cwd=self.workspace)
        # What actions/checkout leaves at `.mga`: this repository's HEAD.
        mga = self.workspace / '.mga'
        git('init', '--quiet', str(mga))
        git('fetch', '--quiet', '--depth', '1', str(REPO), self.head, cwd=mga)
        git('-c', 'advice.detachedHead=false', 'checkout', '--quiet', '--detach', 'FETCH_HEAD', cwd=mga)
        self.mga = mga
        self.branches(dev=self.head)
        self.summary = self.tmp / 'summary.md'

    def branches(self, **at: str) -> None:
        """The remote branches that the whole-history checkout leaves."""
        for name in ('dev', 'agents', 'feature'):
            ref = f'refs/remotes/origin/{name}'
            if name in at:
                git('update-ref', ref, at[name], cwd=self.mga)
            else:
                git('update-ref', '-d', ref, cwd=self.mga)

    def commit(self, *parents: str) -> str:
        args = [arg for parent in parents for arg in ('-p', parent)]
        return git(
            '-c', 'user.name=test', '-c', 'user.email=test@example.org',
            '-c', 'commit.gpgsign=false', 'commit-tree', *args, '-m', 'test',
            f'{self.head}^{{tree}}', cwd=self.mga)

    def report(self, ref: str) -> subprocess.CompletedProcess[str]:
        env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
        env.update(MGA_REF=ref, GITHUB_STEP_SUMMARY=str(self.summary))
        return subprocess.run(['bash', '-c', self.body], cwd=self.workspace, env=env,
                              text=True, capture_output=True, timeout=60)

    def test_checked_out_actions_exist(self):
        for name in ('setup-reprobuild', 'setup-dev-env'):
            self.assertTrue((self.workspace / '.mga' / name / 'action.yml').is_file(), name)

    def test_dev_reports_the_checked_out_commit(self):
        result = self.report('dev')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"metacraft-github-actions: mga-ref 'dev' (SHA:{self.head})", result.stdout)
        self.assertIn(f'replay with mga-ref={self.head}', self.summary.read_text())

    def test_requested_sha_matches(self):
        result = self.report(self.head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"mga-ref '{self.head}' (SHA:{self.head})", result.stdout)

    def test_other_sha_is_refused(self):
        other = 'f' * 40 if self.head != 'f' * 40 else 'e' * 40
        result = self.report(other)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'.mga is at {self.head}, not the requested {other}', result.stdout)

    def test_a_commit_in_the_history_of_either_branch_passes(self):
        later, unrelated = self.commit(self.head), self.commit()
        for at in (
            {'dev': later, 'agents': unrelated},
            {'dev': unrelated, 'agents': later},
            {'agents': self.head},
        ):
            with self.subTest(at=at):
                self.branches(**at)
                result = self.report(self.head)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_commit_on_neither_branch_is_refused(self):
        unrelated = self.commit()
        for at in ({'dev': unrelated, 'agents': unrelated}, {'dev': unrelated, 'feature': self.head}, {}):
            with self.subTest(at=at):
                self.branches(**at)
                result = self.report(self.head)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f'::error::mga-ref {self.head} is on neither dev nor agents', result.stdout)
                self.assertNotIn('(SHA:', result.stdout)
                self.assertFalse(self.summary.exists())

    def test_a_tag_does_not_stand_in_for_a_branch(self):
        unrelated = self.commit()
        for prefix in ('origin', 'refs/remotes/origin'):
            tags = [f'refs/tags/{prefix}/{name}' for name in ('dev', 'agents')]
            for tag in tags:
                git('update-ref', tag, self.head, cwd=self.mga)
            for at in ({'dev': unrelated, 'agents': unrelated}, {'dev': unrelated}, {}):
                with self.subTest(prefix=prefix, at=at):
                    self.branches(**at)
                    self.assertNotEqual(self.report(self.head).returncode, 0)
            for tag in tags:
                git('update-ref', '-d', tag, cwd=self.mga)

    def test_checkout_is_excluded_from_git_status_once(self):
        for _ in range(2):
            self.assertEqual(self.report('dev').returncode, 0)
        exclude = (self.workspace / '.git' / 'info' / 'exclude').read_text()
        self.assertEqual(exclude.splitlines().count('/.mga/'), 1)
        self.assertEqual(git('status', '--porcelain', cwd=self.workspace), '')

    def test_workspace_that_is_not_a_repository(self):
        shutil.rmtree(self.workspace / '.git')
        env_ceiling = {'GIT_CEILING_DIRECTORIES': str(self.tmp)}
        env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
        env.update(env_ceiling, MGA_REF='dev', GITHUB_STEP_SUMMARY=str(self.summary))
        result = subprocess.run(['bash', '-c', self.body], cwd=self.workspace, env=env,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'(SHA:{self.head})', result.stdout)

    def test_readme_grep_extracts_the_sha_to_replay(self):
        pattern = README_GREP.search(README.read_text())
        self.assertIsNotNone(pattern)
        report = self.report('dev').stdout
        log = '\n'.join([RUNNER_DEV_LINE, RUNNER_PINNED_LINE, report])
        found = subprocess.run(
            ['grep', '-oE', pattern.group(1)], input=log,
            text=True, capture_output=True, check=True).stdout.splitlines()
        shas = sorted(re.search(r'\(SHA:([0-9a-f]{40})\)', line).group(1) for line in found)
        self.assertEqual(shas, sorted(['dd913dd7278ffbba3db809ca19d2c3c43970f70e', self.head]))


if __name__ == '__main__':
    unittest.main()

"""The compatibility link at the old `.reprobuild-src`, and its Git exclude.

Property protected: when the source route ran, the workspace directory's
`.reprobuild-src` (the consumer's checkout in the default layout) is a link to
the checkout under RUNNER_TEMP, so workflows that read
`$GITHUB_WORKSPACE/.reprobuild-src` keep working, and the consumer's
`git status --porcelain` is unchanged because the link is excluded in the
repository that contains it. A stale or dangling link from an earlier job is
replaced; a real directory or file there is refused and left untouched. The
step's `published-directory` output is the link, the spelling the build steps
put on PATH and in REPROBUILD_NIX_DAEMON_BIN, and the checkout itself only
when there is no workspace directory to link from.

What runs: the step `Link the source checkout where it used to be`, its real
body with the environment its `env:` block gives it, evaluated from a table of
the values the roots step produces. PATH holds only bash, git, rm, ln and
mkdir, as on a self-hosted macOS runner without coreutils.
"""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ACTION = HERE / 'action.yml'
STEP = 'Link the source checkout where it used to be'
EXPR = re.compile(r'\$\{\{\s*(.*?)\s*\}\}')


def step_lines(name):
    lines = ACTION.read_text().splitlines()
    start = lines.index('    - name: ' + name)
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].startswith('    - name: ')), len(lines))
    return lines[start:end]


def step_field(name, key):
    prefix = '      ' + key + ': '
    return next(line[len(prefix):] for line in step_lines(name) if line.startswith(prefix))


def step_env(name):
    lines = step_lines(name)
    start = lines.index('      env:')
    env = {}
    for line in lines[start + 1:]:
        if not line.startswith('        ') or line.startswith('         '):
            break
        k, _, v = line.strip().partition(': ')
        env[k] = v
    return env


def evaluate(text, context):
    def one(match):
        if match.group(1) not in context:
            raise AssertionError(f'expression not in the test table: {match.group(1)}')
        return context[match.group(1)]
    return EXPR.sub(one, text)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kwargs)


class ReprobuildSourceLink(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='rb-source-link-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        config = self.root / 'gitconfig'
        config.touch()
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(('GIT_', 'GITHUB_', 'MCL_', 'RUNNER_'))}
        # The ceiling keeps a scratch directory from being taken for part of
        # a repository that happens to contain the temporary directory.
        self.env.update(GIT_CONFIG_GLOBAL=str(config), GIT_CONFIG_NOSYSTEM='1', LC_ALL='C',
                        GIT_CEILING_DIRECTORIES=str(self.root))
        self.commit = ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                        '-c', 'commit.gpgsign=false', 'commit', '-q', '-m']
        work = self.root / 'work'
        self.consumer = work / 'app' / 'app'
        self.make_repo(self.consumer)
        self.runner_temp = work / '_temp'
        self.source_root = self.runner_temp / 'rbsrc'
        self.source = self.source_root / '.reprobuild-src'
        (self.source / 'apps').mkdir(parents=True)
        (self.source / 'repro.lock').write_text('locked\n')
        (self.source_root / 'runquota').mkdir()
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.github_output = self.root / 'github-output'
        for tool in ('bash', 'git', 'rm', 'ln', 'mkdir'):
            (self.tools / tool).symlink_to(shutil.which(tool))

    def make_repo(self, path):
        path.mkdir(parents=True, exist_ok=True)
        run('git', 'init', '-q', '-b', 'agents', str(path), env=self.env)
        (path / 'README').write_text('consumer\n')
        run('git', '-C', str(path), 'add', '.', env=self.env)
        run('git', '-C', str(path), *self.commit, 'consumer', env=self.env)

    def run_step(self, workspace=None, check=True, extra_env=None):
        workspace = workspace or self.consumer
        context = {'steps.roots.outputs.workspace-directory': str(workspace),
                    'steps.roots.outputs.source-root': str(self.source_root)}
        self.github_output.write_text('')
        env = dict(self.env, GITHUB_ACTION_PATH=str(HERE), GITHUB_WORKSPACE=str(self.consumer),
                    RUNNER_TEMP=str(self.runner_temp), PATH=str(self.tools),
                    GITHUB_OUTPUT=str(self.github_output), **(extra_env or {}))
        for key, value in step_env(STEP).items():
            env[key] = evaluate(value, context)
        result = subprocess.run(['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail',
                                  '-c', step_field(STEP, 'run')],
                                cwd=self.consumer, env=env, text=True,
                                capture_output=True, timeout=60)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def published(self):
        outputs = [line.partition('=') for line in self.github_output.read_text().splitlines()]
        values = [value for name, _, value in outputs if name == 'published-directory']
        self.assertEqual(len(values), 1, outputs)
        return values[0]

    def exclude_lines(self, repo):
        path = run('git', '-C', str(repo), 'rev-parse', '--path-format=absolute',
                    '--git-path', 'info/exclude', env=self.env).stdout.strip()
        return Path(path).read_text().splitlines()

    def status(self, repo, *extra):
        return run('git', '-C', str(repo), 'status', '--porcelain', '--untracked-files=all',
                   *extra, env=self.env).stdout

    def assert_linked(self, link):
        self.assertTrue(link.is_symlink(), link)
        self.assertEqual(link.resolve(), self.source.resolve())
        # (a) A consumer reading the old path reads the source checkout.
        self.assertEqual((link / 'repro.lock').read_text(), 'locked\n')

    def test_step_runs_only_on_the_source_route(self):
        self.assertEqual(step_field(STEP, 'if'),
                          "${{ steps.decide.outputs.need-source == 'true' }}")
        names = [line[len('    - name: '):] for line in ACTION.read_text().splitlines()
                  if line.startswith('    - name: ')]
        # After the clone it links, before the long build.
        self.assertLess(names.index('Clone reprobuild source'), names.index(STEP))
        self.assertLess(names.index(STEP), names.index('Build repro CLI (Linux/macOS)'))
        self.assertLess(names.index(STEP), names.index('Build repro CLI (Windows)'))
        # The build steps read its output by this id.
        self.assertEqual(step_field(STEP, 'id'), 'link')

    def test_link_exclude_and_clean_status_across_two_runs(self):
        self.run_step()
        self.run_step()
        link = self.consumer / '.reprobuild-src'
        self.assert_linked(link)
        # The build publishes build/bin through the link, as it was spelled
        # before the checkout moved.
        self.assertEqual(self.published(), str(link))
        # (b) Excluded exactly once after two runs.
        self.assertEqual(self.exclude_lines(self.consumer).count('/.reprobuild-src'), 1)
        # (c) Not untracked; the only ignored entry is the link; no sibling.
        self.assertEqual(self.status(self.consumer), '')
        self.assertEqual(self.status(self.consumer, '--ignored'), '!! .reprobuild-src\n')
        self.assertFalse((self.consumer / 'runquota').exists())
        self.assertEqual(sorted(p.name for p in self.consumer.iterdir()),
                          ['.git', '.reprobuild-src', 'README'])

    def test_stale_link_is_replaced(self):
        # (d) A link to another directory, as an earlier job may have left.
        elsewhere = self.root / 'old-rbsrc' / '.reprobuild-src'
        elsewhere.mkdir(parents=True)
        (elsewhere / 'keep').write_text('other\n')
        (self.consumer / '.reprobuild-src').symlink_to(elsewhere)
        result = self.run_step()
        self.assertIn('links to another directory', result.stdout)
        self.assert_linked(self.consumer / '.reprobuild-src')
        self.assertEqual((elsewhere / 'keep').read_text(), 'other\n')

    def test_dangling_link_is_replaced(self):
        # (e) The RUNNER_TEMP an earlier job linked to has been emptied.
        (self.consumer / '.reprobuild-src').symlink_to(self.root / 'gone' / '.reprobuild-src')
        result = self.run_step()
        self.assertIn('dangling link', result.stdout)
        self.assert_linked(self.consumer / '.reprobuild-src')

    def test_real_directory_is_refused_and_left_alone(self):
        # (f) A directory this action did not make: an old clone, or work.
        real = self.consumer / '.reprobuild-src'
        (real / 'sub').mkdir(parents=True)
        (real / 'sub' / 'work.txt').write_text('mine\n')
        result = self.run_step(check=False)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('::error::', result.stderr)
        self.assertEqual(self.github_output.read_text(), '')
        self.assertIn('is a directory, not a link', result.stderr)
        self.assertIn('Nothing was deleted', result.stderr)
        self.assertFalse(real.is_symlink())
        self.assertEqual((real / 'sub' / 'work.txt').read_text(), 'mine\n')
        self.assertEqual(sorted(str(p.relative_to(real)) for p in real.rglob('*')),
                          ['sub', 'sub/work.txt'])

    def test_real_file_is_refused_and_left_alone(self):
        real = self.consumer / '.reprobuild-src'
        real.write_text('a file\n')
        result = self.run_step(check=False)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('is a file, not a link', result.stderr)
        self.assertEqual(real.read_text(), 'a file\n')

    def test_correct_link_is_kept(self):
        # (g) The link of an earlier run of this job.
        link = self.consumer / '.reprobuild-src'
        link.symlink_to(self.source)
        before = os.lstat(link)
        result = self.run_step()
        self.assertIn('kept', result.stdout)
        self.assertEqual(self.published(), str(link))
        after = os.lstat(link)
        self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
        self.assert_linked(link)

    def test_worktree_checkout_gets_the_exclude_in_its_common_directory(self):
        # (h) `.git` is a file: actions/checkout of a worktree-style layout.
        main = self.root / 'main'
        self.make_repo(main)
        worktree = self.root / 'work' / 'wt' / 'wt'
        run('git', '-C', str(main), 'worktree', 'add', '-q', '-b', 'wt', str(worktree),
            env=self.env)
        self.assertTrue((worktree / '.git').is_file())
        self.run_step(workspace=worktree)
        self.assert_linked(worktree / '.reprobuild-src')
        self.assertIn('/.reprobuild-src', (main / '.git' / 'info' / 'exclude').read_text().splitlines())
        self.assertEqual(self.status(worktree), '')
        self.assertEqual(self.status(main), '')

    def test_submodule_gets_the_exclude_in_its_modules_directory(self):
        superproject = self.root / 'super'
        self.make_repo(superproject)
        run('git', '-c', 'protocol.file.allow=always', '-C', str(superproject), 'submodule',
            'add', '-q', str(self.consumer), 'sub', env=self.env)
        sub = superproject / 'sub'
        self.assertTrue((sub / '.git').is_file())
        self.run_step(workspace=sub)
        self.assert_linked(sub / '.reprobuild-src')
        modules = superproject / '.git' / 'modules' / 'sub' / 'info' / 'exclude'
        self.assertIn('/.reprobuild-src', modules.read_text().splitlines())
        self.assertEqual(self.status(sub), '')

    def test_workspace_below_the_top_level_anchors_the_pattern_there(self):
        workspace = self.consumer / 'sdk'
        workspace.mkdir()
        self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertIn('/sdk/.reprobuild-src', self.exclude_lines(self.consumer))
        self.assertEqual(self.status(self.consumer), '')

    def test_workspace_outside_git_gets_a_link_and_no_exclude(self):
        workspace = self.root / 'plain'
        workspace.mkdir()
        result = self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertIn('not inside a Git checkout', result.stdout)
        self.assertNotIn('/.reprobuild-src', self.exclude_lines(self.consumer))

    def test_without_a_workspace_directory_the_checkout_is_published(self):
        result = self.run_step(workspace=self.root / 'missing')
        self.assertIn('no compatibility link is made', result.stdout)
        self.assertEqual(self.published(), str(self.source))

    def test_exclude_without_a_final_newline_is_not_joined(self):
        exclude = self.consumer / '.git' / 'info' / 'exclude'
        exclude.write_text('# mine\n*.tmp')
        self.run_step()
        self.assertEqual(exclude.read_text().splitlines()[-2:], ['*.tmp', '/.reprobuild-src'])

    def test_glob_characters_and_spaces_in_the_prefix_are_literal(self):
        # An exclude line is a glob: an unescaped `[1]` matches `1`, not `[1]`.
        workspace = self.consumer / 'my sdk [1] *?'
        workspace.mkdir()
        self.run_step(workspace=workspace)
        self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertEqual(self.exclude_lines(self.consumer).count(
            '/my sdk \\[1] \\*\\?/.reprobuild-src'), 1)
        self.assertEqual(self.status(self.consumer), '')

    def test_inherited_git_dir_does_not_redirect_the_exclude(self):
        # A GIT_DIR or GIT_WORK_TREE in the job names another repository.
        other = self.root / 'other'
        self.make_repo(other)
        self.run_step(extra_env={'GIT_DIR': str(other / '.git'), 'GIT_WORK_TREE': str(other)})
        self.assert_linked(self.consumer / '.reprobuild-src')
        self.assertIn('/.reprobuild-src', self.exclude_lines(self.consumer))
        self.assertNotIn('/.reprobuild-src', self.exclude_lines(other))
        self.assertEqual(self.status(self.consumer), '')

    def test_windows_tools_on_a_linux_path_make_a_symlink(self):
        # WSL's interop puts powershell.exe and cmd.exe on a Linux PATH, where
        # there is no cygpath and no junction.
        for tool in ('powershell.exe', 'cmd.exe'):
            stub = self.tools / tool
            stub.write_text('#!/bin/sh\necho "$0 must not run" >&2\nexit 1\n')
            stub.chmod(0o755)
        result = self.run_step()
        self.assertNotIn('must not run', result.stderr)
        self.assert_linked(self.consumer / '.reprobuild-src')


if __name__ == '__main__':
    unittest.main()

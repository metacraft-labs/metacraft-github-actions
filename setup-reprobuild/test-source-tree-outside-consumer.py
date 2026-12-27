"""A source build leaves the consumer's checkout exactly as it found it.

Property protected: on the source route, setup-reprobuild clones the
Reprobuild checkout (`.reprobuild-src`) and the siblings it is built against
(RunQuota; on Windows the env.ps1 list) into one directory under RUNNER_TEMP,
never into the consumer's checkout or the workspace directory, and builds
from there. After the clone, link, provisioning and build steps the
consumer's `git status --porcelain` is empty, and the only entry
`--ignored` adds is `.reprobuild-src`: a compatibility link to the checkout
under RUNNER_TEMP, excluded in the consumer's `info/exclude`, for workflows
that still read `$GITHUB_WORKSPACE/.reprobuild-src`. No sibling is linked
into the checkout.

Regression test for isonim-freya PR #8, run 47549002122: with the default
`workspace-directory: .` the workspace directory IS the consumer's checkout,
RunQuota was cloned into it as `runquota/`, and isonim-freya's
`test_no_legacy_isonim_apis`, which scans the repository's files, failed on
`runquota/docs/book-isonim/tests/test_no_legacy_apis.nim` on linux-arm64 and
macos-arm64, the two legs that built Reprobuild from source.

What runs, and what stands in: the steps `Resolve explicit checkout and SDK
roots`, `Clone reprobuild source`, `Link the source checkout where it used
to be` and `Build repro CLI (Linux/macOS)` run their real bodies with the
environment their `env:` blocks give them, and
`reprobuild-provision`'s real script runs with the inputs this action's
`with:` block passes it. Expressions are evaluated from a table of the values
the earlier steps produced; an expression the table lacks fails the test, so
a step that starts reading another value is noticed. Local Git repositories
stand in for github.com through URL rewrites. `nix` is a stand-in that
records its arguments and runs the `--command` script in a fake dev shell,
as in test-source-build-env.py: a real `nix develop` is a 30-minute build.
"""

import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ACTION = HERE / 'action.yml'
PROVISION = HERE.parent / 'reprobuild-provision'
EXPR = re.compile(r'\$\{\{\s*(.*?)\s*\}\}')


def step_lines(name):
    lines = ACTION.read_text().splitlines()
    start = lines.index('    - name: ' + name)
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].startswith('    - name: ')), len(lines))
    return lines[start:end]


def step_body(name):
    lines = step_lines(name)
    single = [line for line in lines if line.startswith('      run: ') and line != '      run: |']
    if single:
        return single[0][len('      run: '):] + '\n'
    run = lines.index('      run: |')
    return '\n'.join(line[8:] if line.startswith('        ') else ''
                      for line in lines[run + 1:]) + '\n'


def step_mapping(name, key):
    """The `env:` or `with:` block of a step, as written."""
    lines = step_lines(name)
    start = lines.index('      ' + key + ':')
    mapping = {}
    for line in lines[start + 1:]:
        if not line.startswith('        ') or line.startswith('         '):
            break
        k, _, v = line.strip().partition(': ')
        mapping[k] = v
    return mapping


def evaluate(text, context):
    def one(match):
        expression = match.group(1)
        if expression not in context:
            raise AssertionError(f'expression not in the test table: {expression}')
        return context[expression]
    return EXPR.sub(one, text)


def action_inputs(path):
    """name -> default of an action's inputs."""
    text = path.read_text()
    inputs = text.split('\ninputs:\n', 1)[1].split('\noutputs:\n', 1)[0].split('\nruns:\n', 1)[0]
    defaults = {}
    for block in re.finditer(r'(?ms)^  ([a-z][a-z0-9-]*):\n(.*?)(?=^  [a-z]|\Z)', inputs):
        default = re.search(r'(?m)^    default: "?(.*?)"?$', block.group(2))
        defaults[block.group(1)] = default.group(1) if default else ''
    return defaults


def executable(path, text):
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kwargs)


def flake_lock(rev):
    """A flake.lock whose root input `runquota-src` locks metacraft-labs/runquota."""
    return json.dumps({
        'nodes': {
            'root': {'inputs': {'runquota-src': 'runquota-src'}},
            'runquota-src': {'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                        'repo': 'runquota', 'rev': rev}},
        },
        'root': 'root', 'version': 7}, indent=2)


class SourceTreeOutsideConsumer(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='rb-source-outside-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        config = self.root / 'gitconfig'
        config.touch()
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(('GIT_CONFIG', 'GITHUB_', 'MCL_', 'RUNNER_'))}
        self.env.update(GIT_CONFIG_GLOBAL=str(config), GIT_CONFIG_NOSYSTEM='1', LC_ALL='C')
        git = ['git', 'config', '--file', str(config)]
        run(*git, 'protocol.file.allow', 'always', env=self.env)
        run(*git, f'url.file://{self.root}/remotes/.insteadOf',
            'https://github.com/metacraft-labs/', env=self.env)
        self.commit = ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                        '-c', 'commit.gpgsign=false', 'commit', '-q', '-m']
        remotes = self.root / 'remotes'
        remotes.mkdir()
        runquota = self.repo(remotes / 'runquota.git', {
            'version': 'locked runquota\n',
            'docs/book-isonim/tests/test_no_legacy_apis.nim': 'createResource\n'})
        self.reprobuild_rev = self.repo(remotes / 'reprobuild.git', {
            'flake.lock': flake_lock(runquota)})
        # The job: a physical workspace holding the consumer's checkout (the
        # default layout, so the workspace directory IS the checkout) and the
        # runner's temporary directory beside it, as on a real runner.
        work = self.root / 'work'
        self.consumer = work / 'isonim-freya' / 'isonim-freya'
        self.consumer.mkdir(parents=True)
        run('git', 'init', '-q', '-b', 'agents', str(self.consumer), env=self.env)
        (self.consumer / 'tests').mkdir()
        (self.consumer / 'tests' / 'test_scan.nim').write_text('discard\n')
        (self.consumer / '.gitignore').write_text('/build/\n')
        run('git', '-C', str(self.consumer), 'add', '.', env=self.env)
        run('git', '-C', str(self.consumer), *self.commit, 'consumer', env=self.env)
        self.runner_temp = work / '_temp'
        self.runner_temp.mkdir()
        self.github_output = self.root / 'github-output'
        self.github_output.touch()
        self.job = dict(self.env, GITHUB_WORKSPACE=str(self.consumer),
                        RUNNER_TEMP=str(self.runner_temp), RUNNER_OS='Linux',
                        GITHUB_OUTPUT=str(self.github_output))

    def repo(self, bare, files):
        """A bare remote whose `dev` holds `files`; returns the commit."""
        work = self.root / ('src-' + bare.name)
        run('git', 'init', '-q', '-b', 'dev', str(work), env=self.env)
        for name, text in files.items():
            (work / name).parent.mkdir(parents=True, exist_ok=True)
            (work / name).write_text(text)
        run('git', '-C', str(work), 'add', '.', env=self.env)
        run('git', '-C', str(work), *self.commit, 'fixture', env=self.env)
        run('git', 'clone', '-q', '--bare', str(work), str(bare), env=self.env)
        return run('git', '-C', str(work), 'rev-parse', 'HEAD', env=self.env).stdout.strip()

    def run_step(self, name, context, extra=None, path=None):
        env = dict(self.job, GITHUB_ACTION_PATH=str(HERE))
        for key, value in step_mapping(name, 'env').items():
            env[key] = evaluate(value, context)
        env.update(extra or {})
        if path is not None:
            env['PATH'] = path
        result = subprocess.run(['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail',
                                  '-c', step_body(name)],
                                cwd=self.consumer, env=env, text=True,
                                capture_output=True, timeout=120)
        self.assertEqual(result.returncode, 0, f'{name}:\n{result.stdout}{result.stderr}')
        return result

    def try_step(self, name, context, extra=None):
        env = dict(self.job, GITHUB_ACTION_PATH=str(HERE))
        for key, value in step_mapping(name, 'env').items():
            env[key] = evaluate(value, context)
        env.update(extra or {})
        return subprocess.run(['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail',
                                '-c', step_body(name)],
                              cwd=self.consumer, env=env, text=True,
                              capture_output=True, timeout=120)

    def outputs(self):
        return dict(line.split('=', 1) for line in self.github_output.read_text().splitlines())

    def test_the_reprobuild_clone_is_held_to_a_commit(self):
        # On Windows the source build is the CLI the job runs, so the clone
        # takes a commit id only, and HEAD must be it. Elsewhere a commit id
        # is held the same way; a branch is still cloned (a caller's override
        # on Linux and macOS, as the test above does).
        inputs = action_inputs(ACTION)
        context = {'inputs.' + k: v for k, v in inputs.items()}
        context['github.action_path'] = str(HERE)
        self.run_step('Resolve explicit checkout and SDK roots', context)
        for key, value in self.outputs().items():
            context['steps.roots.outputs.' + key] = value
        source = Path(context['steps.roots.outputs.source-root']) / '.reprobuild-src'
        context['steps.release.outputs.resolved-tag'] = ''
        for os_name, ref, ok in (('Windows', 'dev', False), ('Windows', 'v0.2.38', False),
                                  ('Windows', self.reprobuild_rev[:12], False),
                                  ('Windows', self.reprobuild_rev, True),
                                  ('Linux', self.reprobuild_rev, True)):
            with self.subTest(os=os_name, ref=ref):
                self.job['RUNNER_OS'] = os_name
                context['steps.pin.outputs.build-ref'] = ref
                result = self.try_step('Clone reprobuild source', context, {'GH_TOKEN': ''})
                out = result.stdout + result.stderr
                if ok:
                    self.assertEqual(result.returncode, 0, out)
                    self.assertIn(f'metacraft-labs/reprobuild is at {ref}, the commit asked for', out)
                    self.assertEqual(run('git', '-C', str(source), 'rev-parse', 'HEAD',
                                          env=self.env).stdout.strip(), ref)
                else:
                    self.assertNotEqual(result.returncode, 0, out)
                    self.assertIn('must be cloned at a full lowercase commit id', out)
                    self.assertFalse(source.exists(), out)

    def consumer_status(self):
        return run('git', '-C', str(self.consumer), 'status', '--porcelain',
                    '--untracked-files=all', env=self.env).stdout

    def consumer_ignored(self):
        return run('git', '-C', str(self.consumer), 'status', '--porcelain', '--ignored',
                    '--untracked-files=all', env=self.env).stdout

    def test_source_route_leaves_the_consumer_unchanged(self):
        inputs = action_inputs(ACTION)
        context = {'inputs.' + k: v for k, v in inputs.items()}
        context['inputs.gh-token'] = ''
        context['inputs.sibling-owner'] = 'metacraft-labs'
        context['github.action_path'] = str(HERE)

        # 1. The roots: the source root is under RUNNER_TEMP, outside both
        #    the consumer and the workspace directory.
        self.run_step('Resolve explicit checkout and SDK roots', context)
        roots = self.outputs()
        source_root = Path(roots['source-root'])
        self.assertTrue(source_root.is_relative_to(self.runner_temp), source_root)
        self.assertFalse(source_root.is_relative_to(self.consumer), source_root)
        self.assertFalse(source_root.is_relative_to(Path(roots['workspace-directory'])), source_root)
        for key, value in roots.items():
            context['steps.roots.outputs.' + key] = value
        context.update({'steps.pin.outputs.build-ref': 'dev',
                        'steps.release.outputs.resolved-tag': ''})

        # 2. The Reprobuild checkout.
        self.run_step('Clone reprobuild source', context, {'GH_TOKEN': ''})
        source = source_root / '.reprobuild-src'
        self.assertEqual(run('git', '-C', str(source), 'rev-parse', 'HEAD',
                              env=self.env).stdout.strip(), self.reprobuild_rev)

        # 2b. The compatibility link where the checkout used to be.
        self.run_step('Link the source checkout where it used to be', context)
        link = Path(roots['workspace-directory']) / '.reprobuild-src'
        self.assertTrue(link.is_symlink(), link)
        self.assertEqual(link.resolve(), source.resolve())
        self.assertEqual((link / 'flake.lock').read_text(), (source / 'flake.lock').read_text())
        # It reports the link as the spelling later steps publish.
        published = self.outputs()['published-directory']
        self.assertEqual(published, str(link))
        context['steps.link.outputs.published-directory'] = published

        # 3. reprobuild-provision, with the inputs this action passes it, run
        #    through that action's own input -> environment mapping.
        given = {k: evaluate(v, context)
                  for k, v in step_mapping('Provision selected Reprobuild source dependencies',
                                          'with').items()}
        self.assertEqual(given['destination-directory'], str(source_root))
        self.assertEqual(given['reprobuild-source-directory'], str(source))
        provision_inputs = action_inputs(PROVISION / 'action.yml')
        provision_inputs.update(given)
        provision_manifest = (PROVISION / 'action.yml').read_text()
        provision_env = dict(self.job, GITHUB_ACTION_PATH=str(PROVISION))
        for key, value in re.findall(r'(?m)^        ([A-Z_]+): (.*)$', provision_manifest):
            provision_env[key] = evaluate(value, dict(
                {'inputs.' + k: v for k, v in provision_inputs.items()},
                **{'github.action_path': str(PROVISION)}))
        result = subprocess.run(['bash', str(PROVISION / 'provision-reprobuild-siblings.sh')],
                                cwd=self.consumer, env=provision_env, text=True,
                                capture_output=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((source_root / 'runquota' / 'version').read_text(), 'locked runquota\n')

        # 4. The Linux/macOS build reads RunQuota from there.
        tools = self.root / 'tools'
        tools.mkdir()
        record = self.root / 'nix-args'
        executable(tools / 'nix', '\n'.join([
            '#!/usr/bin/env bash',
            'printf "%s\\n" "$@" > "${NIX_ARGS_RECORD}"',
            'while [ "$#" -gt 0 ] && [ "$1" != --command ]; do shift; done',
            'shift',
            'export NIMCRYPTO_SRC=/nix/store/x-nimcrypto BEARSSL_SRC=/nix/store/x-bearssl',
            'exec "$@"',
        ]) + '\n')
        executable(tools / 'just', '#!/bin/sh\nmkdir -p build/bin\n'
                    'printf "#!/bin/sh\\nexit 0\\n" > build/bin/reprobuild-nix-daemon\n'
                    'printf "#!/bin/sh\\necho repro 0\\n" > build/bin/repro\n'
                    'chmod +x build/bin/reprobuild-nix-daemon build/bin/repro\n')
        executable(tools / 'runquotad', '#!/bin/sh\necho stand-in\n')
        for tool in ('bash', 'python3', 'cat', 'uname', 'mkdir', 'chmod', 'printf'):
            found = shutil.which(tool)
            if found and not (tools / tool).exists():
                (tools / tool).symlink_to(found)
        context.update({'inputs.io-mon-pin': '', 'steps.build-env.outputs.dir': ''})
        github_env = self.root / 'github-env'
        github_path = self.root / 'github-path'
        self.run_step('Build repro CLI (Linux/macOS)', context,
                      {'NIX_ARGS_RECORD': str(record), 'GITHUB_ENV': str(github_env),
                        'GITHUB_PATH': str(github_path), 'HOME': str(self.root)},
                      path=str(tools))
        args = record.read_text().splitlines()
        override = args[args.index('runquota-src') + 1]
        self.assertEqual(override, 'path:' + str(source_root / 'runquota'))
        # 4b. What the build publishes is spelled through the link, as
        #     consumers compare it: `test "$(command -v repro)" =
        #     "$GITHUB_WORKSPACE/.reprobuild-src/build/bin/repro"` and the same
        #     for REPROBUILD_NIX_DAEMON_BIN (codetracer-trace-format,
        #     codetracer-ton-recorder, nim-libvterm, ...). Both still lead to
        #     the files the build made under RUNNER_TEMP.
        old_place = Path(self.job['GITHUB_WORKSPACE']) / '.reprobuild-src' / 'build' / 'bin'
        self.assertEqual(github_path.read_text().splitlines()[-1], str(old_place))
        later_path = os.pathsep.join(reversed(github_path.read_text().splitlines()))
        found = subprocess.run(
            ['bash', '--noprofile', '--norc', '-c', 'command -v repro'],
            env=dict(self.env, PATH=later_path), text=True,
            capture_output=True, check=True).stdout.strip()
        self.assertEqual(found, str(old_place / 'repro'))
        self.assertTrue(os.path.samefile(found, source / 'build' / 'bin' / 'repro'))
        exported = dict(line.split('=', 1) for line in github_env.read_text().splitlines())
        helper = exported['REPROBUILD_NIX_DAEMON_BIN']
        self.assertEqual(helper, str(old_place / 'reprobuild-nix-daemon'))
        self.assertTrue(os.path.samefile(helper, source / 'build' / 'bin' / 'reprobuild-nix-daemon'))
        # `source-directory` stays the real checkout under RUNNER_TEMP: the
        # path that works once the link is gone, and whose parent holds
        # RunQuota.
        source_directory = str(source_root) + '/.reprobuild-src'
        self.assertEqual(source_directory, str(source))
        self.assertFalse(Path(source_directory).is_symlink())
        self.assertTrue(Path(source_directory).is_relative_to(self.runner_temp))
        self.assertTrue((Path(source_directory).parent / 'runquota' / 'version').is_file())

        # 5. The consumer's checkout is as actions/checkout left it, but for
        #    the excluded compatibility link: RunQuota and the other siblings
        #    are not in it, linked or cloned.
        self.assertEqual(self.consumer_status(), '')
        self.assertEqual(self.consumer_ignored(), '!! .reprobuild-src\n')
        self.assertEqual(sorted(p.name for p in self.consumer.iterdir()),
                          ['.git', '.gitignore', '.reprobuild-src', 'tests'])

    def test_every_source_route_path_names_the_source_root(self):
        source = ACTION.read_text()
        # No step builds a source path from the workspace directory any more.
        self.assertNotRegex(source, r'workspace-directory \}\}/\.reprobuild-src')
        self.assertNotRegex(source, r'MCL_WORKSPACE_ROOT[}\\/]+[.]?(reprobuild-src|runquota|codetracer-native-recorder)')
        self.assertIn("format('{0}/.reprobuild-src', steps.roots.outputs.source-root)",
                      '\n'.join(step_lines('Check the installed repro is the selected one')))
        output = re.search(r'(?ms)^  source-directory:\n(.*?)(?=^  [a-z])', source).group(1)
        self.assertIn("format('{0}/.reprobuild-src', steps.roots.outputs.source-root)", output)
        # Only PATH and the environment are spelled through the link.
        self.assertNotIn('steps.link', output)
        for name in ('Build repro CLI (Linux/macOS)', 'Build repro CLI (Windows)'):
            self.assertEqual(
                step_mapping(name, 'env').get('REPROBUILD_PUBLISHED_SOURCE'),
                '${{ steps.link.outputs.published-directory }}', name)
        windows = '\n'.join(step_lines('Build repro CLI (Windows)'))
        self.assertIn('        REPROBUILD_SOURCE_ROOT: ${{ steps.roots.outputs.source-root }}', windows)
        self.assertIn('Set-Location "$env:REPROBUILD_SOURCE_ROOT\\.reprobuild-src"', windows)
        bootstrap = (HERE / 'build-runquota-bootstrap.ps1').read_text()
        self.assertIn("Join-Path $sourceRoot 'runquota'", bootstrap)
        self.assertNotIn('MCL_WORKSPACE_ROOT', bootstrap)
        self.assertNotIn('GITHUB_WORKSPACE', bootstrap)


if __name__ == '__main__':
    unittest.main()

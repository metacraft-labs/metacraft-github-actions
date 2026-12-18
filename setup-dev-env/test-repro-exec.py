"""Test the actual parent step's refusal and exit-status boundary.

Only the SDK CLI is a stand-in: controlled responses exercise cases a real
supported SDK must not produce. The positive forwards the step's real command
to the real Bash process. This tests action routing, not Reprobuild's provider
evaluation, installed closure, native Windows execution, or cache reuse.

The generated-wrapper argument controls also use a CLI argument recorder:
the SDK has no argument-inspection operation, and provisioning a package would
test a different boundary. The recorder implements only `repro exec <root> --
<command...>` (run the command, marking the environment it was run in) and
reports every other invocation's arguments and environment marker, so the
controls also show that `dev-exec repro build|test` runs inside the selected
project's environment rather than beside it. The actual installer, wrappers
and child processes run unchanged. Real SDK activation/cwd/status coverage,
including a path-mode tool found only on the environment's PATH, remains in
test-repro-wrapper-cwd.py, which also runs these controls on native Windows.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
STEP = 'Verify Reprobuild development-environment execution'
WITNESS = 'setup-dev-env: repro exec witness v1'


def parent_step():
    source = (HERE / 'action.yml').read_text()
    step = source.split('    - name: ' + STEP + '\n', 1)[1]
    return step.split('    - name: ', 1)[0]


class ExecCapability(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='parent-exec-contract-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.bash = shutil.which('bash')
        self.assertIsNotNone(self.bash)
        (self.tools / 'bash').symlink_to(self.bash)
        step = parent_step().split('      run: |\n', 1)[1]
        self.body = '\n'.join(line[8:] if line.startswith('        ') else ''
                              for line in step.splitlines()) + '\n'

    def run_step(self, response=None):
        if response is not None:
            cli = self.tools / 'repro'
            cli.write_text('#!' + self.bash + '\n' + response + '\n')
            cli.chmod(0o755)
        environment = dict(os.environ, PATH=str(self.tools))
        return subprocess.run([self.bash, '-c', self.body], cwd=self.root,
                              env=environment, text=True, capture_output=True,
                              timeout=10)

    def test_real_command_execution_accepts_ordinary_diagnostics(self):
        result = self.run_step('''set -eu
test "$1" = exec && test "$2" = --
shift 2
printf 'materializing declared environment\n'
exec "$@"''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('materializing declared environment\n', result.stdout)
        self.assertIn(WITNESS + '\n', result.stdout)

    def test_lingering_child_holding_stdout_does_not_hang_the_step(self):
        # 2026-10-23: on Windows `repro exec` leaves runquotad.exe running with
        # the inherited stdout. A `$(...)` capture waits for EOF from every
        # writer, so every win-hms job sat in this step until its 240-minute
        # timeout. The step must wait for `repro exec` itself, not its children.
        result = self.run_step('''set -eu
test "$1" = exec && test "$2" = --
shift 2
( read -t 30 <> <(:) || true ) &
"$@"''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(WITNESS + '\n', result.stdout)

    def test_false_success_with_global_help_is_refused(self):
        result = self.run_step("printf 'usage: repro <command>\n'; exit 0")
        self.assertEqual(result.returncode, 1)
        self.assertIn('usage: repro <command>\n', result.stdout)
        self.assertIn('without executing its witness command', result.stderr)

    def test_printed_witness_does_not_hide_cli_failure(self):
        result = self.run_step(
            f"printf '%s\\n' '{WITNESS}'; "
            "printf 'real exec failure\\n' >&2; exit 23")
        self.assertEqual(result.returncode, 23)
        self.assertIn(WITNESS + '\n', result.stdout)
        self.assertIn('real exec failure\n', result.stderr)
        self.assertIn('exit 23', result.stderr)

    def test_missing_exec_operation_preserves_refusal(self):
        result = self.run_step("printf 'unsupported exec\\n' >&2; exit 2")
        self.assertEqual(result.returncode, 2)
        self.assertIn('unsupported exec\n', result.stderr)

    def test_missing_cli_preserves_command_not_found(self):
        result = self.run_step()
        self.assertEqual(result.returncode, 127)

    def test_success_without_witness_is_refused(self):
        result = self.run_step('exit 0')
        self.assertEqual(result.returncode, 1)

    def test_witness_requires_an_exact_line(self):
        result = self.run_step(f"printf 'prefix %s suffix\\n' '{WITNESS}'")
        self.assertEqual(result.returncode, 1)

    def test_native_crlf_witness_line_is_accepted(self):
        result = self.run_step(f"printf '%s\\r\\n' '{WITNESS}'")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_parent_runs_probe_after_preparation_before_publishing_wrapper(self):
        source = (HERE / 'action.yml').read_text()
        self.assertLess(source.index('Clone the siblings the repro.lock path did not provide'),
                        source.index(STEP))
        self.assertLess(source.index('Ensure the archive tools repro shells out to'),
                        source.index(STEP))
        self.assertLess(source.index(STEP), source.index('Install dev-exec wrapper (reprobuild)'))
        step = parent_step()
        self.assertIn("      if: ${{ inputs.env-flavor == 'reprobuild' }}\n", step)
        self.assertIn('      working-directory: ${{ steps.roots.outputs.consumer-directory }}\n', step)


RECORDER = """import json, os, shutil, subprocess, sys
arguments = sys.argv[1:]
if arguments[:1] == ['exec']:
    # repro exec <root> -- <command...>: run the command in "the environment
    # of <root>", which this stand-in reduces to a marker naming <root>.
    if len(arguments) < 4 or arguments[2] != '--':
        sys.exit('recorder: unexpected exec arguments: ' + repr(arguments))
    environment = dict(os.environ, GHA_RECORDED_DEV_ENV=arguments[1])
    # Resolve the command from PATH, as Repro does. A bare name handed to
    # CreateProcess is searched in System32 before PATH, so on Windows
    # `bash` would be WSL's launcher rather than the Git Bash on PATH.
    command = arguments[3:]
    command[0] = shutil.which(command[0], path=environment.get('PATH')) or command[0]
    sys.exit(subprocess.call(command, env=environment))
print(json.dumps({'devEnv': os.environ.get('GHA_RECORDED_DEV_ENV'),
                  'cwd': os.getcwd(), 'args': arguments}))
sys.exit(int(os.environ['GHA_ARGV_STATUS']))
"""


class ProvisioningArguments(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='wrapper-provisioning-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.consumer = self.root / 'consumer'
        self.consumer.mkdir()
        # Later steps may run in a nested working-directory of the project.
        self.nested = self.consumer / 'nested directory'
        self.nested.mkdir()
        self.bash = shutil.which('bash')
        self.assertIsNotNone(self.bash)
        spec = importlib.util.spec_from_file_location(
            'native_status_fixture', HERE / 'test-windows-cmd-status.py')
        self.fixture = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.fixture)
        probe = self.root / 'record arguments.py'
        probe.write_text(RECORDER, encoding='utf-8', newline='\n')
        recorder = self.tools / 'repro'
        recorder.write_text('#!/usr/bin/env bash\nexec ' + shlex.quote(sys.executable) +
                            ' ' + shlex.quote(str(probe)) + ' "$@"\n',
                            encoding='utf-8', newline='\n')
        recorder.chmod(0o755)
        (self.tools / 'repro.ps1').write_text(
            '& $env:GHA_ARGV_PYTHON $env:GHA_ARGV_SCRIPT @args\nexit $LASTEXITCODE\n',
            encoding='utf-8', newline='\n')
        self.env = dict(os.environ, PATH=str(self.tools) + os.pathsep + os.environ['PATH'],
                        GHA_ARGV_PYTHON=sys.executable, GHA_ARGV_SCRIPT=str(probe))
        self.runner = self.root / 'runner temp'
        self.runner.mkdir()
        self.calls = 0
        self.install()

    def install(self, lock_overrides=''):
        """Run the actual installer step; `lock_overrides` is what the two
        clone-siblings steps' `lock-overrides` outputs expand to."""
        for name in ('github-env', 'github-path'):
            (self.root / name).write_text('')
        installer = self.root / 'install.sh'
        action = Path(os.environ.get('GHA_TEST_ACTION_YML', HERE / 'action.yml'))
        installer.write_text(self.fixture.installer_body(action), encoding='utf-8', newline='\n')
        installed = subprocess.run([self.bash, str(installer)], cwd=self.consumer,
            env=dict(self.env, RUNNER_OS='Windows' if os.name == 'nt' else 'Linux',
                      RUNNER_TEMP=str(self.runner), MCL_CONSUMER_ROOT=str(self.consumer),
                      MCL_SIBLING_LOCK_OVERRIDES=lock_overrides,
                      GITHUB_ENV=str(self.root / 'github-env'),
                      GITHUB_PATH=str(self.root / 'github-path')),
            text=True, capture_output=True, timeout=10)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        self.wrapper = self.fixture.installed_wrapper_directory(
            self.root / 'github-path') / 'dev-exec'
        return installed

    def assert_arguments(self, tail, expected, status, log=None):
        commands = [('bash', [self.bash, str(self.wrapper), 'repro', *tail])]
        if os.name == 'nt':
            pwsh, cmd = shutil.which('pwsh'), shutil.which('cmd.exe')
            self.assertTrue(pwsh and cmd, 'native PowerShell and CMD are required')
            commands.append(('pwsh', [pwsh, '-NoProfile', '-File',
                                      str(self.wrapper.with_suffix('.ps1')), 'repro', *tail]))
            commands.append(('cmd', self.fixture.write_cmd_driver(
                self.root / ('case-' + str(self.calls) + '.cmd'),
                self.wrapper.with_suffix('.cmd'), ['repro', *tail], cmd)))
        self.calls += 1
        for name, argv in commands:
            with self.subTest(wrapper=name, arguments=tail, status=status):
                result = subprocess.run(argv, cwd=self.nested,
                    env=dict(self.env, GHA_ARGV_STATUS=str(status)),
                    text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, status, result.stderr)
                recorded = json.loads(result.stdout)
                self.assertEqual(recorded['args'], expected)
                # What the wrapper says about --locked, on stderr: exactly
                # `log` when given, and nothing about it when the call
                # already carries --locked.
                said = [line for line in result.stderr.splitlines()
                        if line.startswith('dev-exec:') and '--locked' in line]
                self.assertEqual(said, [log] if log else [], result.stderr)
                # Repro ran inside the setup project's environment, as a
                # developer's `repro build` does, not with the runner's.
                self.assertIsNotNone(recorded['devEnv'], 'repro ran outside repro exec')
                self.assertTrue(os.path.samefile(recorded['devEnv'], self.consumer),
                                recorded['devEnv'])
                # ...and in the caller's working directory.
                self.assertTrue(os.path.samefile(recorded['cwd'], self.nested),
                                recorded['cwd'])

    def test_default_leaves_project_provisioning_mode_unselected(self):
        for verb in ('build', 'test'):
            for status in (0, 19):
                tail = [verb, '', 'space argument']
                self.assert_arguments(tail, [*tail, '--daemon=off', '--locked'], status,
                                      added_log(verb))

    def test_explicit_modes_and_daemon_are_preserved(self):
        for verb in ('build', 'test'):
            for mode in ('path', 'nix', 'tarball', 'scoop', 'from-source'):
                tail = [verb, '--tool-provisioning=' + mode, '--daemon=auto',
                        '', 'space argument']
                self.assert_arguments(tail, [*tail, '--locked'], 19, added_log(verb))

    def test_explicit_daemon_does_not_select_provisioning(self):
        for verb in ('build', 'test'):
            tail = [verb, '--daemon=require']
            self.assert_arguments(tail, [*tail, '--locked'], 0, added_log(verb))


def added_log(verb):
    return ("dev-exec: adding --locked to 'repro " + verb + "': CI builds what "
            "the committed lock pins, with no develop override")


def skipped_log(verb, overrides):
    return ("dev-exec: not adding --locked to 'repro " + verb + "': this job "
            "cloned siblings at revisions other than the lock's (" + overrides +
            "), so this is a develop build, not the locked one")


class LockedBuilds(ProvisioningArguments):
    """CI builds with --locked (reprobuild-specs/CI-Dev-Env-Actions-And-
    Workspace-Alignment.md §1, the amendment of 2026-11-24): every build verb
    gets it unless the call carries it, and not in a job that cloned a sibling
    at a revision other than the lock's, which the log says."""

    def test_every_build_verb_is_locked(self):
        for verb in ('build', 'test'):
            self.assert_arguments([verb, 'target'], [verb, 'target', '--daemon=off', '--locked'],
                                  0, added_log(verb))
        # lint, bench and certify are locked too, and get no --daemon selector,
        # which only build and test require.
        for verb in ('lint', 'bench', 'certify'):
            self.assert_arguments([verb, 'target'], [verb, 'target', '--locked'], 0,
                                  added_log(verb))

    def test_a_call_that_carries_locked_is_unchanged(self):
        for verb in ('build', 'test', 'lint', 'bench', 'certify'):
            tail = [verb, '--locked', '--daemon=auto']
            self.assert_arguments(tail, tail, 0)
        self.assert_arguments(['build', '--locked'], ['build', '--locked', '--daemon=off'], 0)

    def test_every_spelling_of_a_selector_counts(self):
        # Repro accepts `--locked=true|false` and `--daemon MODE`. A call that
        # spells them so has chosen: an explicit `--locked=false` must not be
        # overridden by an appended `--locked`, nor `--daemon auto` by an
        # appended `--daemon=off` (the last occurrence wins).
        for verb in ('build', 'test', 'lint', 'bench', 'certify'):
            for locked in ('--locked=false', '--locked=true'):
                tail = [verb, locked, '--daemon=auto']
                self.assert_arguments(tail, tail, 0)
        for verb in ('build', 'test'):
            tail = [verb, '--daemon', 'auto']
            self.assert_arguments(tail, [*tail, '--locked'], 0, added_log(verb))
            # The space form still puts --locked before the first `--`.
            tail = [verb, '--daemon', 'require', 'target', '--', 'action']
            self.assert_arguments(
                tail, [verb, '--daemon', 'require', 'target', '--locked', '--', 'action'],
                0, added_log(verb))

    def test_flags_go_before_the_action_arguments(self):
        # After the first `--` the words are the action's: a `--locked` there
        # is not Repro's, and nothing is appended after it.
        tail = ['test', 'suite', '--', '--locked', '--daemon=auto']
        self.assert_arguments(
            tail, ['test', 'suite', '--daemon=off', '--locked', '--', '--locked', '--daemon=auto'],
            0, added_log('test'))
        tail = ['build', '--']
        self.assert_arguments(tail, ['build', '--daemon=off', '--locked', '--'], 0,
                              added_log('build'))

    def test_other_commands_are_not_locked(self):
        for tail in (['version'], ['lock', 'refresh'], ['develop', '--all']):
            self.assert_arguments(tail, tail, 0)

    def test_a_sibling_override_leaves_the_build_unlocked_and_says_so(self):
        installed = self.install(' nim-acp=dev \n late=0123abc ')
        self.assertIn('::notice::setup-dev-env: siblings cloned at revisions other '
                      "than the lock's (nim-acp=dev late=0123abc)", installed.stdout)
        for verb in ('build', 'test'):
            self.assert_arguments([verb], [verb, '--daemon=off'], 0,
                                  skipped_log(verb, 'nim-acp=dev late=0123abc'))
        for verb in ('lint', 'bench', 'certify'):
            self.assert_arguments([verb], [verb], 0,
                                  skipped_log(verb, 'nim-acp=dev late=0123abc'))
        # A call that asks for --locked itself still gets it, silently.
        self.assert_arguments(['build', '--locked'], ['build', '--locked', '--daemon=off'], 0)

    def test_no_override_prints_no_notice(self):
        installed = self.install('  \n ')
        self.assertNotIn('::notice::', installed.stdout)
        self.assert_arguments(['build'], ['build', '--daemon=off', '--locked'], 0,
                              added_log('build'))


class LockOverridesWiring(unittest.TestCase):
    """The installer reads the `lock-overrides` output of both clone-siblings
    steps, and the clone-siblings setup-dev-env runs writes it."""

    def test_installer_reads_both_clone_steps(self):
        source = (HERE / 'action.yml').read_text()
        for step_id, title in (
                ('clone-siblings', 'Clone cross-repo siblings from the workspace lock'),
                ('late-clone-siblings', 'Clone the siblings the repro.lock path did not provide')):
            step = source.split('    - name: ' + title + '\n', 1)[1].split('\n    - name: ', 1)[0]
            self.assertIn('      id: ' + step_id + '\n', step)
            pinned = re.compile(r'(?m)^      uses: metacraft-labs/metacraft-github-actions/'
                                r'clone-siblings@[0-9a-f]{40}$')
            self.assertRegex(step, pinned)
        install = source.split('    - name: Install dev-exec wrapper (reprobuild)\n', 1)[1]
        install = install.split('      run: |\n', 1)[0]
        self.assertIn('        MCL_SIBLING_LOCK_OVERRIDES: '
                      '${{ steps.clone-siblings.outputs.lock-overrides }} '
                      '${{ steps.late-clone-siblings.outputs.lock-overrides }}\n', install)

    def test_named_clone_siblings_writes_lock_overrides(self):
        # setup-dev-env runs clone-siblings by commit. Without the output at
        # that commit both expressions expand empty, and a job with a
        # `name=ref` override would silently build --locked, setting its
        # clones aside. Reading the commit needs the full history
        # (`fetch-depth: 0`); a shallow clone fails here instead of skipping.
        source = (HERE / 'action.yml').read_text()
        pinned = re.compile(r'(?m)^      uses: metacraft-labs/metacraft-github-actions/'
                            r'clone-siblings@([0-9a-f]{40})$')
        shas = set(pinned.findall(source))
        self.assertTrue(shas)

        def show(sha, path):
            return subprocess.run(['git', '-C', str(HERE.parent), 'show', sha + ':' + path],
                                  text=True, capture_output=True, timeout=30)

        for sha in sorted(shas):
            manifest = show(sha, 'clone-siblings/action.yml')
            missing = f'clone-siblings@{sha} is not in this clone: {manifest.stderr}'
            self.assertEqual(manifest.returncode, 0, missing)
            stale = ('setup-dev-env runs clone-siblings@' + sha + ', which writes no '
                'lock-overrides output; move both clone-siblings pins to the '
                'commit that adds it')
            declares = re.search(r'(?m)^outputs:\n  lock-overrides:\n', manifest.stdout)
            self.assertTrue(declares, stale)
            body = show(sha, 'clone-siblings/clone-siblings.sh').stdout
            self.assertIn('lock-overrides=', body, stale)


if __name__ == '__main__':
    unittest.main()

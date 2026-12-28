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
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock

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
        # The runner sets GITHUB_ACTION_PATH for an action's steps; this one
        # loads refresh-build-auth/step-token-env.sh through it.
        environment = dict(
            os.environ, PATH=str(self.tools), GITHUB_ACTION_PATH=str(HERE))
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

    def test_a_silent_run_shows_what_it_wrote_so_far(self):
        # The CLI writes to both streams and then says nothing until it is
        # released. What it wrote must be in the log before that, once, and an
        # unfinished line only when it is complete.
        out, err = self.root / 'step.out', self.root / 'step.err'
        release = self.root / 'release'
        (self.tools / 'repro').write_text('#!' + self.bash + """
shift 2
printf 'compiling the provider\\nhalf a '
printf 'one warning\\n' >&2
until [ -e release ]; do read -r -t 0.1 _ <> <(:) || true; done
printf 'line\\n'
exec "$@"
""")
        (self.tools / 'repro').chmod(0o755)
        environment = dict(os.environ, PATH=str(self.tools),
                            GITHUB_ACTION_PATH=str(HERE),
                            MCL_EXEC_PROGRESS_SECONDS='1')
        with open(out, 'w') as o, open(err, 'w') as e:
            step = subprocess.Popen([self.bash, '-c', self.body], cwd=self.root,
                                    env=environment, stdout=o, stderr=e)
        try:
            deadline = time.monotonic() + 60
            while 'still running after' not in out.read_text():
                self.assertIsNone(step.poll(), 'the step ended while the CLI was held')
                self.assertLess(time.monotonic(), deadline, 'no progress was shown')
                time.sleep(0.05)
            early = out.read_text()
            self.assertIn('compiling the provider\n', early)
            self.assertNotIn('half a', early)
            self.assertIn('one warning\n', err.read_text())
        finally:
            release.touch()
        self.assertEqual(step.wait(60), 0, err.read_text())
        final = out.read_text()
        self.assertEqual(final.count('compiling the provider\n'), 1)
        self.assertEqual(final.count('half a line\n'), 1)
        self.assertEqual(final.count(WITNESS + '\n'), 1)
        self.assertEqual(err.read_text().count('one warning\n'), 1)

    def silent_cli(self, then='while :; do read -r -t 1 _ <> <(:) || true; done'):
        # Writes, starts a helper, then writes nothing more. Bash only: the
        # step's PATH holds nothing else.
        (self.tools / 'repro').write_text('#!' + self.bash + f"""
shift 2
printf 'compiling the provider\\n'
( while :; do read -r -t 1 _ <> <(:) || true; done ) &
printf '%s\\n' "$!" > helper
{then}
""")
        (self.tools / 'repro').chmod(0o755)

    def test_a_silent_run_is_ended_and_its_processes_are_named(self):
        self.silent_cli()
        environment = dict(os.environ, PATH=str(self.tools), GITHUB_ACTION_PATH=str(HERE),
                            MCL_EXEC_PROGRESS_SECONDS='1', MCL_EXEC_SILENCE_SECONDS='3')
        started = time.monotonic()
        result = subprocess.run([self.bash, '-c', self.body], cwd=self.root, env=environment,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 124, result.stdout + result.stderr)
        self.assertLess(time.monotonic() - started, 30)
        self.assertIn('compiling the provider\n', result.stdout)
        self.assertRegex(result.stdout, r'nothing new for [0-9]+ s; its own processes: repro \([0-9]+\)')
        self.assertRegex(result.stdout, r'::error::setup-dev-env: repro exec wrote nothing for [0-9]+ s '
                                        r'\(MCL_EXEC_SILENCE_SECONDS=3\); it is ended with its own processes: repro \(')
        self.assertIn('repro exec failed (exit 124)', result.stderr)
        helper = int((self.root / 'helper').read_text())
        deadline = time.monotonic() + 10
        while Path(f'/proc/{helper}').exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        self.assertFalse(Path(f'/proc/{helper}').exists(), 'a process repro started lives on')

    def test_a_silent_run_that_ignores_the_end_is_killed(self):
        self.silent_cli(then="trap '' TERM\nwhile :; do read -r -t 1 _ <> <(:) || true; done")
        environment = dict(os.environ, PATH=str(self.tools), GITHUB_ACTION_PATH=str(HERE),
                            MCL_EXEC_PROGRESS_SECONDS='1', MCL_EXEC_SILENCE_SECONDS='2')
        started = time.monotonic()
        result = subprocess.run([self.bash, '-c', self.body], cwd=self.root, env=environment,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 124, result.stdout + result.stderr)
        self.assertLess(time.monotonic() - started, 30)
        self.assertIn('compiling the provider\n', result.stdout)
        self.assertIn('repro exec failed (exit 124)', result.stderr)

    def test_a_heartbeat_alone_does_not_keep_a_silent_run_alive(self):
        heartbeat = ("while :; do printf 'repro: still waiting for a lease\\n'; "
                      "read -r -t 0.5 _ <> <(:) || true; done")
        self.silent_cli(then=heartbeat)
        environment = dict(os.environ, PATH=str(self.tools), GITHUB_ACTION_PATH=str(HERE),
                            MCL_EXEC_PROGRESS_SECONDS='1', MCL_EXEC_SILENCE_SECONDS='3')
        result = subprocess.run([self.bash, '-c', self.body], cwd=self.root, env=environment,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 124, result.stdout + result.stderr)
        self.assertIn('repro: still waiting for a lease\n', result.stdout)

    def test_a_zero_silence_limit_lets_a_quiet_run_finish(self):
        quiet = ('i=0; while [ $i -lt 5 ]; do read -r -t 1 _ <> <(:) || true; i=$((i + 1)); done\n'
                  'kill "$(< helper)"; exec "$@"')
        self.silent_cli(then=quiet)
        environment = dict(os.environ, PATH=str(self.tools), GITHUB_ACTION_PATH=str(HERE),
                            MCL_EXEC_PROGRESS_SECONDS='1', MCL_EXEC_SILENCE_SECONDS='0')
        result = subprocess.run([self.bash, '-c', self.body], cwd=self.root, env=environment,
                                text=True, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('nothing new for', result.stdout)
        self.assertIn(WITNESS + '\n', result.stdout)
        self.assertNotIn('::error::', result.stdout)

    def test_an_unusable_silence_limit_counts_as_two_hours(self):
        for value in ('abc', '-1', '08', '1.5', '1234567'):
            with self.subTest(value=value), \
                    unittest.mock.patch.dict(os.environ, MCL_EXEC_SILENCE_SECONDS=value,
                                            MCL_EXEC_PROGRESS_SECONDS='1'):
                result = self.run_step('read -r -t 3 _ <> <(:) || true; shift 2; exec "$@"')
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(WITNESS + '\n', result.stdout)
                self.assertNotIn('integer', result.stderr)

    def test_an_unusable_interval_changes_nothing_else(self):
        for value in ('0', 'abc', '120s', '-5', '0.5', '08', ''):
            with self.subTest(value=value), \
                    unittest.mock.patch.dict(os.environ, MCL_EXEC_PROGRESS_SECONDS=value):
                result = self.run_step(f"printf '{WITNESS}\\n'; exit 23")
                self.assertEqual(result.returncode, 23)
                self.assertNotIn('still running after', result.stdout)
                self.assertNotIn('integer', result.stderr)

    def test_a_run_that_leaves_no_status_fails_the_step(self):
        # The shell around the CLI is gone before it could write the status.
        result = self.run_step(f"printf '{WITNESS}\\n'; kill -KILL $PPID")
        self.assertNotEqual(result.returncode, 0)

    def test_an_interrupt_reaches_the_cli_and_its_output_is_shown(self):
        (self.tools / 'repro').write_text('#!' + self.bash + """
trap 'echo cleaning up; echo interrupted > got-int; exit 130' INT
echo working
echo ready > ready
while :; do read -r -t 0.1 _ <> <(:) || true; done
""")
        (self.tools / 'repro').chmod(0o755)
        environment = dict(os.environ, PATH=str(self.tools), GITHUB_ACTION_PATH=str(HERE))
        # A test started in the background of a script inherits an ignored
        # SIGINT, which bash cannot trap; the step gets the default handling.
        previous = signal.signal(signal.SIGINT, signal.default_int_handler)
        try:
            step = subprocess.Popen([self.bash, '-c', self.body], cwd=self.root, env=environment,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                                    start_new_session=True)
        finally:
            signal.signal(signal.SIGINT, previous)
        deadline = time.monotonic() + 30
        try:
            while not (self.root / 'ready').exists():
                self.assertLess(time.monotonic(), deadline, 'the CLI did not start')
                time.sleep(0.05)
            os.killpg(step.pid, signal.SIGINT)
            output, _ = step.communicate(timeout=30)
            self.assertEqual(step.returncode, 130)
            self.assertIn('working\ncleaning up\n', output)
            while not (self.root / 'got-int').exists():
                self.assertLess(time.monotonic(), deadline, 'the CLI saw no interrupt')
                time.sleep(0.05)
        finally:
            try:
                os.killpg(step.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            step.stdout.close()
            step.wait()

    def test_a_killed_cli_fails_the_step(self):
        result = self.run_step('printf started; kill -KILL $$')
        self.assertEqual(result.returncode, 137)
        self.assertIn('started\n', result.stdout)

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
        runner = self.root / 'runner temp'
        runner.mkdir()
        for name in ('github-env', 'github-path'):
            (self.root / name).touch()
        installer = self.root / 'install.sh'
        action = Path(os.environ.get('GHA_TEST_ACTION_YML', HERE / 'action.yml'))
        installer.write_text(self.fixture.installer_body(action), encoding='utf-8', newline='\n')
        installed = subprocess.run([self.bash, str(installer)], cwd=self.consumer,
            env=dict(self.env, RUNNER_OS='Windows' if os.name == 'nt' else 'Linux',
                      RUNNER_TEMP=str(runner), MCL_CONSUMER_ROOT=str(self.consumer),
                      GITHUB_ACTION_PATH=str(action.parent),
                      GITHUB_ENV=str(self.root / 'github-env'),
                      GITHUB_PATH=str(self.root / 'github-path')),
            text=True, capture_output=True, timeout=10)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        self.wrapper = self.fixture.installed_wrapper_directory(
            self.root / 'github-path') / 'dev-exec'
        self.calls = 0

    def assert_arguments(self, tail, expected, status):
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
                self.assert_arguments(tail, [*tail, '--daemon=off'], status)

    def test_explicit_modes_and_daemon_are_preserved(self):
        for verb in ('build', 'test'):
            for mode in ('path', 'nix', 'tarball', 'scoop', 'from-source'):
                tail = [verb, '--tool-provisioning=' + mode, '--daemon=auto',
                        '', 'space argument']
                self.assert_arguments(tail, tail, 19)

    def test_explicit_daemon_does_not_select_provisioning(self):
        for verb in ('build', 'test'):
            tail = [verb, '--daemon=require']
            self.assert_arguments(tail, tail, 0)


if __name__ == '__main__':
    unittest.main()

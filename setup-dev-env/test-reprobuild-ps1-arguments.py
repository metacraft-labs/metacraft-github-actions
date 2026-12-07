"""Check that the reprobuild flavor's PowerShell wrappers forward arguments intact.

PowerShell's parameter binder rewrites a bare `-name:value` token into two
`$args` elements, and `pwsh -File` splits `--name:value` the same way and drops
the colon. The wrapper's `repro exec ... pwsh -File dev-exec-run.ps1` hop used to
turn `dev-exec nim c --path:src` into `nim c --path src`, which Nim rejects with
`argument for command line option expected: '--path'`.

The generated `dev-exec.ps1`, `dev-exec-run.ps1` and `dev-exec.cmd` are lifted
verbatim from the action's "Install dev-exec wrapper (reprobuild)" step and run
under real pwsh (and real cmd.exe on Windows), with a real child process that
reports its argv as JSON.

The one stand-in is `repro`: a few lines of Python that implement only the
`repro exec <root> -- <command...>` contract the wrapper relies on (run the
command with its arguments unchanged) instead of activating a Reprobuild
environment. That is justified because the defect lives in how the wrapper
hands arguments to `repro`, not in `repro`; this test needs no SDK, so it runs
on every platform where pwsh exists. test-repro-wrapper-cwd.py covers the same
wrappers against the real released CLI on Windows.

On Windows it also checks lookup by name with PATHEXT as Windows ships it,
without `.PS1`: a pwsh step's `dev-exec` must reach `dev-exec.ps1` and a cmd
step's must reach `dev-exec.cmd`, with the extensionless bash wrapper beside
them as the step installs it.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
STEP = 'Install dev-exec wrapper (reprobuild)'
WINDOWS = os.name == 'nt'

# Typed bare in a pwsh step: the binder splits `-name:value`. The `--name:value`
# and `/name:value` forms are split by `pwsh -File` only.
BARE_ARGUMENTS = ['--path:src', '-d:release', '-x:y', '/opt:val', '--daemon=off',
                  'a:b', '-I:C:\\inc', '-x:-y', '-x:1.5']
# These need quoting to be typed at all, and must survive too.
QUOTED_ARGUMENTS = ['', 'with space', '--', 'quoted:arg', '-quoted:value']
ARGV_PROGRAM = 'import json, sys; print(json.dumps(sys.argv[1:]))'

FAKE_REPRO = '''import json, os, subprocess, sys
# repro exec <root> -- <command...>: run the command, marking the environment.
if sys.argv[1:2] != ['exec'] and os.environ.get('FAKE_REPRO_ENV'):
    # A `repro <verb>` the wrapper ran from inside `repro exec`.
    print(json.dumps({'environment': os.environ['FAKE_REPRO_ENV'],
                      'args': sys.argv[1:]}))
    sys.exit(0)
if len(sys.argv) < 5 or sys.argv[1] != 'exec' or sys.argv[3] != '--':
    sys.exit('fake repro: unexpected arguments: ' + repr(sys.argv[1:]))
sys.exit(subprocess.call(sys.argv[4:], env=dict(os.environ, FAKE_REPRO_ENV=sys.argv[2])))
'''


def heredoc(step, name, directory='WIN_BIN_DIR'):
    """The text the step writes to `$<directory>/<name>`, dedented as bash does."""
    marker = 'cat > "$' + directory + '/' + name + '" <<\'EOF\'\n'
    body = step.split(marker, 1)[1].split('\n        EOF\n', 1)[0]
    return '\n'.join(line[8:] for line in body.splitlines()) + '\n'


def reprobuild_step():
    source = (HERE / 'action.yml').read_text(encoding='utf-8')
    step = source.split('    - name: ' + STEP + '\n', 1)[1]
    return step.split('    - name: ', 1)[0]


class ReprobuildPowerShellArguments(unittest.TestCase):
    def setUp(self):
        self.pwsh = shutil.which('pwsh')
        if self.pwsh is None:
            self.fail('pwsh is not on PATH; this test runs the real wrappers')
        temporary = tempfile.TemporaryDirectory(prefix='reprobuild-ps1-args-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.wrappers = self.root / 'wrappers'
        self.wrappers.mkdir()
        step = reprobuild_step()
        for name in ('dev-exec.ps1', 'dev-exec-run.ps1', 'dev-exec.cmd'):
            (self.wrappers / name).write_text(heredoc(step, name), encoding='utf-8',
                                              newline='\n')
        # The extensionless bash wrapper sits beside them, as in the step, so
        # that lookup by name has to choose between all three.
        (self.wrappers / 'dev-exec').write_text(heredoc(step, 'dev-exec', 'BIN_DIR'),
                                                encoding='utf-8', newline='\n')
        (self.wrappers / 'dev-exec.project-root').write_text(str(self.root) + '\n')
        fake = self.root / 'fake-repro.py'
        fake.write_text(FAKE_REPRO)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        if WINDOWS:
            (self.bin / 'repro.cmd').write_text(
                '@"' + sys.executable + '" "' + str(fake) + '" %*\r\n')
        else:
            launcher = self.bin / 'repro'
            launcher.write_text('#!/bin/sh\nexec "' + sys.executable + '" "' +
                                str(fake) + '" "$@"\n')
            launcher.chmod(0o755)
        self.env = dict(os.environ,
                        PATH=os.pathsep.join([str(self.bin), os.environ['PATH']]))

    def in_process(self, arguments_source):
        """What a pwsh step does: call the wrapper script by path."""
        python = sys.executable.replace("'", "''")
        wrapper = str(self.wrappers / 'dev-exec.ps1').replace("'", "''")
        command = ("& '" + wrapper + "' '" + python + "' -c '" + ARGV_PROGRAM +
                    "' " + arguments_source + '; exit $LASTEXITCODE')
        return subprocess.run([self.pwsh, '-NoLogo', '-NoProfile', '-Command', command],
                              cwd=self.root, env=self.env, text=True,
                              capture_output=True, timeout=120)

    def test_colon_arguments_survive_the_wrapper_and_the_file_hop(self):
        quoted = ' '.join("'" + a.replace("'", "''") + "'" for a in QUOTED_ARGUMENTS)
        run = self.in_process(' '.join(BARE_ARGUMENTS) + ' ' + quoted)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(json.loads(run.stdout), BARE_ARGUMENTS + QUOTED_ARGUMENTS)

    def test_status_still_propagates(self):
        python = sys.executable.replace("'", "''")
        wrapper = str(self.wrappers / 'dev-exec.ps1').replace("'", "''")
        run = subprocess.run(
            [self.pwsh, '-NoLogo', '-NoProfile', '-Command',
            "& '" + wrapper + "' '" + python + "' -c 'import sys; sys.exit(7)' "
            '-d:release; exit $LASTEXITCODE'],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=120)
        self.assertEqual(run.returncode, 7, run.stdout + run.stderr)

    def test_repro_build_runs_inside_the_environment(self):
        # Like the bash wrapper, `dev-exec repro build` runs Repro inside the
        # project's environment (so path-mode tools come from its PATH), with
        # the arguments as written plus the --daemon=off default and --locked
        # (README, "CI builds with --locked").
        wrapper = str(self.wrappers / 'dev-exec.ps1').replace("'", "''")
        run = subprocess.run(
            [self.pwsh, '-NoLogo', '-NoProfile', '-Command',
            "& '" + wrapper + "' repro build -d:release 'with space'; exit $LASTEXITCODE"],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        observed = json.loads(run.stdout)
        self.assertTrue(os.path.samefile(observed['environment'], self.root), observed)
        self.assertEqual(
            observed['args'], ['build', '-d:release', 'with space', '--daemon=off', '--locked'])
        self.assertIn("dev-exec: adding --locked to 'repro build'", run.stderr)

    def run_repro_verb(self, arguments_source):
        wrapper = str(self.wrappers / 'dev-exec.ps1').replace("'", "''")
        run = subprocess.run(
            [self.pwsh, '-NoLogo', '-NoProfile', '-Command',
            "& '" + wrapper + "' " + arguments_source + '; exit $LASTEXITCODE'],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        return json.loads(run.stdout)['args'], run.stderr

    def test_locked_and_daemon_selectors_match_the_bash_wrapper(self):
        # The PowerShell half of test-repro-exec.py's LockedBuilds, which runs
        # the bash wrapper only (and pwsh only on Windows): every spelling of
        # a selector counts, flags go before the first `--` (quoted, since
        # pwsh consumes a bare one), and a job with sibling lock overrides
        # gets no --locked and says so.
        cases = [
            ("repro test suite '--' --locked --daemon=auto",
              ['test', 'suite', '--daemon=off', '--locked', '--', '--locked', '--daemon=auto']),
            ('repro build --locked=false --daemon=auto',
              ['build', '--locked=false', '--daemon=auto']),
            ('repro lint --locked=true', ['lint', '--locked=true']),
            ('repro build --daemon auto', ['build', '--daemon', 'auto', '--locked']),
            ('repro certify target', ['certify', 'target', '--locked']),
        ]
        for source, expected in cases:
            with self.subTest(call=source):
                self.assertEqual(self.run_repro_verb(source)[0], expected)
        (self.wrappers / 'dev-exec.lock-overrides').write_text('nim-acp=dev\n')
        args, stderr = self.run_repro_verb('repro build')
        self.assertEqual(args, ['build', '--daemon=off'])
        self.assertIn("dev-exec: not adding --locked to 'repro build': this job cloned "
                      "siblings at revisions other than the lock's (nim-acp=dev)", stderr)

    def test_other_repro_verbs_run_as_repro_inside_the_environment(self):
        # `dev-exec repro <verb>` for a verb other than build/test runs
        # `repro <verb>` in the environment, as the bash wrapper does; the
        # leading `repro` is the command, not a prefix to drop. Both wrappers
        # are run, so the case also pins their parity.
        wrapper = str(self.wrappers / 'dev-exec.ps1').replace("'", "''")
        runs = {
            'pwsh': subprocess.run(
                [self.pwsh, '-NoLogo', '-NoProfile', '-Command',
                "& '" + wrapper + "' repro version -d:release 'with space'; "
                'exit $LASTEXITCODE'],
                cwd=self.root, env=self.env, text=True, capture_output=True,
                timeout=120)}
        bash = shutil.which('bash')
        if not WINDOWS and bash is not None:
            runs['bash'] = subprocess.run(
                [bash, str(self.wrappers / 'dev-exec'),
                  'repro', 'version', '-d:release', 'with space'],
                cwd=self.root, env=self.env, text=True, capture_output=True,
                timeout=120)
        for name, run in runs.items():
            with self.subTest(wrapper=name):
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                observed = json.loads(run.stdout)
                self.assertTrue(os.path.samefile(observed['environment'], self.root),
                                observed)
                self.assertEqual(observed['args'], ['version', '-d:release', 'with space'])

    @unittest.skipUnless(WINDOWS, 'cmd.exe exists only on Windows')
    def test_cmd_trampoline_keeps_colon_arguments_intact(self):
        arguments = BARE_ARGUMENTS + QUOTED_ARGUMENTS
        run = subprocess.run(['cmd.exe', '/d', '/c', str(self.wrappers / 'dev-exec.cmd'),
                              sys.executable, '-c', ARGV_PROGRAM, *arguments],
                              cwd=self.root, env=self.env, text=True,
                              capture_output=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(json.loads(run.stdout), arguments)

    def by_name_environment(self):
        """The wrappers on PATH, PATHEXT as Windows ships it: no `.PS1`.

        The action must not need `.PS1` in PATHEXT, because exporting it
        reaches every cmd.exe the job starts (test-github-env-exports.py).
        """
        environment = dict(self.env)
        for key in [key for key in environment if key.upper() == 'PATHEXT']:
            del environment[key]
        environment['PATHEXT'] = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC'
        environment['PATH'] = str(self.wrappers) + os.pathsep + environment['PATH']
        return environment

    @unittest.skipUnless(WINDOWS, 'name lookup by extension is Windows behaviour')
    def test_pwsh_resolves_dev_exec_to_the_powershell_wrapper_by_name(self):
        # A pwsh step types `dev-exec`. pwsh tries `dev-exec.ps1` before the
        # PATHEXT extensions and does not run the extensionless file, so the
        # in-process wrapper that rejoins `-d:` `release` is the one that runs.
        python = sys.executable.replace("'", "''")
        quoted = ' '.join("'" + a.replace("'", "''") + "'" for a in QUOTED_ARGUMENTS)
        command = ("(Get-Command dev-exec).Source; dev-exec '" + python + "' -c '" +
                    ARGV_PROGRAM + "' " + ' '.join(BARE_ARGUMENTS) + ' ' + quoted +
                    '; exit $LASTEXITCODE')
        run = subprocess.run([self.pwsh, '-NoLogo', '-NoProfile', '-Command', command],
                              cwd=self.root, env=self.by_name_environment(), text=True,
                              capture_output=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        resolved, output = run.stdout.split('\n', 1)
        # Compare files, not spellings: pwsh may report the temp directory in
        # its 8.3 short form (`C:\Users\RUNNER~1\...`) where Python has the
        # long one, as it does on GitHub's windows-latest image.
        self.assertTrue(os.path.samefile(resolved.strip(), self.wrappers / 'dev-exec.ps1'),
                        f'{resolved.strip()!r} is not {self.wrappers / "dev-exec.ps1"}')
        self.assertEqual(json.loads(output), BARE_ARGUMENTS + QUOTED_ARGUMENTS)

    @unittest.skipUnless(WINDOWS, 'cmd.exe exists only on Windows')
    def test_cmd_resolves_dev_exec_to_the_trampoline_by_name(self):
        arguments = BARE_ARGUMENTS + QUOTED_ARGUMENTS
        run = subprocess.run(['cmd.exe', '/d', '/c', 'dev-exec', sys.executable, '-c',
                              ARGV_PROGRAM, *arguments],
                              cwd=self.root, env=self.by_name_environment(), text=True,
                              capture_output=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(json.loads(run.stdout), arguments)


if __name__ == '__main__':
    unittest.main()

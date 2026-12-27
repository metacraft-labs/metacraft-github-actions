"""Run the action's generated wrappers against a real qualified Repro CLI.

No CLI, process, filesystem or environment adapter is mocked in the SDK
activation/cwd/status controls. A tiny real recipe identifies its environment;
a native Python child reports only its cwd, relative input and exact arguments.
The installer is extracted by the
existing native-status fixture. Windows wrappers run only on Windows, and
Linux results never qualify their native execution. No SDK is built here.
On Linux and macOS a further real build checks that `dev-exec repro build`
runs inside the project's environment: the project declares path provisioning
and only its environment puts the tool on PATH. That tool is a stand-in shell
script named `capnp`, because Repro resolves a path-mode tool by executable
name and the case must not depend on what the host has installed.
The separately justified CLI argument-recorder controls are run afterwards;
they test provisioning-argument dispatch, not SDK realization.

Each case prints `case <name>: <seconds>s` as it finishes (with `(raised)`
appended when it failed), and the path-tool case also times its real
`dev-exec repro build` on its own. The same timings are in the report
(`timings`, and `seconds` on every command) and in the JSON summary printed
last. On the hosted Linux leg this step took
12 minutes with no line of output (metacraft-github-actions job 143962215118).
"""
import argparse
from contextlib import ExitStack, contextmanager
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('native_status_fixture',
                                              HERE / 'test-windows-cmd-status.py')
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def write_fixture(path, text):
    # The actual installer contains Unicode comments, and its Bash body must
    # retain LF even when this fixture is driven by native Windows Python.
    path.write_text(text, encoding='utf-8', newline='\n')


# The project declares path provisioning, as the recorders do on Linux and
# macOS, and its environment alone puts the tool's directory on PATH. The tool
# is a stand-in named like a real one (Repro resolves a path-mode tool by its
# executable name only), so the result does not depend on whether the host has
# Cap'n Proto installed; its output proves which executable the edge ran.
PATH_TOOL_RECIPE = """import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package devExecPathTool:
  defaultToolProvisioning path
  uses:
    "sh"
    "capnp"
  devEnv:
    prependPath "PATH", TOOLS
  build:
    let probe = shell(
      command = "capnp compile > probe.txt",
      actionId = "probe.capnp",
      extraOutputs = @["probe.txt"],
      cacheable = false)
    appendRegisteredActionToolIdentityRefs(probe.id, ["capnp"])
    discard target("probe", probe)
"""
PATH_TOOL_SCRIPT = """#!/bin/sh
case "$1" in --version) echo "Cap'n Proto version 1.0.2"; exit 0 ;; esac
echo "dev-env capnp: $*"
"""


def path_tool_case(root, installer, install_env, env, run, bash, expect_old, timed):
    """Run `dev-exec repro build` in path mode with the tool on the env's PATH only."""
    project = root / 'path tool project'
    project.mkdir()
    tools = root / 'dev env tools'
    tools.mkdir()
    write_fixture(tools / 'capnp', PATH_TOOL_SCRIPT)
    (tools / 'capnp').chmod(0o755)
    write_fixture(project / 'repro.nim',
                  PATH_TOOL_RECIPE.replace('TOOLS', json.dumps(str(tools))))
    build_env = dict(env, REPRO_TOOL_PROVISIONING='path')
    if shutil.which('capnp', path=build_env['PATH']):
        raise RuntimeError(
            'capnp is on the ambient PATH; the path-tool case would not show '
            'where Repro found it')
    with timed('path-tool installer'):
        code, output, error = run([bash, str(installer)], project,
                                  dict(install_env, MCL_CONSUMER_ROOT=str(project)))
    if code:
        raise RuntimeError('path-tool installer failed:\n' + output + error)
    wrapper = fixture.installed_wrapper_directory(root / 'github-path') / 'dev-exec'
    # From the project root: `repro build` selects its project from the
    # caller's directory, and the wrapper keeps that directory.
    with timed('path-tool dev-exec repro build'):
        code, output, error = run([bash, str(wrapper), 'repro', 'build'], project, build_env)
    probe = project / 'probe.txt'
    produced = probe.read_text(encoding='utf-8') if probe.is_file() else None
    row = {'installation': 'path-tool', 'wrapper': 'bash', 'status': code,
            'probe': produced}
    if expect_old:
        if code == 0 or 'not found in PATH' not in error:
            raise RuntimeError(
                'old wrapper did not refuse the dev-env path tool:\n' + output + error)
        row['intendedOldFailure'] = True
        return row
    if code != 0 or produced != 'dev-env capnp: compile\n':
        raise RuntimeError(
            'dev-exec repro build did not use the environment\'s path tool: '
            + repr(produced) + '\n' + output + error)
    return row


def runquota_companions(repro):
    """The RunQuota daemon and client that belong to the Windows CLI.

    A release bundle carries them beside the CLI. A source build
    (setup-reprobuild's Windows route) builds them from the selected RunQuota
    and names them in RUNQUOTAD_BIN and RUNQUOTA_BIN."""
    daemon, client = repro.with_name('runquotad.exe'), repro.with_name('runquota.exe')
    if not daemon.is_file() and not client.is_file():
        daemon = Path(os.environ.get('RUNQUOTAD_BIN', daemon))
        client = Path(os.environ.get('RUNQUOTA_BIN', client))
    return daemon, client

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repro', type=Path, required=True)
    parser.add_argument('--action-yml', type=Path, default=HERE / 'action.yml')
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--expect-old-cwd-bug', action='store_true')
    # Negative control for the path-tool case: the action's wrapper ran
    # `repro build|test` beside the environment, and a Repro whose path mode
    # is PATH-only refused the tool. Skips the recorder-based controls, which
    # fail for that wrapper by design.
    parser.add_argument('--expect-old-build-bypass', action='store_true')
    args = parser.parse_args()
    repro = args.repro.resolve(strict=True)
    bash = shutil.which('bash')
    if not repro.is_file() or not os.access(repro, os.X_OK) or not bash:
        parser.error('a real executable Repro CLI and Bash are required')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    streams = args.report.with_suffix('.streams')
    streams.mkdir()
    commands = []
    timings = []

    @contextmanager
    def timed(name):
        # Printed as the case finishes, so a slow case is visible in the live
        # log and not only in the report written at the end.
        # `completed` is false when the case raised (its failure follows).
        start = time.monotonic()
        completed = False
        try:
            yield
            completed = True
        finally:
            seconds = round(time.monotonic() - start, 3)
            timings.append({'case': name, 'seconds': seconds, 'completed': completed})
            print(f'case {name}: {seconds:.3f}s' + ('' if completed else ' (raised)'), flush=True)

    def run(argv, cwd, env, timeout=600):
        # Files retain diagnostics without waiting for EOF from a daemon that
        # inherited stdout. subprocess owns and waits for its own client only.
        stem = streams / str(len(commands))
        out, err = stem.with_suffix('.stdout'), stem.with_suffix('.stderr')
        start = time.monotonic()
        with out.open('xb') as stdout, err.open('xb') as stderr:
            result = subprocess.run(argv, cwd=cwd, env=env, stdout=stdout,
                                    stderr=stderr, timeout=timeout)
        commands.append({'argv': [str(x) for x in argv], 'cwd': str(cwd),
                          'exit': result.returncode, 'stdout': str(out), 'stderr': str(err),
                          'seconds': round(time.monotonic() - start, 3)})
        return (result.returncode, out.read_bytes().decode('utf-8', errors='replace'),
                err.read_bytes().decode('utf-8', errors='replace'))

    rows = []
    try:
        with tempfile.TemporaryDirectory(prefix='shared-dev-exec-cwd-') as temporary, ExitStack() as cleanup:
            root = Path(temporary)
            consumer = root / 'setup project'
            nested = consumer / 'src' / 'nested directory'
            nested.mkdir(parents=True)
            write_fixture(consumer / 'repro.nim',
                'import repro_project_dsl\npackage wrapperFixture:\n'
                '  devEnv:\n    setEnv "GHA_CWD_FIXTURE", "setup-project"\n')
            write_fixture(consumer / 'input.txt', 'root input')
            write_fixture(nested / 'input.txt', 'nested input')
            child = root / 'report child.py'
            write_fixture(child,
                'import json,os,sys\nfrom pathlib import Path\n'
                'print(json.dumps({"cwd":str(Path.cwd()),'
                '"environment":os.environ.get("GHA_CWD_FIXTURE"),'
                '"input":Path("input.txt").read_text(encoding="utf-8"),"args":sys.argv[1:]}))\n'
                'sys.exit(int(sys.argv[-1]))\n')
            home = root / 'private home'
            home.mkdir()
            env = dict(os.environ, PATH=str(repro.parent) + os.pathsep + os.environ['PATH'])
            env['GHA_CWD_FIXTURE'] = 'wrong-ambient-value'
            if os.name == 'nt':
                # The existing native status fixture requires a clean real Git
                # consumer and immutable environment inputs. Keep its guards.
                template = root / 'empty git template'
                hooks = root / 'empty git hooks'
                template.mkdir()
                hooks.mkdir()
                write_fixture(consumer / '.gitignore', '.repro/\n')
                git = shutil.which('git')
                if not git:
                    raise RuntimeError('real Git is required by the native status fixture')
                for tail in [
                        ['init', '--template=' + str(template)],
                        ['config', 'core.hooksPath', str(hooks)],
                        ['config', 'core.fsmonitor', 'false'],
                        ['add', '.'],
                        ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                          '-c', 'commit.gpgsign=false', 'commit', '-m', 'fixture environment']]:
                    code, output, error = run([git, '-C', str(consumer), *tail], consumer, env)
                    if code:
                        raise RuntimeError('native consumer fixture preparation failed:\n' + output + error)
                # Reuse the native fixture's private-pipe identity check. Never
                # adopt or terminate a runner daemon, or leave an owned daemon
                # holding the temporary consumer's directory during cleanup.
                daemon_exe, quota_exe = runquota_companions(repro)
                if not daemon_exe.is_file() or not quota_exe.is_file():
                    raise RuntimeError('the real SDK RunQuota companions are required')
                endpoint = r'\\.\pipe\gha-cwd-' + uuid.uuid4().hex
                env['RUNQUOTA_SOCKET'] = endpoint
                daemon_out = cleanup.enter_context((streams / 'daemon.stdout').open('xb'))
                daemon_err = cleanup.enter_context((streams / 'daemon.stderr').open('xb'))
                # A pipe named outright has no directory of its own, so the
                # daemon keeps its lease file in its state directory (the
                # host identity file's), C:\ProgramData\runquota by default.
                # Keep that state private to this fixture. runquotad never
                # creates the directory itself.
                state = root / 'runquota-state'
                state.mkdir()
                daemon = subprocess.Popen([
                    str(daemon_exe), '--socket', endpoint,
                    '--host-identity-file', str(state / 'host-id')],
                    cwd=root, env=env, stdout=daemon_out, stderr=daemon_err)

                def settle_owned_daemon():
                    if daemon.poll() is None:
                        daemon.terminate()  # Popen retains this exact native HANDLE.
                    daemon.wait(timeout=10)

                cleanup.callback(settle_owned_daemon)
                deadline = time.monotonic() + 20
                while True:
                    if daemon.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError('owned private RunQuota did not become ready')
                    code, output, error = run([str(quota_exe), 'status', '--json'], root, env,
                                              timeout=deadline - time.monotonic())
                    if code == 0:
                        fixture.daemon_identity(daemon, endpoint)
                        break
                    time.sleep(0.2)
            # First prove real provider activation succeeds. An unrelated
            # compiler/SDK error cannot count as the intended old failure.
            with timed('activation baseline (repro exec)'):
                code, output, error = run([str(repro), 'exec', str(consumer), '--',
                                            sys.executable, str(child), '0'], consumer, env)
                if code or json.loads(output.strip().splitlines()[-1])['environment'] != 'setup-project':
                    raise RuntimeError('actual CLI activation baseline failed:\n' + output + error)
            install_env = dict(env, HOME=str(home), USERPROFILE=str(home),
                                RUNNER_OS='Windows' if os.name == 'nt' else 'Linux',
                                RUNNER_TEMP=str(root / 'runner temp'),
                                GITHUB_ENV=str(root / 'github-env'),
                                GITHUB_PATH=str(root / 'github-path'),
                                GITHUB_ACTION_PATH=str(args.action_yml.resolve().parent),
                                MCL_CONSUMER_ROOT=str(consumer))
            (root / 'runner temp').mkdir()
            for name in ('github-env', 'github-path'):
                (root / name).touch()
            installer = root / 'install-wrapper.sh'
            write_fixture(installer, fixture.installer_body(args.action_yml.resolve()))
            with timed('first installer'):
                code, output, error = run([bash, str(installer)], consumer, install_env)
                if code:
                    raise RuntimeError('actual installer failed:\n' + output + error)
            first_directory = fixture.installed_wrapper_directory(root / 'github-path')
            # A second setup shares both HOME and RUNNER_TEMP. Its project
            # binding must not redirect the first installation's commands.
            second = root / 'second setup project'
            second_nested = second / 'src' / 'nested directory'
            second_nested.mkdir(parents=True)
            write_fixture(second / 'repro.nim',
                (consumer / 'repro.nim').read_text(encoding='utf-8').replace('setup-project', 'second-project'))
            write_fixture(second_nested / 'input.txt', 'second nested input')
            with timed('second installer'):
                code, output, error = run([bash, str(installer)], second,
                                          dict(install_env, MCL_CONSUMER_ROOT=str(second)))
                if code:
                    raise RuntimeError('second actual installer failed:\n' + output + error)
            second_directory = fixture.installed_wrapper_directory(root / 'github-path')
            if not args.expect_old_cwd_bug and first_directory == second_directory:
                raise RuntimeError('two setups replaced the same wrapper installation')
            native_tools = {}
            if os.name == 'nt':
                pwsh, cmd = shutil.which('pwsh'), shutil.which('cmd.exe')
                if not pwsh or not cmd:
                    raise RuntimeError('real PowerShell and CMD are required on Windows')
                native_tools = {'pwsh': pwsh, 'cmd': cmd}
            for installation, directory, working_directory, marker, input_text in [
                    ('first', first_directory, nested, 'setup-project', 'nested input'),
                    ('second', second_directory, second_nested, 'second-project', 'second nested input')]:
                wrapper = directory / 'dev-exec'
                wrappers = [('bash', [bash, str(wrapper)])]
                if native_tools:
                    wrappers.extend([
                        ('pwsh', [native_tools['pwsh'], '-NoProfile', '-File',
                                  str(wrapper.with_suffix('.ps1'))]),
                        ('cmd', [])])
                for name, prefix in wrappers:
                    for status in (0, 19):
                        with timed(f'{installation} {name} wrapper, status {status}'):
                            tail = [sys.executable, str(child), '', 'space argument', str(status)]
                            argv = (fixture.write_cmd_driver(
                                root / f'case-{installation}-{status}.cmd', wrapper.with_suffix('.cmd'),
                                tail, native_tools['cmd']) if name == 'cmd' else prefix + tail)
                            code, output, error = run(argv, working_directory, env)
                            intended_old = code != 0 and 'dev-env target module not found:' in error
                            if args.expect_old_cwd_bug:
                                if not intended_old:
                                    raise RuntimeError('old wrapper did not fail at nested recipe selection:\n' + output + error)
                                rows.append({'installation': installation, 'wrapper': name,
                                              'status': status, 'intendedOldFailure': True})
                                continue
                            if code != status:
                                raise RuntimeError('wrong child status:\n' + output + error)
                            observed = json.loads(output.strip().splitlines()[-1])
                            expected = {'cwd': str(working_directory), 'environment': marker,
                                        'input': input_text, 'args': ['', 'space argument', str(status)]}
                            # Windows may expand a temporary directory's 8.3 name.
                            # Require the same physical directory, not its spelling.
                            same_directory = Path(observed['cwd']).samefile(working_directory)
                            if not same_directory or any(
                                    observed[key] != expected[key] for key in ('environment', 'input', 'args')):
                                raise RuntimeError('cwd/environment/argv/relative input changed: '
                                                    + repr({'expected': expected, 'observed': observed}))
                            rows.append({'installation': installation, 'wrapper': name,
                                          'status': status, 'expected': expected, 'observed': observed,
                                          'sameDirectory': same_directory})
            if native_tools and not args.expect_old_cwd_bug:
                # What a pwsh step does: call the wrapper in-process with
                # tokens PowerShell's binder and `pwsh -File` would split.
                with timed('first pwsh-in-process wrapper'):
                    tokens = ['--path:src', '-d:release', '-x:y', '/opt:val', 'a:b']
                    ps_python = sys.executable.replace("'", "''")
                    command = ("& '" + str(first_directory / 'dev-exec.ps1').replace("'", "''") +
                                "' '" + ps_python + "' '" + str(child).replace("'", "''") +
                                "' " + ' '.join(tokens) + " 'space argument' 0; exit $LASTEXITCODE")
                    code, output, error = run([native_tools['pwsh'], '-NoProfile', '-Command',
                                                command], nested, env)
                    observed = json.loads(output.strip().splitlines()[-1])['args'] if code == 0 else None
                    if observed != tokens + ['space argument', '0']:
                        raise RuntimeError('colon arguments changed through the pwsh wrapper:\n'
                                            + repr(observed) + '\n' + output + error)
                    rows.append({'installation': 'first', 'wrapper': 'pwsh-in-process',
                                  'status': 0, 'expected': tokens, 'observed': observed})
            if os.name != 'nt' and not args.expect_old_cwd_bug:
                # `dev-exec repro build` must see what a developer's does: a
                # path-mode tool that only the project's environment puts on
                # PATH (as a flake dev shell does). Run beside the
                # environment, Repro finds no such tool and refuses.
                with timed('path-tool case'):
                    rows.append(path_tool_case(
                        root, installer, install_env, env, run, bash,
                        args.expect_old_build_bypass, timed))
            if not args.expect_old_cwd_bug and not args.expect_old_build_bypass:
                with timed('provisioning argument controls (test-repro-exec.py)'):
                    code, output, error = run([
                        sys.executable, str(HERE / 'test-repro-exec.py'),
                        'ProvisioningArguments'], consumer,
                        dict(env, GHA_TEST_ACTION_YML=str(args.action_yml.resolve())))
                if code:
                    raise RuntimeError('generated provisioning argument controls failed:\n' +
                                        output + error)
            if (os.name == 'nt' and not args.expect_old_cwd_bug
                    and not args.expect_old_build_bypass):
                # Run every existing special-dispatch and generic status case,
                # not a new approximation of their CMD invocation boundary.
                with timed('native status controls (test-windows-cmd-status.py)'):
                    code, output, error = run([
                        sys.executable, str(HERE / 'test-windows-cmd-status.py'),
                        '--action-yml', str(args.action_yml.resolve()), '--repro', str(repro),
                        '--runquotad', str(runquota_companions(repro)[0]),
                        '--runquota', str(runquota_companions(repro)[1]),
                        '--consumer', str(consumer), '--profile-input', str(consumer / 'repro.nim'),
                        '--report', str(args.report.with_name('native-status-result.json'))], consumer, env)
                if code:
                    raise RuntimeError('existing whole native status controls failed:\n' + output + error)
    finally:
        write_fixture(args.report, json.dumps({'repro': str(repro),
            'action': str(args.action_yml.resolve()), 'platform': sys.platform,
            'expectOldFailure': args.expect_old_cwd_bug,
            'expectOldBuildBypass': args.expect_old_build_bypass, 'cases': rows,
            'commands': commands, 'timings': timings,
            'nativeWindows': os.name == 'nt'}, indent=2) + '\n')
    print(json.dumps({'cases': len(rows), 'nativeWindows': os.name == 'nt',
                      'expectedOldFailure': args.expect_old_cwd_bug,
                      'timings': timings}))


if __name__ == '__main__':
    main()

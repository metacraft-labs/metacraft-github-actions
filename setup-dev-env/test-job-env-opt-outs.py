"""A job can keep setup-dev-env's Git credential and build environment out of
its later steps.

Two opt-outs, both off by default:

- The Git credential: there is none to opt out of. Whatever `git-access`
  says, setup-dev-env authenticates only its own steps and leaves later steps
  no `GIT_CONFIG_*`, no token file, no Nix access token and no github.com
  netrc entry (`write` is accepted and warned about). It records the job's
  Git configuration and any credential already there before anything runs,
  and a closing step fails the action if one appeared, so a nested action
  that installs one anyway (an older setup-nix) is caught, not trusted.
- `export-build-env: false`, forwarded to setup-reprobuild. A source build's
  environment then goes to the files setup-reprobuild's `build-env-dir` names
  instead of to the job. This action's own `repro exec` check loads it from
  there, so the CLI is still verified with the environment it was built for.

Why: nim-libvterm's native Windows ARM64 leg refuses inherited Git runtime
configuration before its own checkout, and refuses an inherited RunQuota or
toolchain before building RunQuota natively. setup-dev-env exported both.

How: the steps' real bodies and scripts run under bash with a temporary
RUNNER_TEMP, GITHUB_ENV and GITHUB_OUTPUT, and their output files are read
back. The `repro exec` check runs against a stand-in `repro`. It is a short
script that runs its command only when the loaded build environment is
present. The real CLI is not what this checks: the property is which
environment the step hands it. The end-to-end case then runs the real
setup-nix/configure-git-auth.sh under the job environment the recording step
produced.
"""
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
ACTION = HERE / 'action.yml'
WINDOWS = os.name == 'nt'

VALIDATE = 'Validate env-flavor'
RECORD = 'Record the job\'s Git configuration'
CHECK = 'Check that later steps get no GitHub credential'
HAND_OVER = 'Hand the compatibility token to the job\'s later steps'
REVOKE = 'Revoke this action\'s GitHub token'
VERIFY = 'Verify Reprobuild development-environment execution'
INSTALL = 'Install the repro CLI (reprobuild)'
GIT_KEYS = ('GIT_CONFIG_COUNT', 'GIT_CONFIG_PARAMETERS')


def action_text():
    return ACTION.read_text(encoding='utf-8')


def step(name):
    marker = '    - name: ' + name + '\n'
    text = action_text()
    if marker not in text:
        raise AssertionError('action.yml has no step named ' + repr(name))
    return text.split(marker, 1)[1].split('\n    - name: ', 1)[0]


def step_body(name, substitutions=()):
    body = step(name).split('      run: |\n', 1)[1]
    text = '\n'.join(line[8:] if line.startswith('        ') else line
        for line in body.splitlines()) + '\n'
    for old, new in substitutions:
        text = text.replace(old, new)
    return text


def step_script(name):
    """The script a one-line `run: bash "${GITHUB_ACTION_PATH}/x.sh"` names."""
    run = step(name).split('      run: ', 1)[1].splitlines()[0]
    prefix = 'bash "${GITHUB_ACTION_PATH}/'
    if not run.startswith(prefix):
        raise AssertionError(name + ' does not run a script: ' + run)
    return HERE / run[len(prefix):].rstrip('"')


def read_env(path):
    result = {}
    if path.exists():
        for line in path.read_text(encoding='utf-8').splitlines():
            if line:
                name, _, value = line.partition('=')
                result[name] = value
    return result


def clean_environment(**extra):
    env = {name: value for name, value in os.environ.items()
        if not name.startswith('GIT_CONFIG') and name != 'MCL_JOB_CREDENTIALS_DIR'}
    env.update(extra)
    return env


class Base(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='setup-dev-env-opt-outs-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.runner_temp = self.root / 'runner_temp'
        self.runner_temp.mkdir()
        self.github_env = self.root / 'github_env'
        self.github_output = self.root / 'github_output'
        self.github_env.write_text('')
        self.github_output.write_text('')

    def bash(self, script, **env):
        # Nix's configuration is the job's, not this machine's user's: an
        # access token in the developer's own nix.conf is not this action's.
        nix_conf_dir = self.root / 'nix-etc'
        nix_conf_dir.mkdir(exist_ok=True)
        (nix_conf_dir / 'nix.conf').touch()
        env.setdefault('NIX_CONF_DIR', str(nix_conf_dir))
        env.setdefault('NIX_USER_CONF_FILES', str(nix_conf_dir / 'nix.conf'))
        env.setdefault('HOME', str(self.root / 'home'))
        Path(env['HOME']).mkdir(exist_ok=True)
        return subprocess.run(
            ['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', script],
            env=clean_environment(RUNNER_TEMP=str(self.runner_temp),
                                  GITHUB_ENV=str(self.github_env),
                                  GITHUB_OUTPUT=str(self.github_output),
                                  GITHUB_ACTION_PATH=str(HERE), **env),
            capture_output=True, text=True, timeout=120)


class ValidateGitAccess(Base):
    def validate(self, access):
        env = {'ENV_FLAVOR': 'reprobuild', 'GIT_ACCESS': access,
            'MCL_CONSUMER_ROOT': str(self.root)}
        return self.bash(step_body(VALIDATE), **env)

    def test_the_inputs_arrive_through_the_environment(self):
        validate = step(VALIDATE)
        self.assertIn('        ENV_FLAVOR: ${{ inputs.env-flavor }}\n', validate)
        self.assertIn('        GIT_ACCESS: ${{ inputs.git-access }}\n', validate)
        self.assertNotIn('${{', step_body(VALIDATE))

    def test_none_is_accepted(self):
        done = self.validate('none')
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_read_and_write_are_still_accepted(self):
        for access in ('read', 'write'):
            done = self.validate(access)
            self.assertEqual(done.returncode, 0, access + ': ' + done.stderr)

    def test_a_misspelt_value_names_all_three(self):
        done = self.validate('push')
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("git-access must be 'read', 'write' or 'none'", done.stderr)


class RecordGitAccess(Base):
    def record(self, access='none', **env):
        return self.bash(step_body(RECORD), GIT_ACCESS=access, **env)

    def test_recording_hands_later_steps_nothing(self):
        done = self.record()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(read_env(self.github_env), {})
        self.assertEqual(list(self.runner_temp.iterdir()), [])
        self.assertEqual(read_env(self.github_output).get('credentials'), '')

    def test_write_is_accepted_and_warned_about(self):
        done = self.record('write')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('git-access write is ignored', done.stdout)
        self.assertEqual(read_env(self.github_env), {})

    def test_a_credential_already_there_is_recorded(self):
        existing = self.runner_temp / 'older-setup-nix'
        existing.mkdir(mode=0o700)
        (existing / 'git-token').write_text('ghs_test_sentinel_token\n')
        done = self.record(MCL_JOB_CREDENTIALS_DIR=str(existing))
        self.assertEqual(done.returncode, 0, done.stderr)
        found = read_env(self.github_output).get('credentials', '')
        self.assertIn('git-token', found)
        self.assertNotIn('ghs_test_sentinel_token', self.github_output.read_text())

    def test_the_starting_git_configuration_is_an_output(self):
        done = self.record(GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='core.autocrlf',
            GIT_CONFIG_VALUE_0='false')
        self.assertEqual(done.returncode, 0, done.stderr)
        outputs = read_env(self.github_output)
        self.assertEqual(outputs.get('git-config-count'), '1')
        self.assertEqual(outputs.get('git-config-parameters'), 'unset')

    def test_no_installer_configures_git_afterwards(self):
        # End to end: the real configure-git-auth.sh after the recording step,
        # with a token in its environment.
        done = self.record()
        self.assertEqual(done.returncode, 0, done.stderr)
        configure = ROOT / 'setup-nix' / 'configure-git-auth.sh'
        done = self.bash('bash "' + str(configure) + '"', GH_TOKEN='ghs_test_sentinel_token')
        self.assertEqual(done.returncode, 0, done.stderr)
        exported = read_env(self.github_env)
        self.assertFalse([n for n in exported if n.startswith('GIT_CONFIG')], exported)
        holders = [p for p in self.root.rglob('*') if p.is_file()
                    and 'ghs_test_sentinel_token' in p.read_text(errors='replace')]
        self.assertEqual(holders, [])


class CheckGitUntouched(Base):
    def check(self, start_count, start_parameters='unset', start_credentials='', **env):
        return self.bash('bash "' + str(step_script(CHECK)) + '"',
            START_GIT_CONFIG_COUNT=start_count,
            START_GIT_CONFIG_PARAMETERS=start_parameters,
            START_CREDENTIALS=start_credentials, **env)

    def test_an_unchanged_configuration_passes(self):
        self.assertEqual(self.check('unset').returncode, 0)
        done = self.check('1', GIT_CONFIG_COUNT='1')
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_a_job_scoped_credential_installed_anyway_fails(self):
        done = self.check('unset', GIT_CONFIG_COUNT='3')
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('must leave later steps no GitHub credential', done.stderr)

    def test_new_git_config_parameters_fail(self):
        done = self.check('unset', GIT_CONFIG_PARAMETERS="'http.extraheader'='x'")
        self.assertNotEqual(done.returncode, 0)

    def credential_dir(self):
        directory = self.runner_temp / 'mcl-job-credentials.test'
        directory.mkdir(mode=0o700)
        return directory

    def test_a_token_file_fails(self):
        for name in ('git-token', 'nix-access-tokens.conf'):
            with self.subTest(name=name):
                directory = self.credential_dir()
                (directory / name).write_text('x\n')
                done = self.check('unset', MCL_JOB_CREDENTIALS_DIR=str(directory))
                self.assertNotEqual(done.returncode, 0)
                self.assertIn(name, done.stderr)
                (directory / name).unlink()
                done = self.check('unset', MCL_JOB_CREDENTIALS_DIR=str(directory))
                self.assertEqual(done.returncode, 0, done.stderr)
                directory.rmdir()

    def test_a_github_netrc_entry_fails_and_a_cache_entry_does_not(self):
        directory = self.credential_dir()
        (directory / 'netrc').write_text('machine cache.example.invalid password p\n')
        done = self.check('unset', MCL_JOB_CREDENTIALS_DIR=str(directory))
        self.assertEqual(done.returncode, 0, done.stderr)
        (directory / 'netrc').write_text('machine github.com login x-access-token password p\n')
        done = self.check('unset', MCL_JOB_CREDENTIALS_DIR=str(directory))
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('github.com entry', done.stderr)

    def test_a_nix_access_token_fails(self):
        done = self.check('unset', NIX_CONFIG='access-tokens = github.com=x\n')
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('NIX_CONFIG', done.stderr)
        done = self.check('unset', NIX_CONFIG='access-tokens = gitlab.example=x\n')
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_one_an_earlier_step_left_is_a_warning(self):
        directory = self.credential_dir()
        (directory / 'git-token').write_text('x\n')
        done = self.check('unset', start_credentials='a token file',
                          MCL_JOB_CREDENTIALS_DIR=str(directory))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('an earlier step left later steps a GitHub credential', done.stderr)


STAND_IN_REPRO = '''#!/usr/bin/env bash
# `repro exec -- <command...>`: run the command only when the build
# environment the source build wrote is present.
[ "$1" = exec ] && [ "$2" = -- ] || exit 64
[ "${RUNQUOTAD_BIN:-}" = /kept/runquotad ] || { echo "RUNQUOTAD_BIN not loaded" >&2; exit 65; }
command -v kept-tool >/dev/null || { echo "build path not loaded" >&2; exit 66; }
shift 2
exec "$@"
'''


@unittest.skipIf(WINDOWS, 'stand-ins are POSIX scripts')
class VerifyLoadsTheBuildEnvironment(Base):
    def setUp(self):
        super().setUp()
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        repro = self.bin / 'repro'
        repro.write_text(STAND_IN_REPRO)
        repro.chmod(repro.stat().st_mode | stat.S_IXUSR)
        self.kept_path = self.root / 'kept-path'
        self.kept_path.mkdir()
        tool = self.kept_path / 'kept-tool'
        tool.write_text('#!/bin/sh\n')
        tool.chmod(0o755)
        self.build_env = self.root / 'build-env'
        self.build_env.mkdir()
        (self.build_env / 'env').write_text('RUNQUOTAD_BIN=/kept/runquotad\n')
        (self.build_env / 'path').write_text(str(self.kept_path) + '\n')

    def verify(self, **env):
        path = str(self.bin) + os.pathsep + os.environ['PATH']
        return self.bash(step_body(VERIFY), PATH=path, **env)

    def test_the_check_runs_with_the_files_loaded(self):
        done = self.verify(BUILD_ENV_DIR=str(self.build_env))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn('setup-dev-env: repro exec witness v1', done.stdout)

    def test_without_the_files_the_stand_in_refuses(self):
        # Control: the stand-in really depends on the loaded environment.
        done = self.verify()
        self.assertNotEqual(done.returncode, 0)


class Wiring(unittest.TestCase):
    def test_the_build_env_input_reaches_setup_reprobuild(self):
        self.assertIn('export-build-env: ${{ inputs.export-build-env }}', step(INSTALL))

    def test_the_verify_step_gets_the_directory(self):
        self.assertIn('BUILD_ENV_DIR: ${{ steps.repro-cli.outputs.build-env-dir }}', step(VERIFY))

    def test_the_declaration_is_recorded_before_any_installer(self):
        text = action_text()
        record = text.index('    - name: ' + RECORD + '\n')
        for installer in ('uses: metacraft-labs/metacraft-github-actions/setup-nix@',
                          'uses: metacraft-labs/metacraft-github-actions/clone-siblings@'):
            first = text.index(installer)
            self.assertLess(record, first, installer)

    def test_only_the_compatibility_hand_over_and_the_revocation_follow_the_check(self):
        # The check refuses any credential left for later steps, so the one
        # that compatibility mode leaves on purpose can only come after it.
        # Every other step comes before it.
        text = action_text()
        names = [chunk.split('\n', 1)[0] for chunk in text.split('\n    - name: ')[1:]]
        self.assertEqual(names[-3:], [CHECK, HAND_OVER, REVOKE])
        compat = 'steps.action-token.outputs.compat'
        self.assertIn("      if: ${{ " + compat + " == 'true' || " + compat + " == 'gh-token' }}\n",
                      step(HAND_OVER))
        self.assertIn(compat + " != 'true'", step(REVOKE))
        check = step(CHECK)
        self.assertNotIn('      if: ', check)
        self.assertIn('START_GIT_CONFIG_COUNT: ${{ steps.git-access.outputs.git-config-count }}', check)
        self.assertIn('START_CREDENTIALS: ${{ steps.git-access.outputs.credentials }}', check)
        self.assertIn('id: git-access', step(RECORD))


if __name__ == '__main__':
    unittest.main()

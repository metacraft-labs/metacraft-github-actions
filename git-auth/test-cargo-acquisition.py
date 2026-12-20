#!/usr/bin/env python3
"""Real private Cargo/Git acquisition through the step-scoped token channel

The existing loopback smart-HTTP fixture stands in for a private forge using
only a recognizable synthetic noncredential. Git, Cargo and optional selected
Repro are real processes; no acquisition/activation boundary is mocked. Each
arm starts with a cold Cargo home and verifies the exact committed checkout.
Default runs the direct Cargo control; --repro additionally requires actual
recipe activation. Explicit unavailable --repro fails, never skips.
"""
from __future__ import annotations

import argparse
import base64
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
fixture = runpy.run_path(str(ROOT / 'git-auth/test-private-global-config.py'),
                        run_name='private_git_fixture')
PrivateGlobalConfig = fixture['PrivateGlobalConfig']
TOKEN = fixture['TOKEN']
REPRO = None
STEP_TOKEN_ENV = ROOT / 'refresh-build-auth/step-token-env.sh'


class CargoGitAcquisition(PrivateGlobalConfig):
    """Real Cargo/Git acquisition, with a cold Cargo home for every arm."""

    def setUp(self):
        super().setUp()
        # Isolate Git's home/credentials without relocating an already selected
        # Rustup toolchain. Hosted Cargo can be a proxy, unlike the standalone
        # Cargo in the owning Nix shell. Preserve the provider's documented root.
        if 'RUSTUP_HOME' not in self.env:
            self.env['RUSTUP_HOME'] = str(Path.home() / '.rustup')
        self.cargo = shutil.which('cargo')
        self.bash = shutil.which('bash')
        self.assertIsNotNone(self.cargo, 'the declared Cargo tool is required')
        self.assertIsNotNone(self.bash, 'the declared Bash tool is required')
        # Match the established native fixture: CreateProcess's bare-name
        # search may precede PATH with System32. Keep proxy names (e.g. cargo)
        # intact rather than resolving their symlink to a manager executable.
        self.cargo = str(Path(self.cargo).absolute())
        self.bash = str(Path(self.bash).absolute())
        seed = self.base / 'seed'
        (seed / 'src').mkdir()
        (seed / 'Cargo.toml').write_text(
            '[package]\nname="private-control"\nversion="0.1.0"\nedition="2021"\n')
        (seed / 'src/lib.rs').write_text('pub const WITNESS: u32 = 37;\n')
        self.git('-C', str(seed), 'add', '.')
        self.git('-C', str(seed), '-c', 'user.name=Control', '-c',
                  'user.email=control@example.invalid', '-c', 'commit.gpgsign=false',
                  'commit', '-qm', 'real crate')
        self.rev = self.git('-C', str(seed), 'rev-parse', 'HEAD').stdout.strip()
        self.git('-C', str(seed), 'push', '-q', str(self.web / 'owned/private.git'), 'HEAD:master')

    def fetch(self, name, *, authenticated=False, repro=False):
        consumer = self.base / name
        consumer.mkdir()
        (consumer / 'src').mkdir()
        (consumer / 'src/lib.rs').write_text('pub fn consumer() {}\n')
        (consumer / 'Cargo.toml').write_text(
            '[package]\nname="consumer"\nversion="0.1.0"\nedition="2021"\n'
            '[dependencies]\nprivate-control={git="' + self.url +
            'owned/private.git",rev="' + self.rev + '"}\n')
        cargo_home = consumer / 'cargo-home'
        env = dict(self.env, CARGO_HOME=str(cargo_home),
                    CARGO_NET_GIT_FETCH_WITH_CLI='true', CARGO_NET_RETRY='0')
        if authenticated:
            # The step-scoped channel setup-dev-env's own steps and
            # refresh-build-auth give the one step that fetches: the token in
            # this process's environment (GIT_CONFIG_* helper entries), never
            # in GITHUB_ENV or a file.
            env = dict(env, STEP_GITHUB_TOKEN=TOKEN,
                        STEP_GITHUB_TOKEN_URL_BASE=self.url.rstrip('/'))
        command = [self.cargo, 'fetch', '--manifest-path', str(consumer / 'Cargo.toml')]
        if repro:
            project = self.base / 'activation-project'
            project.mkdir(exist_ok=True)
            (project / 'repro.nim').write_text(
                'import repro_project_dsl\npackage authFixture:\n'
                '  devEnv:\n    setEnv "GHA_AUTH_FIXTURE", "active"\n')
            command = [REPRO, 'exec', str(project), '--', sys.executable, '-c',
                        'import os,sys,subprocess; assert os.environ.get("GHA_AUTH_FIXTURE") == "active"; '
                        'sys.exit(subprocess.call(sys.argv[1:]))', *command]
        if authenticated:
            # Outermost, as refresh-build-auth's `run:` wraps the command.
            command = [self.bash, '-c', '. "$1"; shift; exec "$@"', 'step',
                        str(STEP_TOKEN_ENV), *command]
        # As in the owning wrapper fixture, Repro can start a service which
        # inherits its output handles. Files observe the command's completion;
        # pipes would wait for the unrelated lifetime of the inherited handle.
        with (consumer / 'stdout').open('w') as output, (consumer / 'stderr').open('w') as error:
            result = subprocess.run(command, cwd=consumer, env=env, stdout=output,
                                    stderr=error, text=True, timeout=600)
        result.stdout = (consumer / 'stdout').read_text()
        result.stderr = (consumer / 'stderr').read_text()
        for secret in (TOKEN, base64.b64encode(('x-access-token:' + TOKEN).encode()).decode()):
            self.assertNotIn(secret, result.stdout + result.stderr)
            for config in cargo_home.rglob('config'):
                self.assertNotIn(secret, config.read_text(errors='replace'))
        if result.returncode == 0:
            witnesses = list((cargo_home / 'git/checkouts').rglob('payload'))
            self.assertEqual(len(witnesses), 1)
            self.assertEqual(witnesses[0].read_text(), 'actual committed source\n')
            self.assertEqual(self.git('-C', str(witnesses[0].parent), 'rev-parse', 'HEAD').stdout.strip(), self.rev)
            self.assertIn('ok /owned/', self.journal.read_text())
            # Through a challenge: Cargo's Git sent the first request bare and
            # the step's credential helper answered the 401.
            self.assertIn('none /owned/', self.journal.read_text())
        return result

    def test_cargo_uses_the_step_token_and_no_later_step_does(self):
        negative = self.fetch('without-step-token')
        self.assertNotEqual(negative.returncode, 0)
        self.assertIn('none /owned/', self.journal.read_text(), negative.stdout + negative.stderr)
        positive = self.fetch('with-step-token', authenticated=True)
        self.assertEqual(positive.returncode, 0, positive.stdout + positive.stderr)
        # A LATER step of the same job (same HOME, fresh Cargo home): the
        # step's environment is gone, and nothing under HOME carries the token.
        later = self.fetch('later-step')
        self.assertNotEqual(later.returncode, 0, 'a later step must not inherit the token')

    def test_actual_repro_cargo_uses_the_step_token(self):
        negative = self.fetch('repro-without-step-token', repro=True)
        self.assertNotEqual(negative.returncode, 0)
        self.assertIn('none /owned/', self.journal.read_text(), negative.stdout + negative.stderr)
        positive = self.fetch('repro-with-step-token', authenticated=True, repro=True)
        self.assertEqual(positive.returncode, 0, positive.stdout + positive.stderr)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--repro', help='absolute measured Repro CLI for real activation')
    args = parser.parse_args()
    if args.repro:
        REPRO = str(Path(args.repro).resolve())
        if not Path(REPRO).is_file() or not os.access(REPRO, os.X_OK):
            parser.error('--repro must name an executable')
    suite = unittest.TestSuite([
        CargoGitAcquisition('test_cargo_uses_the_step_token_and_no_later_step_does')])
    if REPRO:
        suite.addTest(CargoGitAcquisition('test_actual_repro_cargo_uses_the_step_token'))
    expected = 2 if REPRO else 1
    assert suite.countTestCases() == expected
    sys.exit(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful())

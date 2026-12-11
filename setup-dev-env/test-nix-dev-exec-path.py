"""The nix flavor's dev-exec wrapper puts nothing of $HOME on PATH.

The action's own "Install dev-exec wrapper (nix)" step runs unchanged under
bash with a private HOME, RUNNER_TEMP and GITHUB_PATH. Later steps are
modelled the way the runner builds their PATH: every GITHUB_PATH line,
newest first, ahead of the job's PATH. Nothing else is stood in for; the
`dev-exec` it writes runs against a `nix` that prints its arguments, since
only the PATH lookup is under test.

On a self-hosted runner $HOME outlives the job, so whatever another job left
in ~/.local/bin (here a `git` that records that it ran) must not reach a
later step through the wrapper's PATH entry. The checks:

- the wrapper is written to a directory of its own under RUNNER_TEMP, made
  for this run, and that directory alone is added to GITHUB_PATH;
- nothing under $HOME is created, written or put on PATH;
- a later step's `git` is the system's, and the planted one never runs;
- a later step's `dev-exec` is the wrapper this run wrote, not a stale one
  in ~/.local/bin, and two runs get two directories.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
STEP = 'Install dev-exec wrapper (nix)'


def step_body():
    source = (HERE / 'action.yml').read_text()
    step = source.split('    - name: ' + STEP + '\n', 1)[1]
    step = step.split('    - name: ', 1)[0].split('    # ---', 1)[0]
    body = step.split('      run: |\n', 1)[1]
    lines = []
    for line in body.splitlines():
        if line and not line.startswith('        '):
            break
        lines.append(line[8:] if line else '')
    return '\n'.join(lines) + '\n'


class NixDevExecPath(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='nix-dev-exec-')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / 'home'
        self.runner_temp = self.root / 'runner temp'
        self.consumer = self.root / 'consumer'
        for path in (self.home, self.runner_temp, self.consumer):
            path.mkdir()
        self.github_path = self.root / 'github-path'
        self.github_path.write_text('')
        self.script = self.root / 'install-step.sh'
        self.script.write_text(step_body())
        # What an earlier job left in the persistent home directory.
        self.marker = self.root / 'planted-git-ran'
        planted = self.home / '.local' / 'bin'
        planted.mkdir(parents=True)
        (planted / 'git').write_text(f'#!/bin/sh\necho ran >> "{self.marker}"\nexit 0\n')
        (planted / 'dev-exec').write_text(f'#!/bin/sh\necho stale-dev-exec >> "{self.marker}"\n')
        for name in ('git', 'dev-exec'):
            (planted / name).chmod(0o755)
        self.planted = sorted(str(p.relative_to(self.home)) for p in self.home.rglob('*'))
        # A `nix` that prints its arguments, for running the wrapper.
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        (self.tools / 'nix').write_text('#!/bin/sh\nprintf "nix:%s\\n" "$@"\n')
        (self.tools / 'nix').chmod(0o755)
        self.base_path = os.pathsep.join([str(self.tools), os.environ['PATH']])

    def install(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith(('GITHUB_', 'RUNNER_'))}
        env.update(HOME=str(self.home), RUNNER_TEMP=str(self.runner_temp),
                   GITHUB_PATH=str(self.github_path), MCL_CONSUMER_ROOT=str(self.consumer),
                   FLAKE_OVERRIDE_INPUTS='', NIX_ATTR='', NIX_DEVELOP_ARGS='',
                   PATH=self.base_path)
        result = subprocess.run([shutil.which('bash'), str(self.script)], cwd=self.consumer,
                                env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def later_step(self, command):
        """Run `command` in bash as a later step: GITHUB_PATH entries, newest
        first, ahead of the job's PATH."""
        added = [line for line in self.github_path.read_text().splitlines() if line]
        env = {k: v for k, v in os.environ.items() if not k.startswith(('GITHUB_', 'RUNNER_'))}
        env.update(HOME=str(self.home),
                   PATH=os.pathsep.join([*reversed(added), self.base_path]))
        return subprocess.run([shutil.which('bash'), '-c', command], cwd=self.consumer,
                              env=env, capture_output=True, text=True, timeout=60)

    def test_a_planted_home_tool_never_runs_in_a_later_step(self):
        self.install()
        result = self.later_step('command -v git; git --version')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        found = result.stdout.splitlines()[0]
        self.assertFalse(Path(found).is_relative_to(self.home), found)
        self.assertIn('git version', result.stdout)
        self.assertFalse(self.marker.exists(), 'the git planted in ~/.local/bin ran')

    def test_the_wrapper_is_in_a_fresh_directory_of_this_run_and_home_is_untouched(self):
        self.install()
        added = self.github_path.read_text().splitlines()
        self.assertEqual(len(added), 1, added)
        bin_dir = Path(added[0])
        self.assertTrue(bin_dir.is_relative_to(self.runner_temp), bin_dir)
        self.assertEqual(sorted(p.name for p in bin_dir.iterdir()), ['dev-exec'])
        self.assertEqual(oct(bin_dir.stat().st_mode & 0o777), oct(0o700))
        self.assertEqual(sorted(str(p.relative_to(self.home)) for p in self.home.rglob('*')),
                         self.planted)
        self.assertNotIn('local/bin', self.github_path.read_text())
        # A later step's dev-exec is this wrapper, which runs nix develop.
        result = self.later_step('command -v dev-exec; dev-exec echo hi')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.splitlines()[0], str(bin_dir / 'dev-exec'))
        self.assertIn('nix:develop', result.stdout)
        self.assertIn('nix:--command', result.stdout)
        self.assertFalse(self.marker.exists())
        # Another run gets another directory; the first is not reused.
        self.install()
        second = self.github_path.read_text().splitlines()
        self.assertEqual(len(second), 2)
        self.assertNotEqual(second[0], second[1])


if __name__ == '__main__':
    unittest.main()

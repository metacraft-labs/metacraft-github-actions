#!/usr/bin/env python3
"""The pinned POSIX dev shell provides PowerShell 7.

Windows-step suites on Linux drive real pwsh and find it with
shutil.which("pwsh"). GitHub-hosted runners have it; the dev shell must too.
Without it, inside this repository's own dev shell those suites fail in
setUp, and the pin resolver's Windows reader is skipped while the run passes.

This enters `nix-shell shell.nix` and requires both of:

- `command -v pwsh` succeeds, and the path is the shell's store path. An
  impure shell keeps the caller's PATH, and ubuntu-latest already has pwsh,
  so a host binary must not hide a shell that omitted it.
- `pwsh -NoProfile -Command '$PSVersionTable.PSVersion.Major'` prints a
  major version of at least 7.

The shell also exports REQUIRE_PWSH=1. That is what makes the pin resolver
fail, instead of skipping, when this pwsh is missing. Outside the shell the
variable is unset and that suite keeps its skip.
"""
import os
from pathlib import Path
import shutil
import subprocess
import unittest

REPO = Path(__file__).resolve().parent.parent
PROBE = """
set -eu
pwsh_path=$(command -v pwsh) || {
  printf '%s\\n' 'pwsh is not on PATH inside nix-shell shell.nix' >&2
  exit 1
}
printf '%s\\n' "$pwsh_path"
pwsh -NoProfile -Command '$PSVersionTable.PSVersion.Major'
printf '%s\\n' "REQUIRE_PWSH=${REQUIRE_PWSH-}"
""".strip()


class DevShellPwsh(unittest.TestCase):
    def test_nix_shell_provides_pwsh_7(self):
        nix_shell = shutil.which('nix-shell')
        self.assertIsNotNone(nix_shell, 'nix-shell is not on PATH')
        env = dict(os.environ)
        feature = 'extra-experimental-features = nix-command flakes'
        config = env.get('NIX_CONFIG', '')
        if feature not in config:
            env['NIX_CONFIG'] = (config.rstrip() + '\n' + feature + '\n').lstrip('\n')
        result = subprocess.run(
            [nix_shell, str(REPO / 'shell.nix'), '--run', PROBE],
            cwd=REPO, env=env, text=True, capture_output=True, timeout=900)
        detail = (result.stdout + result.stderr).strip()
        self.assertEqual(
            result.returncode, 0,
            'nix-shell shell.nix did not provide pwsh >= 7\n' + detail)
        lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
        self.assertGreaterEqual(len(lines), 2, result.stdout)
        self.assertRegex(
            lines[0], r'^/nix/store/.+/pwsh$',
            'pwsh is not the one shell.nix provides:\n' + result.stdout)
        majors = [line for line in lines[1:] if line.isdigit()]
        self.assertTrue(majors, 'no PowerShell major version in:\n' + result.stdout)
        self.assertGreaterEqual(int(majors[0]), 7, result.stdout)
        requires = [line.split('=', 1)[1] for line in lines
                    if line.startswith('REQUIRE_PWSH=')]
        self.assertEqual(requires, ['1'], result.stdout)


if __name__ == '__main__':
    unittest.main()

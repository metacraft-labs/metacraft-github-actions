#!/usr/bin/env python3
"""Hermetic controls for tools/check-fleet-repro-pin.sh.

No network, no Nix, no real host. Fake `ssh`, `nix`, `gh` and `curl` lead
PATH. The fake `ssh` runs the script's real probe with `bash -s` in a PATH
built for each fake host (its own `uname`, the real `readlink`/`realpath`/
`head`, and a `repro` when the host has one), so `command -v`, `readlink -f`
and the Nix wrapper layout (a profile symlink to `<out>/bin/repro`, a script
around `bin/.repro-wrapped`) are exercised for real. The fake `nix` answers
`nix eval` from a table per system and records each call.

  python3 -I tools/test-check-fleet-repro-pin.py [-v]
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / 'tools' / 'check-fleet-repro-pin.sh'
BASH = shutil.which('bash')

PIN = {
    'schema': 1,
    'tool': 'reprobuild',
    'owner': 'metacraft-labs',
    'repo': 'reprobuild',
    'rev': '3e219067023a25db49132c427de19227ef2be12c',
    'narHash': 'sha256-7M6itY9OLSzOgMhjbO1gF4X7Xj9giN8XT8vK+t9Zm3o=',
    'version': '0.2.38',
    'kind': 'agents-commit',
    'attrs': {'repro': 'default'},
}

FAKE_SSH = r'''#!@BASH@
# Fake ssh: skip options, take the host, ignore the remote command except to
# tell a PowerShell probe from the POSIX one.
set -u
printf '%s\n' "$*" >> "$FAKE/ssh.calls"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
host=$1
shift
dir="$FAKE/hosts/$host"
[ -d "$dir" ] || { echo "ssh: connect to host $host: No route to host" >&2; exit 255; }
[ ! -f "$dir/unreachable" ] || { echo "ssh: connect to host $host: Connection timed out" >&2; exit 255; }
case "$*" in
  powershell*)
    printf '%s\n' "$*" > "$dir/powershell.command"
    cat "$dir/windows.out"
    exit 0
    ;;
esac
[ ! -f "$dir/profile.out" ] || cat "$dir/profile.out"
[ ! -f "$dir/probe-dies" ] || exit 255
path="$dir/bin"
[ ! -f "$dir/path" ] || path=$(cat "$dir/path")
exec env -i HOME="$dir" PATH="$path" @BASH@ --noprofile --norc -s
'''

FAKE_NIX = r'''#!@BASH@
# Fake nix: answer `nix ... eval --raw <ref>#packages.<system>.<attr>.outPath`.
set -u
printf '%s\n' "$*" >> "$FAKE/nix.argv"
for a in "$@"; do
  case "$a" in
    *'#packages.'*)
      printf '%s\n' "$a" >> "$FAKE/nix.calls"
      attr=${a#*#packages.}
      system=${attr%%.*}
      [ ! -f "$FAKE/nix/$system.hang" ] || exec sleep 30
      [ -f "$FAKE/nix/$system" ] || { echo "error: no such system $system" >&2; exit 1; }
      printf '%s' "$(cat "$FAKE/nix/$system")"
      exit 0
      ;;
  esac
done
echo "fake nix: unexpected call: $*" >&2
exit 1
'''

FAKE_UNAME = r'''#!@BASH@
case "$1" in
  -s) echo "@KERNEL@" ;;
  -m) echo "@MACHINE@" ;;
  -n) echo "@HOST@" ;;
  *) echo "@KERNEL@" ;;
esac
'''

# What a Nix-built `<out>/bin/repro` looks like: a wrapper script that execs
# the hidden binary beside it by its absolute path.
WRAPPER = '''#!@BASH@ -e
exec -a "$0" "@OUT@/bin/.repro-wrapped" "$@"
'''
WRAPPED = '''#!@BASH@
echo "repro @VERSION@"
'''


def write_exec(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text.replace('@BASH@', BASH))
    path.chmod(0o755)


class FleetCheck(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='fleet-check-')
        self.addCleanup(temporary.cleanup)
        self.tmp = Path(temporary.name)
        self.fake = self.tmp / 'fake'
        self.bin = self.tmp / 'bin'
        self.store = self.tmp / 'store'
        (self.fake / 'nix').mkdir(parents=True)
        (self.fake / 'hosts').mkdir()
        write_exec(self.bin / 'ssh', FAKE_SSH)
        write_exec(self.bin / 'nix', FAKE_NIX)
        self.pin_file = self.tmp / 'reprobuild.json'
        self.pin_file.write_text(json.dumps(PIN))
        self.pinned = {}

    # --- fixtures ---------------------------------------------------------

    def output(self, name, version='0.2.38'):
        """A fake store output with the Nix wrapper layout."""
        out = self.store / name
        if not out.exists():
            write_exec(out / 'bin' / 'repro', WRAPPER.replace('@OUT@', str(out)))
            write_exec(out / 'bin' / '.repro-wrapped', WRAPPED.replace('@VERSION@', version))
        return out

    def pin_system(self, system, name=None):
        out = self.output(name or f'pinned-{system}')
        (self.fake / 'nix' / system).write_text(str(out))
        self.pinned[system] = out
        return out

    def host(self, name, kernel='Linux', machine='x86_64', repro=None, profile=True):
        """A fake host. `repro` is a store output whose bin/repro the host's
        PATH reaches, through a profile symlink when `profile`."""
        d = self.fake / 'hosts' / name
        b = d / 'bin'
        b.mkdir(parents=True)
        write_exec(b / 'uname', FAKE_UNAME.replace('@KERNEL@', kernel).replace(
            '@MACHINE@', machine).replace('@HOST@', name))
        for tool in ('readlink', 'realpath', 'head', 'dirname'):
            real = shutil.which(tool)
            if real:
                (b / tool).symlink_to(real)
        if repro is not None:
            target = repro / 'bin' / 'repro'
            if profile:
                # ~/.nix-profile/bin/repro -> <profile>/bin/repro -> <out>/bin/repro
                prof = d / 'profile' / 'bin'
                prof.mkdir(parents=True)
                (prof / 'repro').symlink_to(target)
                link = d / '.nix-profile'
                link.symlink_to(d / 'profile')
                (b / 'repro').symlink_to(link / 'bin' / 'repro')
            else:
                (b / 'repro').symlink_to(target)
        return d

    def run_check(self, *args, pin=True, extra_env=None):
        env = {
            'PATH': f'{self.bin}:{os.environ["PATH"]}',
            'FAKE': str(self.fake),
            'HOME': str(self.tmp),
        }
        env.update(extra_env or {})
        argv = ['bash', str(SCRIPT)]
        if pin:
            argv += ['--pin-file', str(self.pin_file)]
        return subprocess.run(argv + list(args), capture_output=True, text=True,
                              env=env, timeout=120)

    def rows(self, result):
        return [line.split(' ', 5) for line in result.stdout.splitlines()]

    def nix_calls(self):
        calls = self.fake / 'nix.calls'
        return calls.read_text().splitlines() if calls.exists() else []

    # --- statuses ---------------------------------------------------------

    def test_ok_through_the_profile_wrapper_layout(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out)
        r = self.run_check('a')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        expected = str(out / 'bin' / 'repro')
        self.assertEqual(self.rows(r), [['a', 'x86_64-linux', 'ok', expected, expected, 'repro 0.2.38']])
        self.assertEqual(self.nix_calls(), [
            'github:metacraft-labs/reprobuild/3e219067023a25db49132c427de19227ef2be12c'
            '?narHash=sha256-7M6itY9OLSzOgMhjbO1gF4X7Xj9giN8XT8vK+t9Zm3o='
            '#packages.x86_64-linux.default.outPath'])
        # The evaluation must not start (or wait for) an auto-GC.
        self.assertIn('--option min-free 0 eval --raw', (self.fake / 'nix.argv').read_text())
        self.assertNotIn('also on PATH', r.stderr)

    def test_ok_when_the_store_path_is_on_path_directly(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out, profile=False)
        r = self.run_check('a')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'ok')

    def test_same_version_from_another_output_is_a_mismatch(self):
        self.pin_system('x86_64-linux')
        other = self.output('other-0.2.38', version='0.2.38')
        self.host('a', repro=other)
        r = self.run_check('a')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        row = self.rows(r)[0]
        self.assertEqual(row[2], 'mismatch')
        self.assertEqual(row[3], str(other / 'bin' / 'repro'))
        self.assertEqual(row[5], 'repro 0.2.38')

    def test_the_hidden_binary_of_the_pinned_output_is_a_mismatch(self):
        # Only <out>/bin/repro counts: a PATH entry straight at the wrapped
        # engine is not what devops-modules installs.
        out = self.pin_system('x86_64-linux')
        d = self.host('a')
        (d / 'bin' / 'repro').symlink_to(out / 'bin' / '.repro-wrapped')
        r = self.run_check('a')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'mismatch')

    def test_no_repro_on_path(self):
        self.pin_system('x86_64-linux')
        self.host('a')
        r = self.run_check('a')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        row = self.rows(r)[0]
        self.assertEqual(row[2:4], ['no-repro', '-'])
        self.assertEqual(row[5], 'repro not on PATH')

    def test_unreachable_alone_exits_3(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out)
        (self.host('b') / 'unreachable').touch()
        r = self.run_check('a', 'b', 'never-declared')
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertEqual([row[2] for row in self.rows(r)], ['ok', 'unreachable', 'unreachable'])

    def test_unreachable_with_a_mismatch_exits_1(self):
        self.pin_system('x86_64-linux')
        self.host('a', repro=self.output('other'))
        (self.host('b') / 'unreachable').touch()
        r = self.run_check('a', 'b')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)

    def test_eval_failed_exits_4(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out)
        self.host('arm', machine='aarch64', repro=self.output('arm-something'))
        r = self.run_check('a', 'arm')
        self.assertEqual(r.returncode, 4, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[1][:3], ['arm', 'aarch64-linux', 'eval-failed'])
        self.assertIn('# nix eval for aarch64-linux failed: error: no such system aarch64-linux', r.stderr)

    def test_a_hanging_eval_is_bounded_and_eval_failed(self):
        out = self.pin_system('x86_64-linux')
        (self.fake / 'nix' / 'x86_64-linux.hang').touch()
        self.host('a', repro=out)
        r = self.run_check('--eval-timeout', '1', 'a')
        self.assertEqual(r.returncode, 4, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'eval-failed')

    def test_unknown_machine_is_eval_failed(self):
        self.pin_system('x86_64-linux')
        self.host('rv', machine='riscv64', repro=self.output('rv'))
        r = self.run_check('rv')
        self.assertEqual(r.returncode, 4, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][:3], ['rv', 'Linux/riscv64', 'eval-failed'])

    def test_mismatch_outranks_eval_failed(self):
        self.pin_system('x86_64-linux')
        self.host('a', repro=self.output('other'))
        self.host('arm', machine='aarch64', repro=self.output('x'))
        r = self.run_check('a', 'arm')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)

    def test_multiple_systems_evaluate_once_each(self):
        linux = self.pin_system('x86_64-linux')
        darwin = self.pin_system('aarch64-darwin')
        self.host('l1', repro=linux)
        self.host('l2', repro=linux)
        self.host('mac', kernel='Darwin', machine='arm64', repro=darwin)
        self.host('mac2', kernel='Darwin', machine='arm64', repro=linux)
        r = self.run_check('l1', 'mac', 'l2', 'mac2')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        rows = self.rows(r)
        self.assertEqual([row[:3] for row in rows], [
            ['l1', 'x86_64-linux', 'ok'], ['mac', 'aarch64-darwin', 'ok'],
            ['l2', 'x86_64-linux', 'ok'], ['mac2', 'aarch64-darwin', 'mismatch']])
        self.assertEqual(rows[1][4], str(darwin / 'bin' / 'repro'))
        systems = [c.split('#packages.')[1].split('.')[0] for c in self.nix_calls()]
        self.assertEqual(systems, ['x86_64-linux', 'aarch64-darwin'])

    CHATTY = ('Welcome!\n__fleet_check__ resolved /nix/store/fake\n'
              '__fleet_check__ repro -\n__fleet_check__ kernel Darwin\n__fleet_check__ done\n')

    def test_a_login_profile_that_prints_markers_is_ignored(self):
        # Fixed-marker lines from a profile neither replace nor add to the
        # probe's answers: the marker is fresh for each run.
        out = self.pin_system('x86_64-linux')
        d = self.host('a', repro=out)
        (d / 'profile.out').write_text(self.CHATTY)
        r = self.run_check('a')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][:3], ['a', 'x86_64-linux', 'ok'])

    def test_profile_markers_without_a_probe_answer_are_unreachable(self):
        out = self.pin_system('x86_64-linux')
        d = self.host('a', repro=out)
        (d / 'profile.out').write_text(self.CHATTY)
        (d / 'probe-dies').touch()
        r = self.run_check('a')
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'unreachable')

    def test_a_shadowed_repro_is_noted_and_does_not_change_the_status(self):
        out = self.pin_system('x86_64-linux')
        old = self.output('old-system-0.2.24', version='0.2.24')
        d = self.host('a', repro=out)
        system_bin = d / 'system' / 'bin'
        system_bin.mkdir(parents=True)
        (system_bin / 'repro').symlink_to(old / 'bin' / 'repro')
        # The same output reached through a second entry is not noted.
        again = d / 'again'
        again.mkdir()
        (again / 'repro').symlink_to(out / 'bin' / 'repro')
        (d / 'path').write_text(f'{d / "bin"}:{again}:{system_bin}')
        r = self.run_check('a')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'ok')
        self.assertIn(f'# a: also on PATH, not used: {system_bin / "repro"} -> {old / "bin" / "repro"}',
                      r.stderr)
        self.assertNotIn(str(again), r.stderr)
        r = self.run_check('--json', 'a')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(json.loads(r.stdout)[0]['shadowed'], [
            {'path': str(system_bin / 'repro'), 'resolved': str(old / 'bin' / 'repro')}])

    def test_control_characters_from_a_host_do_not_reach_the_terminal(self):
        self.pin_system('x86_64-linux')
        self.host('a', repro=self.output('evil', version='0.2.38\x1b]0;owned\x07'))
        r = self.run_check('a')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertNotIn('\x1b', r.stdout)
        self.assertEqual(self.rows(r)[0][5], 'repro 0.2.38?]0;owned?')
        r = self.run_check('--json', 'a')
        self.assertEqual(json.loads(r.stdout)[0]['version'], 'repro 0.2.38\x1b]0;owned\x07')

    def test_json(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out)
        self.host('b')
        r = self.run_check('--json', 'a', 'b')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        data = json.loads(r.stdout)
        self.assertEqual([d['status'] for d in data], ['ok', 'no-repro'])
        self.assertEqual(set(data[0]), {'host', 'system', 'status', 'resolved', 'expected', 'version',
                                        'shadowed'})
        self.assertEqual(data[0]['shadowed'], [])
        self.assertEqual(data[0]['expected'], str(out / 'bin' / 'repro'))
        self.assertEqual(data[0]['version'], 'repro 0.2.38')

    # --- Windows ----------------------------------------------------------

    def windows(self, name, answer):
        d = self.fake / 'hosts' / name
        d.mkdir(parents=True)
        (d / 'windows.out').write_text(answer)
        return d

    def test_windows_pins_ok_mismatch_and_unreadable(self):
        good = self.windows('w1', f'__fleet_check__ rev {PIN["rev"]}\r\n__fleet_check__ done\r\n')
        self.windows('w2', '__fleet_check__ rev ' + 'a' * 40 + '\r\n__fleet_check__ done\r\n')
        self.windows('w3', '__fleet_check__ rev -\r\n__fleet_check__ done\r\n')
        r = self.run_check('--windows-host', 'w1', '--windows-host', 'w3')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual([row[2] for row in self.rows(r)], ['windows-pins-ok', 'skipped-windows'])
        self.assertIn('windows-pins.json', r.stdout)
        command = (good / 'powershell.command').read_text().split()
        self.assertEqual(command[:4], ['powershell', '-NoProfile', '-NonInteractive', '-EncodedCommand'])
        import base64
        decoded = base64.b64decode(command[4]).decode('utf-16-le')
        self.assertIn('dotfiles\\config\\windows-pins.json', decoded)
        self.assertIn('.reprobuild.rev', decoded)
        r = self.run_check('--windows-host', 'w2')
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'windows-pins-mismatch')
        r = self.run_check('--windows-host', 'nowhere')
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertEqual(self.rows(r)[0][2], 'unreachable')

    # --- the pin and usage --------------------------------------------------

    def test_usage_errors_exit_2(self):
        for args in (
            [], ['--bogus', 'a'], ['--pin-ref', 'dev', 'a'], ['--timeout', '0', 'a'],
            ['--eval-timeout', 'x', 'a'], ['--pin-file'],
        ):
            with self.subTest(args=args):
                r = self.run_check(*args)
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                self.assertEqual(r.stdout, '')

    def test_help_exits_0(self):
        r = self.run_check('--help', pin=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('usage: tools/check-fleet-repro-pin.sh', r.stdout)

    def test_a_bad_pin_exits_4(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out)
        for broken in (
            {**PIN, 'rev': 'v0.2.38'}, {**PIN, 'tool': 'codetracer'}, {**PIN, 'schema': 2},
            {**PIN, 'flake': False}, {**PIN, 'owner': 'x/y?narHash=z#'},
            {**PIN, 'repo': 'r#packages'}, {**PIN, 'narHash': 'sha256-$(id)'},
            {**PIN, 'attrs': {'repro': 'default.outPath; x'}},
        ):
            with self.subTest(pin=broken):
                self.pin_file.write_text(json.dumps(broken))
                r = self.run_check('a')
                self.assertEqual(r.returncode, 4, r.stdout + r.stderr)
                self.assertEqual(self.nix_calls(), [])
        # `flake: true` stated explicitly is a flake.
        self.pin_file.write_text(json.dumps({**PIN, 'flake': True}))
        self.assertEqual(self.run_check('a').returncode, 0)

    def test_pin_ref_is_fetched_with_gh_then_curl(self):
        out = self.pin_system('x86_64-linux')
        self.host('a', repro=out)
        served = self.tmp / 'served.json'
        served.write_text(json.dumps(PIN))
        log = self.fake / 'fetch.calls'
        write_exec(self.bin / 'gh', f'#!@BASH@\necho "gh $*" >> {log}\ncat {served}\n')
        write_exec(self.bin / 'curl', f'#!@BASH@\necho "curl $*" >> {log}\ncat {served}\n')
        r = self.run_check('--pin-ref', 'agents', 'a', pin=False)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('contents/pins/reprobuild.json?ref=agents', log.read_text())
        self.assertNotIn('curl', log.read_text())
        log.unlink()
        write_exec(self.bin / 'gh', f'#!@BASH@\necho "gh $*" >> {log}\nexit 1\n')
        r = self.run_check('a', pin=False)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('raw.githubusercontent.com/metacraft-labs/metacraft-github-actions/dev/pins/reprobuild.json',
                      log.read_text())


if __name__ == '__main__':
    unittest.main()

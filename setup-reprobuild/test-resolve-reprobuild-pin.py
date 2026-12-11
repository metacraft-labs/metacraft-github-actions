"""Contract tests for resolve-reprobuild-pin.sh and check-installed-repro.sh.

The real scripts run as subprocesses against real pin files: the committed
pins/reprobuild.json and fixtures written next to a copy of the scripts. The
Windows reader (read-pin.ps1, ConvertFrom-Json) runs whenever `pwsh` is on
PATH, which it is on every GitHub-hosted runner; set REQUIRE_PWSH=1 to make
its absence a failure rather than a skip. Only the `repro` CLI in the
check-installed-repro cases is a stand-in that prints a version line.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
PIN = json.loads((REPO / 'pins' / 'reprobuild.json').read_text())
OTHER = '0123456789abcdef0123456789abcdef01234567'
PWSH = shutil.which('pwsh')
V = PIN['version']
ARCHIVES = {
    f'reprobuild-{V}-linux-x86_64.tar.gz': 'a' * 64,
    f'reprobuild-{V}-windows-x86_64.zip': 'b' * 64,
    f'reprobuild-{V}-darwin-aarch64.tar.gz': 'c' * 64,
}


def words(archives):
    return ' '.join(f'{name}={digest}' for name, digest in archives.items())


def archives_tag(pin):
    return 'v' + pin['version'] if pin['kind'] == 'release' else 'pin-' + pin['rev']


def parse_output(path):
    if not path.exists():
        return {}
    return dict(line.split('=', 1) for line in path.read_text().splitlines())


class ResolvePin(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='resolve-pin-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        # The script reads ../pins/reprobuild.json beside its own directory.
        (self.root / 'setup-reprobuild').mkdir()
        (self.root / 'pins').mkdir()
        for name in ('resolve-reprobuild-pin.sh', 'read-pin.ps1'):
            shutil.copy(HERE / name, self.root / 'setup-reprobuild' / name)
        self.write_pin(PIN)
        self.runs = 0

    def write_pin(self, pin):
        body = pin if isinstance(pin, str) else json.dumps(pin, indent=2)
        (self.root / 'pins' / 'reprobuild.json').write_text(body)

    def resolve(self, windows=False, cwd=None, **env):
        self.runs += 1
        output = self.root / f'output-{self.runs}'
        full = {k: v for k, v in os.environ.items()
                if k not in ('REPRO_VERSION', 'REPRO_BUILD_PIN', 'FROM_SOURCE',
                              'REPRO_PIN_FILE', 'RUNNER_OS', 'GITHUB_OUTPUT')}
        full.update(env, GITHUB_OUTPUT=str(output))
        if windows:
            full['RUNNER_OS'] = 'Windows'
        result = subprocess.run(
            [shutil.which('bash'), str(self.root / 'setup-reprobuild' / 'resolve-reprobuild-pin.sh')],
            env=full, text=True, capture_output=True, timeout=60, cwd=cwd)
        return result, parse_output(output)

    def test_a_relative_pin_file_is_reported_absolute(self):
        # setup-dev-env hands `pin-file` to setup-reprobuild, whose steps run
        # in another working directory.
        self.write_pin({**PIN, 'archives': ARCHIVES})
        for windows in self.readers():
            with self.subTest(windows=windows):
                result, out = self.resolve(windows, cwd=self.root, REPRO_PIN_FILE='pins/reprobuild.json')
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(Path(out['pin-file']).is_absolute(), out['pin-file'])
                self.assertEqual(Path(out['pin-file']).resolve(),
                                 (self.root / 'pins' / 'reprobuild.json').resolve())
                # The leaf, reading that path from elsewhere, finds the same digests.
                result, leaf = self.resolve(windows, REPRO_PIN_FILE=out['pin-file'])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(leaf['pin-archives'], words(ARCHIVES))

    def readers(self):
        yield False
        if PWSH:
            yield True
        elif os.environ.get('REQUIRE_PWSH') == '1':
            self.fail('REQUIRE_PWSH=1 but pwsh is not on PATH')

    def test_the_committed_pin_is_installed_by_default(self):
        for windows in self.readers():
            with self.subTest(windows=windows):
                result, out = self.resolve(windows)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                pin_file = Path(out.pop('pin-file'))
                self.assertTrue(pin_file.is_absolute(), pin_file)
                self.assertEqual(pin_file.resolve(), (self.root / 'pins' / 'reprobuild.json').resolve())
                self.assertEqual(out, {
                    'origin': 'pin', 'pin-commit': PIN['rev'],
                    'pin-version': PIN['version'], 'pin-kind': PIN['kind'],
                    'release-version': '', 'build-ref': PIN['rev'],
                    'from-source': 'true', 'source-requested': 'false',
                    'expected-version': PIN['version'],
                    'expected-commit': PIN['rev'],
                    'pin-archives': words(PIN.get('archives', {})),
                    'pin-archives-tag': archives_tag(PIN)})

    def test_the_pins_reviewed_archives_are_reported_with_their_release(self):
        # `archives` is what setup-reprobuild installs prebuilt archives
        # against. They are assets of this repository's prerelease
        # `pin-<rev>` for a commit pin and of `v<version>` for a release pin;
        # an override names another release, so the tag stays the pin's and
        # install-release.sh applies none of them to it.
        layouts = {
            'indented': lambda pin: json.dumps(pin, indent=2),
            'compact': lambda pin: json.dumps(pin, separators=(',', ':')),
            'archives first': lambda pin: json.dumps(
                {'archives': pin['archives'], **{k: v for k, v in pin.items() if k != 'archives'}},
                indent=4),
        }
        for kind in (PIN['kind'], 'release'):
            pin = {**PIN, 'kind': kind, 'archives': ARCHIVES}
            for layout, render in layouts.items():
                self.write_pin(render(pin))
                for windows in self.readers():
                    with self.subTest(kind=kind, layout=layout, windows=windows):
                        result, out = self.resolve(windows)
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertEqual(out['pin-archives'], words(ARCHIVES))
                        self.assertEqual(out['pin-archives-tag'], archives_tag(pin))
                        result, out = self.resolve(windows, REPRO_VERSION='v0.2.31')
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertEqual(out['release-version'], 'v0.2.31')
                        self.assertEqual(out['pin-archives-tag'], archives_tag(pin))

    def test_malformed_archives_fail_with_no_selection(self):
        good = f'reprobuild-{V}-linux-x86_64.tar.gz'
        bad = [
            ([good], 'archives'),
            ('a' * 64, 'archives'),
            ({good: 1}, 'archives'),
            ({good: {'sha256': 'a' * 64}}, 'archives'),
            ({good: 'A' * 64}, 'SHA-256'),
            ({good: 'a' * 63}, 'SHA-256'),
            ({good: 'a' * 64 + '\n'}, 'archives'),
            ({'reprobuild-0.0.1-linux-x86_64.tar.gz': 'a' * 64}, 'not of the pinned version'),
            ({f'reprobuild-{V}-windows-x86_64.tar.gz': 'a' * 64}, 'extension'),
            ({f'reprobuild-{V}-linux-x86_64.zip': 'a' * 64}, 'extension'),
            ({f'repro-{V}-linux-x86_64.tar.gz': 'a' * 64}, 'reprobuild-<version>'),
            ({f'../reprobuild-{V}-linux-x86_64.tar.gz': 'a' * 64}, 'reprobuild-<version>'),
            ({f'reprobuild-{V}-linux-x86_64.tar.gz.sig': 'a' * 64}, 'reprobuild-<version>'),
            ({f'reprobuild-{V}-linux-x86_64.tar.gz=x': 'a' * 64}, 'archives'),
        ]
        for archives, message in bad:
            for windows in self.readers():
                with self.subTest(archives=archives, windows=windows):
                    self.write_pin({**PIN, 'archives': archives})
                    result, out = self.resolve(windows)
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn('::error::', result.stdout)
                    self.assertIn(message, result.stdout + result.stderr)
                    self.assertEqual(out, {})

    def test_an_archive_named_twice_fails(self):
        # JSON keeps the last of a repeated key (ConvertFrom-Json does too);
        # the Bash reader sees both and refuses. tools/check-pins.py refuses
        # such a pin for every reader.
        good = f'reprobuild-{V}-linux-x86_64.tar.gz'
        text = json.dumps({**PIN, 'archives': {good: 'a' * 64}}, indent=2)
        text = text.replace(f'"{good}"', f'"{good}": "{"b" * 64}",\n    "{good}"', 1)
        self.write_pin(text)
        result, out = self.resolve()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(f"archives names '{good}' twice", result.stdout)
        self.assertEqual(out, {})

    def test_a_release_pin_installs_its_release_and_falls_back_to_its_commit(self):
        self.write_pin({**PIN, 'kind': 'release'})
        for windows in self.readers():
            with self.subTest(windows=windows):
                result, out = self.resolve(windows)
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertEqual(out['release-version'], 'v' + PIN['version'])
                self.assertEqual(out['build-ref'], PIN['rev'])
                self.assertEqual(out['from-source'], 'false')
                result, out = self.resolve(windows, FROM_SOURCE='true')
                self.assertEqual((out['release-version'], out['from-source']), ('', 'true'))

    def test_overrides_replace_the_pin(self):
        cases = [
            (dict(REPRO_BUILD_PIN=OTHER), '', OTHER, 'true', OTHER),
            (dict(REPRO_VERSION='v0.2.31'), 'v0.2.31', '', 'false', ''),
            (dict(REPRO_VERSION='0.2.31', REPRO_BUILD_PIN=OTHER), '0.2.31', OTHER, 'false', OTHER),
            (dict(REPRO_VERSION='0.2.31', FROM_SOURCE='true'), '', 'v0.2.31', 'true', ''),
        ]
        for env, release, ref, source, commit in cases:
            with self.subTest(env=env):
                result, out = self.resolve(**env)
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertEqual(out['origin'], 'override')
                self.assertEqual(out['release-version'], release)
                self.assertEqual(out['build-ref'], ref)
                self.assertEqual(out['from-source'], source)
                self.assertEqual(out['expected-commit'], commit)
                self.assertEqual(out['expected-version'], '')

    def test_source_requested_reports_the_callers_request_not_the_route(self):
        # `from-source` says the selection is a source build, which every
        # commit selection is. `source-requested` says the caller asked for
        # one, which is what keeps a prebuilt of that commit (Windows'
        # pin prerelease) out. Only the literal `true` asks, as for the
        # selection itself.
        self.write_pin({**PIN, 'kind': 'release'})
        cases = [
            ({}, 'false', 'false'),
            (dict(FROM_SOURCE='true'), 'true', 'true'),
            (dict(FROM_SOURCE='false'), 'false', 'false'),
            (dict(FROM_SOURCE='True'), 'false', 'false'),
            (dict(REPRO_BUILD_PIN=OTHER), 'true', 'false'),
            (dict(REPRO_BUILD_PIN=OTHER, FROM_SOURCE='true'), 'true', 'true'),
            (dict(REPRO_VERSION='0.2.31', FROM_SOURCE='true'), 'true', 'true'),
        ]
        for env, source, requested in cases:
            with self.subTest(env=env):
                result, out = self.resolve(**env)
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertEqual(out['from-source'], source)
                self.assertEqual(out['source-requested'], requested)

    def test_forwarding_source_requested_selects_what_the_parent_selected(self):
        # setup-dev-env resolves once and hands the leaf release-version,
        # build-ref and source-requested as its repro-version,
        # repro-build-pin and from-source; the leaf resolves again from
        # those. Both resolutions must agree for every caller request.
        for kind in ('dev-commit', 'release'):
            self.write_pin({**PIN, 'kind': kind})
            for env in ({}, dict(FROM_SOURCE='true'), dict(REPRO_BUILD_PIN=OTHER),
                        dict(REPRO_BUILD_PIN=OTHER, FROM_SOURCE='true'),
                        dict(REPRO_VERSION='0.2.31'),
                        dict(REPRO_VERSION='0.2.31', FROM_SOURCE='true'),
                        dict(REPRO_VERSION='0.2.31', REPRO_BUILD_PIN=OTHER)):
                with self.subTest(kind=kind, env=env):
                    result, parent = self.resolve(**env)
                    self.assertEqual(result.returncode, 0, result.stdout)
                    result, leaf = self.resolve(
                        REPRO_VERSION=parent['release-version'],
                        REPRO_BUILD_PIN=parent['build-ref'],
                        FROM_SOURCE=parent['source-requested'])
                    self.assertEqual(result.returncode, 0, result.stdout)
                    for key in ('release-version', 'build-ref', 'from-source',
                                'source-requested', 'expected-commit'):
                        self.assertEqual(leaf[key], parent[key], key)

    def test_a_source_build_of_latest_names_no_revision(self):
        result, out = self.resolve(REPRO_VERSION='latest', FROM_SOURCE='true')
        self.assertEqual(result.returncode, 1)
        self.assertIn('names no revision', result.stdout)
        self.assertEqual(out, {})

    def test_no_selection_is_a_branch(self):
        for env in ({}, dict(FROM_SOURCE='true')):
            result, out = self.resolve(**env)
            self.assertNotIn(out['build-ref'], ('dev', 'agents', 'main', 'latest'))

    def test_an_invalid_pin_fails_with_no_selection(self):
        bad = [
            ({**PIN, 'rev': PIN['rev'][:39]}, 'rev'),
            ({**PIN, 'rev': 'agents'}, 'rev'),
            # A fixed SHA with letters: the pin's own rev may have none.
            ({**PIN, 'rev': OTHER.upper()}, 'rev'),
            ({**PIN, 'repo': 'other'}, 'not metacraft-labs/reprobuild'),
            ({**PIN, 'schema': 2}, 'schema'),
            ({**PIN, 'kind': 'branch'}, 'kind'),
            ({k: v for k, v in PIN.items() if k != 'kind'}, 'kind'),
            ({k: v for k, v in PIN.items() if k != 'version'}, 'version'),
            ({**PIN, 'version': 'dev'}, 'version'),
        ]
        for pin, message in bad:
            for windows in self.readers():
                with self.subTest(pin=pin, windows=windows):
                    self.write_pin(pin)
                    result, out = self.resolve(windows)
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn('::error::', result.stdout)
                    self.assertIn(message, result.stdout)
                    self.assertEqual(out, {})

    def test_a_missing_pin_fails(self):
        (self.root / 'pins' / 'reprobuild.json').unlink()
        result, out = self.resolve()
        self.assertEqual(result.returncode, 1)
        self.assertIn('does not exist', result.stdout)
        self.assertEqual(out, {})

    def test_the_windows_reader_refuses_what_is_not_json(self):
        if not PWSH:
            if os.environ.get('REQUIRE_PWSH') == '1':
                self.fail('REQUIRE_PWSH=1 but pwsh is not on PATH')
            self.skipTest('pwsh is not on PATH')
        self.write_pin('{"rev": ')
        result, out = self.resolve(windows=True)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('could not read the Reprobuild pin', result.stdout)
        self.assertEqual(out, {})


class CheckInstalled(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='check-repro-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.runs = 0

    def cli(self, line):
        cli = self.bin / 'repro'
        cli.write_text(f'#!/bin/sh\nprintf "%s\\n" "{line}"\n')
        cli.chmod(0o755)

    def check(self, **env):
        self.runs += 1
        output = self.root / f'output-{self.runs}'
        full = dict(os.environ, GITHUB_OUTPUT=str(output), REPRO_BIN_DIR=str(self.bin))
        full.pop('RUNNER_OS', None)
        full.update(env)
        result = subprocess.run([shutil.which('bash'), str(HERE / 'check-installed-repro.sh')],
                                env=full, text=True, capture_output=True, timeout=30)
        return result, parse_output(output)

    def source_checkout(self):
        source = self.root / 'source'
        quiet = dict(capture_output=True, text=True, check=True)
        subprocess.run(['git', 'init', '-q', str(source)], **quiet)
        subprocess.run(['git', '-C', str(source), '-c', 'user.name=t', '-c', 'user.email=t@t',
                        'commit', '-q', '--allow-empty', '-m', 'pin'], **quiet)
        head = subprocess.run(['git', '-C', str(source), 'rev-parse', 'HEAD'], **quiet).stdout.strip()
        return source, head

    def test_the_pinned_version_passes_and_is_reported(self):
        self.cli('repro 0.2.34')
        result, out = self.check(EXPECTED_VERSION='0.2.34')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(out, {'version': '0.2.34', 'commit': ''})

    def test_a_crlf_version_line_matches(self):
        self.cli('repro 0.2.34\r')
        result, out = self.check(EXPECTED_VERSION='0.2.34')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(out['version'], '0.2.34')

    def test_another_version_fails(self):
        self.cli('repro 0.2.31')
        result, out = self.check(EXPECTED_VERSION='0.2.34')
        self.assertEqual(result.returncode, 1)
        self.assertIn("reports 'repro 0.2.31'", result.stdout)
        self.assertEqual(out, {})

    def test_an_override_reports_without_comparing(self):
        self.cli('repro 0.2.31')
        result, out = self.check(EXPECTED_VERSION='')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(out['version'], '0.2.31')

    def test_a_source_build_reports_and_checks_its_commit(self):
        self.cli('repro 0.2.34')
        source, head = self.source_checkout()
        result, out = self.check(EXPECTED_VERSION='0.2.34', EXPECTED_COMMIT=head,
                                  SOURCE_DIR=str(source))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(out, {'version': '0.2.34', 'commit': head})
        result, out = self.check(EXPECTED_VERSION='0.2.34', EXPECTED_COMMIT=OTHER,
                                  SOURCE_DIR=str(source))
        self.assertEqual(result.returncode, 1)
        self.assertIn('not the selected ' + OTHER, result.stdout)
        self.assertEqual(out, {})

    def test_output_that_is_not_a_version_fails(self):
        self.cli('usage: repro <command>')
        result, out = self.check(EXPECTED_VERSION='')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(out, {})


if __name__ == '__main__':
    unittest.main()

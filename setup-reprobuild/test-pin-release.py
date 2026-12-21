"""Install the selected commit's Windows bundle from its pin prerelease.

The `pins` workflow publishes the pinned Reprobuild commit's release-style
bundle as the prerelease `pin-<commit>` of this repository, and
setup-reprobuild installs it on Windows instead of compiling the commit
(install-pin-release.sh, through install-release.sh). A hit must install and
be verified; a miss (no prerelease, no archive for the platform) must take the
source route quietly; a prerelease that fails verification must fail the step
and never fall back. On Linux a hit also exports the bundle's Nix evaluation
helper as REPROBUILD_NIX_DAEMON_BIN, as the package, cache and source routes do.

Mocks, and why. The release origin is a local HTTP server serving what
github.com's release download URLs serve (200 with the asset, 404 for a
missing release or asset), because the installer's routing is decided by
those statuses and a real prerelease cannot be created and destroyed per test.
The archive is real (tar.gz, real SHA-256, real unpacking and containment);
only the `repro` inside it is a two-line script, because qualifying the SDK
itself belongs to reprobuild's release checks, which the producing job runs.
The archive is the host platform's (tar.gz on Linux and macOS): the same
install-release.sh code selects the Windows zip by `uname`, which a Linux test
host cannot impersonate. Everything else is the real script, run by Bash.

The archive's SHA-256 is recorded in a pin file (REPRO_PIN_FILE, the shape of
pins/reprobuild.json's `pinRelease`), which is the trust root; the release's
SHA256SUMS is only a cross-check. `publish()` records the real hash unless a
case says otherwise.
"""
import json
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tarfile
import tempfile
import threading
import unittest

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
ACTION = HERE / 'action.yml'
SHA = '0123456789abcdef0123456789abcdef01234567'
PIN_REPO = 'metacraft-labs/metacraft-github-actions'
STEP = "Install the selected commit's pin prerelease (Windows)"


def step_lines(name, action=ACTION):
    lines = action.read_text().splitlines()
    start = lines.index('    - name: ' + name)
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].startswith('    - name: ')), len(lines))
    return lines[start:end]


def step_body(name, action=ACTION):
    lines = step_lines(name, action)
    run = lines.index('      run: |')
    return '\n'.join(line[8:] if line.startswith('        ') else ''
                      for line in lines[run + 1:]) + '\n'


def condition(name, action=ACTION):
    return next(line for line in step_lines(name, action) if line.startswith('      if: '))


def evaluate(test, context):
    """Evaluate a step's `if:` against `context`, a map from expression
    references (`runner.os`, `inputs.from-source`, ...) to their values.

    Only the shape these conditions use is accepted: `${{ a && b && ... }}`
    of `<reference> == '<literal>'` or `!=` clauses. Anything else is a
    failure, not a guess, so a condition rewritten into another shape makes
    the caller's assertion fail instead of passing vacuously. GitHub compares
    strings case-insensitively
    (https://docs.github.com/en/actions/reference/workflows-and-actions/expressions#operators),
    and so does this. A reference missing from `context` is a KeyError."""
    match = re.fullmatch(r'      if: \$\{\{ (.*) \}\}', test)
    if match is None:
        raise ValueError(f'not a plain expression condition: {test!r}')
    result = True
    for clause in match.group(1).split(' && '):
        parsed = re.fullmatch(r"([a-z][a-z0-9_.-]*) (==|!=) '([^']*)'", clause.strip())
        if parsed is None:
            raise ValueError(f'unsupported clause: {clause!r}')
        reference, operator, literal = parsed.groups()
        equal = context[reference].lower() == literal.lower()
        result = result and (equal if operator == '==' else not equal)
    return result


def env_binding(name, key, context, action=ACTION):
    """The value a step's `env:` binding `key` takes, for `${{ a || b ... }}`
    of plain references: the first non-empty one, as GitHub's `||` yields
    for strings. Any other shape is a failure, not a guess."""
    prefix = f'        {key}: '
    line = next(line for line in step_lines(name, action) if line.startswith(prefix))
    match = re.fullmatch(r'\$\{\{ (.*) \}\}', line[len(prefix):])
    if match is None:
        raise ValueError(f'not a plain expression binding: {line!r}')
    for reference in match.group(1).split(' || '):
        if re.fullmatch(r'[a-z][a-z0-9_.-]*', reference) is None:
            raise ValueError(f'unsupported operand: {reference!r}')
        if context[reference]:
            return context[reference]
    return ''


class PinPrerelease(unittest.TestCase):
    """The real install-pin-release.sh against a local release origin."""

    scripts = HERE

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='repro-pin-release-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        machine = platform.machine().lower()
        self.arch = {'x86_64': 'x86_64', 'amd64': 'x86_64',
                      'arm64': 'aarch64', 'aarch64': 'aarch64'}[machine]
        self.os_name = {'Linux': 'linux', 'Darwin': 'darwin'}[platform.system()]
        self.routes = {}
        self.requests = []
        routes, requests = self.routes, self.requests

        class Handler(BaseHTTPRequestHandler):
            def do_GET(handler):
                requests.append(handler.path)
                status, body = routes.get(handler.path, (404, b'Not Found'))
                handler.send_response(status)
                handler.send_header('Content-Length', str(len(body)))
                handler.end_headers()
                handler.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(('REPRO_', 'GITHUB_', 'GH_TOKEN', 'EXPECTED_'))}
        origin = f'http://127.0.0.1:{server.server_port}'
        self.env.update(REPRO_RELEASE_DOWNLOAD_ORIGIN=origin,
                        REPRO_RELEASE_API_ORIGIN=origin,
                        REPRO_BUILD_PIN=SHA, EXPECTED_VERSION='1.2.3',
                        RUNNER_OS='Linux', RUNNER_TEMP=str(self.root),
                        GITHUB_OUTPUT=str(self.root / 'output'),
                        GITHUB_PATH=str(self.root / 'path'),
                        GITHUB_ENV=str(self.root / 'env'))
        self.prefix = f'/{PIN_REPO}/releases/download/pin-{SHA}/'
        # A record for this platform until a case publishes (and records the
        # real hash) or replaces it: the route then asks the release.
        self.pin_file = self.root / 'reprobuild.json'
        self.env['REPRO_PIN_FILE'] = str(self.pin_file)
        self.record({self.platform: '1' * 64})

    @property
    def platform(self):
        return f'{self.os_name}-{self.arch}'

    def record(self, hashes, commit=SHA):
        """Write the pin file with `pinRelease` for `commit`; None, none."""
        pin = {'schema': 1, 'tool': 'reprobuild', 'owner': 'metacraft-labs',
                'repo': 'reprobuild', 'rev': SHA, 'version': '1.2.3',
                'kind': 'agents-commit'}
        if hashes is not None:
            pin['pinRelease'] = {'commit': commit, **hashes}
        pin['derived'] = {'runquota-src': 'github:metacraft-labs/runquota/' + 'f' * 40
                          + '?narHash=sha256-' + 'A' * 43 + '='}
        self.pin_file.write_text(json.dumps(pin, indent=2) + '\n')

    def asset(self, version='1.2.3'):
        return f'reprobuild-{version}-{self.os_name}-{self.arch}.tar.gz'

    def publish(self, version='1.2.3', reported=None, digest=None, sums=True,
                archive=True, extra_sums='', helper=0o755, recorded=True,
                swapped=False):
        """Serve the prerelease: an archive whose CLI reports `reported`, and
        a SHA256SUMS line for it with `digest` (default: the real one). The
        archive carries bin/reprobuild-nix-daemon with mode `helper`, as the
        real bundles do; None leaves it out, 'dir' makes it a directory.
        `recorded` records the archive's real hash in the pin file (False
        leaves the record as it is). `swapped` serves another archive in its
        place after the record was taken, with a SHA256SUMS line that agrees
        with the swapped one: what an attacker who can replace release assets
        serves."""
        payload = self.archive(version, reported, helper)
        if recorded:
            self.record({self.platform: hashlib.sha256(payload).hexdigest()})
        if swapped:
            payload = self.archive(version, reported, helper, extra=b'swapped')
        name = f'reprobuild-{version}-{self.os_name}-{self.arch}'
        if sums:
            line = f'{digest or hashlib.sha256(payload).hexdigest()}  {name}.tar.gz\n'
            self.routes[self.prefix + 'SHA256SUMS'] = (200, (line + extra_sums).encode())
        if archive:
            self.routes[self.prefix + name + '.tar.gz'] = (200, payload)

    def archive(self, version, reported, helper, extra=None):
        name = f'reprobuild-{version}-{self.os_name}-{self.arch}'
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as tar:
            if extra is not None:
                entry = tarfile.TarInfo(name + '/bin/extra')
                entry.size, entry.mode = len(extra), 0o755
                tar.addfile(entry, io.BytesIO(extra))
            body = f'#!/bin/sh\nprintf "%s\\n" "repro {reported or version}"\n'.encode()
            entry = tarfile.TarInfo(name + '/bin/repro')
            entry.size, entry.mode = len(body), 0o755
            tar.addfile(entry, io.BytesIO(body))
            if helper == 'dir':
                entry = tarfile.TarInfo(name + '/bin/reprobuild-nix-daemon')
                entry.type, entry.mode = tarfile.DIRTYPE, 0o755
                tar.addfile(entry)
            elif helper is not None:
                body = b'#!/bin/sh\nexit 0\n'
                entry = tarfile.TarInfo(name + '/bin/reprobuild-nix-daemon')
                entry.size, entry.mode = len(body), helper
                tar.addfile(entry, io.BytesIO(body))
        return data.getvalue()

    def run_script(self, **overrides):
        self.env.update(overrides)
        return subprocess.run(['bash', str(self.scripts / 'install-pin-release.sh')],
                              env=self.env, text=True, capture_output=True, timeout=30)

    def written(self, name):
        path = self.root / name
        return path.read_text().splitlines() if path.exists() else []

    def assert_installed(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        bin_dir = str(self.root / 'reprobuild-pin-release' / 'bin')
        self.assertEqual(self.written('output'), [f'bin-dir={bin_dir}'])
        self.assertEqual(self.written('path'), [bin_dir])
        self.assertTrue((Path(bin_dir) / 'repro').is_file())
        if self.env['RUNNER_OS'] == 'Linux':
            helper = f'REPROBUILD_NIX_DAEMON_BIN={bin_dir}/reprobuild-nix-daemon'
            self.assertEqual(self.written('env'), [helper])
        else:
            self.assertEqual(self.written('env'), [])

    def assert_source_route(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.written('output'), [])
        self.assertEqual(self.written('path'), [])
        self.assertEqual(self.written('env'), [])
        self.assertIn('::notice::', result.stdout)

    def assert_hard_failure(self, result):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('::error::', result.stdout)
        self.assertIn('Not falling back', result.stdout)
        self.assertEqual(self.written('output'), [])
        self.assertEqual(self.written('path'), [])
        self.assertEqual(self.written('env'), [])

    # ── hits ────────────────────────────────────────────────────────────────

    def test_a_published_prerelease_is_installed_from_this_repository(self):
        self.publish()
        result = self.run_script()
        self.assert_installed(result)
        self.assertEqual(self.requests, [self.prefix + 'SHA256SUMS', self.prefix + self.asset()])
        self.assertIn('sha256 verified', result.stderr)

    def test_without_a_known_version_the_manifest_names_it(self):
        # setup-dev-env forwards the pin as repro-build-pin, so the action has
        # no expected-version; the prerelease's SHA256SUMS supplies it.
        self.publish(version='0.2.34', extra_sums=f'{"a" * 64}  reprobuild-0.2.34-windows-zz.zip\n')
        result = self.run_script(EXPECTED_VERSION='')
        self.assert_installed(result)
        self.assertIn(self.prefix + self.asset('0.2.34'), self.requests)

    # ── the Nix evaluation helper ───────────────────────────────────────────

    def test_on_linux_the_bundles_nix_daemon_helper_is_exported(self):
        # The package and cache routes export `<package>/libexec/...` and the
        # source route `build/bin/...`; the bundle keeps it in bin/. A consumer
        # failed on `REPROBUILD_NIX_DAEMON_BIN: unbound variable` after this
        # route (codetracer-ton-recorder PR #21, job 145499290176).
        self.publish()
        result = self.run_script()
        self.assert_installed(result)
        helper = self.root / 'reprobuild-pin-release' / 'bin' / 'reprobuild-nix-daemon'
        self.assertEqual(self.written('env'), [f'REPROBUILD_NIX_DAEMON_BIN={helper}'])
        self.assertTrue(os.access(helper, os.X_OK))

    def assert_helper_refused(self, helper):
        for name in ['output', 'path', 'env']:
            (self.root / name).unlink(missing_ok=True)
        self.publish(helper=helper)
        result = self.run_script()
        self.assert_hard_failure(result)
        self.assertIn('no executable bin/reprobuild-nix-daemon', result.stdout)

    def test_on_linux_a_bundle_without_an_executable_helper_fails(self):
        # Missing, or a directory in its place: a wrong bundle, and nothing
        # may be written (no PATH entry, no output, no variable).
        for helper in [None, 'dir']:
            with self.subTest(helper=helper):
                self.assert_helper_refused(helper)

    def a_non_executable_helper_fails(self):
        # Not collected: install-release.sh runs `chmod +x bin/*`, so a
        # helper archived without its execute bit arrives executable. The
        # mutation controls run this against an installer without the chmod,
        # which is the only way to reach the script's -x test.
        self.assert_helper_refused(0o644)

    def test_outside_linux_no_helper_is_exported_or_required(self):
        # Windows routes export none (bind-repro-package.sh refuses Windows,
        # the Windows source build exports none). macOS never runs this
        # script; if it did, it would not be held to the Linux bundle's layout.
        for runner_os in ['Windows', 'macOS']:
            with self.subTest(runner_os=runner_os):
                for name in ['output', 'path', 'env']:
                    (self.root / name).unlink(missing_ok=True)
                self.publish(helper=None)
                self.assert_installed(self.run_script(RUNNER_OS=runner_os, GITHUB_ENV=''))

    # ── misses: the source route ────────────────────────────────────────────

    def test_no_prerelease_takes_the_source_route(self):
        for version in ['1.2.3', '']:
            with self.subTest(expected_version=version):
                self.requests.clear()
                result = self.run_script(EXPECTED_VERSION=version)
                self.assert_source_route(result)
                self.assertEqual(self.requests, [self.prefix + 'SHA256SUMS'])

    def test_a_prerelease_without_this_platforms_archive_takes_the_source_route(self):
        # Only another platform's archive is listed and served.
        other = f'reprobuild-1.2.3-windows-x86_64.zip'
        self.routes[self.prefix + 'SHA256SUMS'] = (200, f'{"b" * 64}  {other}\n'.encode())
        self.routes[self.prefix + other] = (200, b'zip')
        for version in ['1.2.3', '']:
            with self.subTest(expected_version=version):
                result = self.run_script(EXPECTED_VERSION=version)
                self.assert_source_route(result)
                self.assertNotIn(self.prefix + other, self.requests)

    def test_require_checksum_false_does_not_reach_this_route(self):
        # The archive is there but no SHA256SUMS: a release would install it
        # unverified under require-checksum: false; a pin prerelease never does.
        self.publish(sums=False)
        result = self.run_script(REPRO_REQUIRE_CHECKSUM='false')
        self.assert_source_route(result)
        self.assertNotIn(self.prefix + self.asset(), self.requests)

    def test_a_movable_or_abbreviated_selection_asks_for_nothing(self):
        for pin in ['dev', 'v0.2.34', SHA[:12], SHA.upper(), '']:
            with self.subTest(pin=pin):
                result = self.run_script(REPRO_BUILD_PIN=pin)
                self.assert_source_route(result)
        self.assertEqual(self.requests, [])

    # ── wrong prereleases: hard errors ──────────────────────────────────────

    def test_a_checksum_mismatch_fails_and_does_not_fall_back(self):
        for version in ['1.2.3', '']:
            with self.subTest(expected_version=version):
                self.publish(digest='0' * 64)
                result = self.run_script(EXPECTED_VERSION=version)
                self.assert_hard_failure(result)
                self.assertIn('checksum MISMATCH', result.stderr)
                self.assertFalse((self.root / 'reprobuild-pin-release').exists())

    # ── the recorded hash is the trust root ─────────────────────────────────

    def test_a_swapped_archive_is_refused_although_its_manifest_agrees(self):
        # Both assets replaced in the release: SHA256SUMS lists the swapped
        # archive's real hash, so only the record in the pin can refuse it.
        for version in ['1.2.3', '']:
            with self.subTest(expected_version=version):
                self.publish(swapped=True)
                result = self.run_script(EXPECTED_VERSION=version)
                self.assert_hard_failure(result)
                self.assertIn('recorded for ' + self.platform, result.stderr)
                self.assertFalse((self.root / 'reprobuild-pin-release').exists())

    def test_a_swapped_archive_with_the_original_manifest_is_refused(self):
        # Only the archive replaced: the record and SHA256SUMS both disagree.
        self.publish(swapped=True, digest=None)
        sums = self.routes[self.prefix + 'SHA256SUMS'][1].decode()
        original = json.loads(self.pin_file.read_text())['pinRelease'][self.platform]
        self.routes[self.prefix + 'SHA256SUMS'] = (200, re.sub('^[0-9a-f]{64}', original, sums).encode())
        result = self.run_script()
        self.assert_hard_failure(result)
        self.assertIn('checksum MISMATCH', result.stderr)

    def test_a_manifest_that_disagrees_with_the_record_is_refused(self):
        # The archive is the recorded one, SHA256SUMS lists another hash: the
        # cross-check still refuses, though the record alone would accept.
        self.publish(digest='0' * 64)
        result = self.run_script()
        self.assert_hard_failure(result)
        self.assertIn(f'sha256 verified against the recorded value', result.stderr)
        self.assertIn('checksum MISMATCH', result.stderr)

    def test_without_a_recorded_hash_the_release_is_not_asked(self):
        # Nothing recorded, a record of another commit, a record of only
        # another platform, a record with no commit: the route is closed and
        # the prerelease is never asked, even though it is published and
        # self-consistent.
        other = 'windows-x86_64' if self.platform != 'windows-x86_64' else 'linux-x86_64'
        for record in [None, ('stale', {self.platform: '2' * 64}), ('other', {other: '2' * 64})]:
            with self.subTest(record=record):
                self.requests.clear()
                for name in ['output', 'path', 'env']:
                    (self.root / name).unlink(missing_ok=True)
                self.publish(recorded=False)
                if record is None:
                    self.record(None)
                elif record[0] == 'stale':
                    self.record(record[1], commit='f' * 40)
                else:
                    self.record(record[1])
                result = self.run_script()
                self.assert_source_route(result)
                self.assertEqual(self.requests, [])
        self.pin_file.write_text(self.pin_file.read_text().replace('"commit"', '"comit"'))
        self.assert_source_route(self.run_script())
        self.assertEqual(self.requests, [])

    def test_the_recorded_hash_installs_the_recorded_archive(self):
        # Positive control for the cases above: same release, record taken.
        self.publish()
        result = self.run_script()
        self.assert_installed(result)
        self.assertIn('sha256 verified against the recorded value', result.stderr)

    def test_a_cli_reporting_another_version_fails(self):
        self.publish(reported='9.9.9')
        self.assert_hard_failure(self.run_script())
        # The manifest's own version is held to the CLI too.
        self.assert_hard_failure(self.run_script(EXPECTED_VERSION=''))

    def test_a_listed_archive_that_is_not_served_is_not_a_hard_failure(self):
        # Half-uploaded prerelease: SHA256SUMS present, the archive 404. The
        # publish job completes it; until then jobs build from source.
        self.publish(archive=False)
        self.assert_source_route(self.run_script())

    def test_an_ambiguous_manifest_fails(self):
        self.publish(extra_sums=f'{"c" * 64}  {self.asset("1.2.4")}\n')
        result = self.run_script(EXPECTED_VERSION='')
        self.assert_hard_failure(result)
        self.assertIn('more than one', result.stderr)

    def test_an_implausible_version_in_the_manifest_fails(self):
        bad = f'reprobuild-1.2.3;x-{self.os_name}-{self.arch}.tar.gz'
        self.routes[self.prefix + 'SHA256SUMS'] = (200, f'{"d" * 64}  {bad}\n'.encode())
        result = self.run_script(EXPECTED_VERSION='')
        self.assert_hard_failure(result)
        self.assertIn('implausible version', result.stderr)
        self.assertEqual(self.requests, [self.prefix + 'SHA256SUMS'])

    def test_a_server_error_is_not_a_miss(self):
        self.routes[self.prefix + 'SHA256SUMS'] = (500, b'oops')
        self.assert_hard_failure(self.run_script())

    # ── the trust root is the action's own ──────────────────────────────────
    #
    # The recorded hash and the release come from this action, whatever the
    # job's environment says: a caller's `env:` or an earlier step's
    # GITHUB_ENV write is in the step's environment unless the step sets the
    # name itself. The case: the job points REPRO_PIN_FILE at a record of an
    # archive it serves from its own release, and REPRO_PIN_RELEASE_REPO at
    # that release.

    FORK = 'someone/else'

    def redirected_job(self):
        self.prefix = f'/{self.FORK}/releases/download/pin-{SHA}/'
        self.publish()  # records the served archive in self.pin_file
        self.env['REPRO_PIN_RELEASE_REPO'] = self.FORK

    def test_the_steps_set_both_names_themselves(self):
        for name in (STEP, LINUX_STEP):
            with self.subTest(name):
                self.assertEqual(trust_root_bindings(name), {
                    'REPRO_PIN_FILE': str(HERE) + '/../pins/reprobuild.json',
                    'REPRO_PIN_RELEASE_REPO': PIN_REPO,
                })

    def test_a_redirected_job_environment_does_not_reach_the_step(self):
        for name in (STEP, LINUX_STEP):
            with self.subTest(name):
                self.redirected_job()
                self.requests.clear()
                result = self.run_script(**trust_root_bindings(name))
                # This repository's pin file records no hash for the test
                # commit, so the step takes the source route and asks nothing.
                self.assert_source_route(result)
                self.assertIn('reprobuild.json records no archive SHA-256', result.stdout)
                self.assertEqual(self.requests, [])

    def test_negative_control_without_the_bindings_the_job_environment_redirects_it(self):
        self.redirected_job()
        result = self.run_script()
        self.assert_installed(result)
        self.assertEqual(self.requests, [self.prefix + 'SHA256SUMS', self.prefix + self.asset()])

    def test_mutant_a_step_without_the_bindings_is_caught(self):
        lines = ACTION.read_text().splitlines(keepends=True)
        mutated = ''.join(l for l in lines if not l.startswith(('        REPRO_PIN_FILE: ',
                                                                '        REPRO_PIN_RELEASE_REPO: ')))
        with tempfile.TemporaryDirectory(prefix='repro-pin-mutant-') as scratch:
            action = Path(scratch) / 'action.yml'
            action.write_text(mutated)
            self.assertEqual(trust_root_bindings(STEP, action), {})
            self.redirected_job()
            result = self.run_script(**trust_root_bindings(STEP, action))
            self.assert_installed(result)


class ReleaseTagInput(unittest.TestCase):
    """REPRO_RELEASE_TAG reaches a URL and a file name like a version does."""

    def test_a_tag_that_is_a_path_is_refused_before_any_request(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith(('REPRO_', 'GITHUB_'))}
        with tempfile.TemporaryDirectory() as scratch:
            for tag in ['pin-x/../../evil', '../x', 'a b', '-x', '.x', 'pin..x']:
                with self.subTest(tag=tag):
                    env.update(REPRO_RELEASE_TAG=tag, REPRO_VERSION='',
                                REPRO_INSTALL_DIR=str(Path(scratch) / 'i'),
                                REPRO_RELEASE_DOWNLOAD_ORIGIN='http://127.0.0.1:9',
                                REPRO_RELEASE_API_ORIGIN='http://127.0.0.1:9')
                    result = subprocess.run(['bash', str(HERE / 'install-release.sh')],
                                            env=env, text=True, capture_output=True,
                                            timeout=20)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn('invalid release tag', result.stderr)

    def test_a_version_release_still_needs_a_version(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith(('REPRO_', 'GITHUB_'))}
        env.update(REPRO_INSTALL_DIR='/nonexistent/i')
        result = subprocess.run(['bash', str(HERE / 'install-release.sh')], env=env,
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 1)
        self.assertIn('names no release', result.stderr)


class Wiring(unittest.TestCase):
    """The step's place and condition in the composite, and the decision."""

    def decide(self, action=ACTION, **values):
        with tempfile.TemporaryDirectory(prefix='repro-pin-decide-') as scratch:
            output = Path(scratch) / 'output'
            env = {k: v for k, v in os.environ.items() if not k.startswith(('REPRO_', 'GITHUB_'))}
            env.update(dict(RELEASE_INSTALLED='', RELEASE_BIN_DIR='', RESOLVED_TAG='',
                            REPRO_VERSION='', BUILD_REF=SHA, ORIGIN='pin',
                            REPRO_PACKAGE='', PACKAGE_BIN_DIR='', CACHE_BIN_DIR='',
                            PIN_RELEASE_BIN_DIR='', GITHUB_OUTPUT=str(output)), **values)
            result = subprocess.run(['bash', '-c', step_body('Decide install path', action)],
                                    env=env, text=True, capture_output=True, timeout=10)
            return result, output.read_text().splitlines() if output.exists() else []

    def test_an_installed_prerelease_replaces_the_source_build(self):
        result, output = self.decide(PIN_RELEASE_BIN_DIR='C:/t/reprobuild-pin-release/bin')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('install-source=pin-release', output)
        self.assertIn('repro-bin-dir=C:/t/reprobuild-pin-release/bin', output)
        self.assertIn('need-source=false', output)

    def test_a_miss_leaves_the_source_route_unchanged(self):
        result, output = self.decide()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('install-source=source', output)
        self.assertIn('need-source=true', output)

    def test_the_step_runs_only_for_a_windows_source_selection_of_a_commit(self):
        test = condition(STEP)
        self.assertIn("runner.os == 'Windows'", test)
        self.assertIn("inputs.repro-package == ''", test)
        self.assertIn("steps.pin.outputs.release-version == ''", test)
        self.assertIn("steps.pin.outputs.expected-commit != ''", test)
        # These build a different engine than the pinned commit's bundle.
        for name in ['runquota-ref', 'io-mon-ref', 'stackable-hooks-pin']:
            self.assertIn(f"inputs.{name} == ''", test)
        # Linux and macOS are untouched by it.
        self.assertNotIn("'Linux'", test)
        self.assertNotIn("'macOS'", test)

    # The context in which the step runs today: a Windows job installing a
    # pinned commit with no build-input override and no source request.
    TAKEN = {
        'runner.os': 'Windows',
        'inputs.repro-package': '',
        'steps.pin.outputs.release-version': '',
        'steps.pin.outputs.expected-commit': SHA,
        'steps.pin.outputs.source-requested': 'false',
        'inputs.runquota-ref': '',
        'inputs.io-mon-ref': '',
        'inputs.stackable-hooks-pin': '',
    }

    def test_a_commit_pin_without_a_source_request_takes_the_prerelease(self):
        self.assertTrue(evaluate(condition(STEP), self.TAKEN))

    def test_a_source_request_skips_the_prerelease_for_the_source_build(self):
        # from-source: true means a source build, at the same pinned commit:
        # a consumer that drives the engine from its source checkout (with
        # runquota next to it) cannot use a bundle. The decision then finds
        # no PIN_RELEASE_BIN_DIR and builds `build-ref`.
        self.assertFalse(evaluate(condition(STEP),
                                  {**self.TAKEN, 'steps.pin.outputs.source-requested': 'true'}))
        result, output = self.decide()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('install-source=source', output)

    def test_the_source_request_is_the_callers_not_the_selection_kind(self):
        # steps.pin.outputs.from-source is `true` for every commit selection,
        # the very case this route serves; gating on it would retire the
        # route for every caller. The input itself would let a non-literal
        # `True` skip the route while the resolver treats it as false.
        test = condition(STEP)
        self.assertNotIn('steps.pin.outputs.from-source', test)
        self.assertNotIn('inputs.from-source', test)

    def test_the_step_asks_for_the_selected_commit(self):
        step = '\n'.join(step_lines(STEP))
        self.assertIn('      id: pin-release', step)
        self.assertIn('REPRO_BUILD_PIN: ${{ steps.pin.outputs.expected-commit }}', step)
        self.assertIn('EXPECTED_VERSION: ${{ steps.pin.outputs.expected-version }}', step)
        self.assertIn('install-pin-release.sh', step)
        self.assertNotIn('require-checksum', step)

    def test_the_step_sits_between_the_installers_and_the_decision(self):
        source = ACTION.read_text()
        order = [source.index('    - name: ' + name) for name in [
            'Install prebuilt repro CLI from GitHub Release',
            'Substitute the selected repro package from the binary cache',
            STEP, 'Decide install path', 'Clone reprobuild source',
            'Build repro CLI (Windows)']]
        self.assertEqual(order, sorted(order))
        decide = '\n'.join(step_lines('Decide install path'))
        self.assertIn('PIN_RELEASE_BIN_DIR: ${{ steps.pin-release.outputs.bin-dir || '
                      'steps.pin-release-linux.outputs.bin-dir }}', decide)

    def test_the_commit_output_names_the_installed_commit(self):
        self.assertIn("steps.decide.outputs.install-source == 'pin-release'", ACTION.read_text())

    def test_the_windows_source_build_still_leaves_the_nim_compiler_unset(self):
        # fa93d60: the stock Nim env.ps1 provides rejects --compilerArgsFile.
        build = step_body('Build repro CLI (Windows)')
        self.assertIn('"REPRO_NIM_COMPILER"', build)
        self.assertNotIn('REPRO_NIM_COMPILER=', build)


LINUX_STEP = "Install the selected commit's pin prerelease (Linux, when no binary cache holds it)"


class LinuxFallback(unittest.TestCase):
    """The Linux bundle is the fallback after the binary cache, never before.

    Order of the routes on a Linux commit pin: the binary cache (`Substitute
    the selected repro package from the binary cache`, after setup-nix's
    substituter preflight removed every cache it could not reach), then the
    pin prerelease's Linux bundle, then the source build. Each case drives the
    real pieces in that order: the step's `if:` (evaluated), the real
    install-pin-release.sh against a local release origin serving a real
    `reprobuild-<version>-linux-<arch>.tar.gz`, and the real `Decide install
    path` body."""

    # A Linux job installing a pinned commit, no build-input override, no
    # source request, and a binary-cache step that admitted nothing: the
    # hosted runner whose preflight found cache.metacraft-labs.com unreachable.
    UNREACHABLE = {
        'runner.os': 'Linux',
        'inputs.repro-package': '',
        'steps.pin.outputs.release-version': '',
        'steps.pin.outputs.expected-commit': SHA,
        'steps.pin.outputs.source-requested': 'false',
        'inputs.io-mon-pin': '',
        'inputs.runquota-ref': '',
        'steps.cache.outputs.bin-dir': '',
    }
    CACHE_BIN = '/nix/store/cjl3iv6q5w1v7hdbak1c8c0nfnzkqlhj-reprobuild-0.2.38/bin'

    def setUp(self):
        if platform.system() != 'Linux':
            self.skipTest('installs the Linux archive, which install-release.sh selects by uname')
        self.origin = PinPrerelease('test_a_published_prerelease_is_installed_from_this_repository')
        self.origin.setUp()
        self.addCleanup(self.origin.doCleanups)

    def chain(self, context, action=ACTION, cache_bin=''):
        """Run the routes as the composite does; return Decide's output.

        Decide's inputs are not handed over directly: its `env:` bindings are
        evaluated from the step outputs, so a binding that stops reading the
        Linux step changes the outcome. The Windows step must stay skipped on
        every Linux context."""
        windows = {'inputs.io-mon-ref': '', 'inputs.stackable-hooks-pin': '', **context}
        self.assertFalse(evaluate(condition(STEP, action), windows))
        pin_release_bin = ''
        if evaluate(condition(LINUX_STEP, action), context):
            result = self.origin.run_script()
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            outputs = dict(line.split('=', 1) for line in self.origin.written('output'))
            pin_release_bin = outputs.get('bin-dir', '')
        steps = {'steps.cache.outputs.bin-dir': cache_bin,
                  'steps.pin-release.outputs.bin-dir': '',
                  'steps.pin-release-linux.outputs.bin-dir': pin_release_bin}
        result, output = Wiring().decide(
            action,
            CACHE_BIN_DIR=env_binding('Decide install path', 'CACHE_BIN_DIR', steps, action),
            PIN_RELEASE_BIN_DIR=env_binding('Decide install path', 'PIN_RELEASE_BIN_DIR', steps, action))
        self.assertEqual(result.returncode, 0, result.stderr)
        return output

    def test_the_bundle_is_used_when_no_substituter_answers(self):
        self.origin.publish()
        output = self.chain(self.UNREACHABLE)
        self.assertIn('install-source=pin-release', output)
        bin_dir = str(self.origin.root / 'reprobuild-pin-release' / 'bin')
        self.assertIn(f'repro-bin-dir={bin_dir}', output)
        helper = f'REPROBUILD_NIX_DAEMON_BIN={bin_dir}/reprobuild-nix-daemon'
        self.assertEqual(self.origin.written('env'), [helper])
        self.assertIn(self.origin.prefix + self.origin.asset(), self.origin.requests)
        self.assertTrue(self.origin.asset().endswith('-linux-%s.tar.gz' % self.origin.arch))

    def test_the_bundle_is_not_used_when_the_cache_answers(self):
        # Negative control of the case above: the same published bundle, but
        # the cache step admitted the package. The bundle is never asked for.
        self.origin.publish()
        output = self.chain({**self.UNREACHABLE, 'steps.cache.outputs.bin-dir': self.CACHE_BIN},
                            cache_bin=self.CACHE_BIN)
        self.assertIn('install-source=cache', output)
        self.assertIn(f'repro-bin-dir={self.CACHE_BIN}', output)
        self.assertEqual(self.origin.requests, [])

    def test_a_bundle_whose_sha256_does_not_match_is_refused(self):
        self.origin.publish(digest='0' * 64)
        self.assertTrue(evaluate(condition(LINUX_STEP), self.UNREACHABLE))
        result = self.origin.run_script()
        self.origin.assert_hard_failure(result)
        self.assertIn('checksum MISMATCH', result.stderr)
        self.assertFalse((self.origin.root / 'reprobuild-pin-release').exists())

    def test_a_missing_bundle_falls_back_to_the_source_build(self):
        # The prerelease carries only the Windows archive (every pin before
        # the Linux bundle was published), or does not exist at all.
        other = 'reprobuild-1.2.3-windows-x86_64.zip'
        for sums in [f'{"b" * 64}  {other}\n', None]:
            with self.subTest(sums=sums):
                self.origin.routes.clear()
                self.origin.requests.clear()
                if sums:
                    self.origin.routes[self.origin.prefix + 'SHA256SUMS'] = (200, sums.encode())
                output = self.chain(self.UNREACHABLE)
                self.assertIn('install-source=source', output)
                self.assertIn('need-source=true', output)
                self.assertNotIn(self.origin.prefix + other, self.origin.requests)

    def test_what_keeps_the_bundle_away(self):
        # Each of these must leave the step skipped: a source request, a
        # build-input override, a release or caller package, a branch name,
        # and another OS (Windows has its own step, macOS has no bundle).
        skipped = [
            ('steps.pin.outputs.source-requested', 'true'),
            ('inputs.io-mon-pin', 'f' * 40),
            ('inputs.runquota-ref', 'dev'),
            ('inputs.repro-package', '/nix/store/x-reprobuild'),
            ('steps.pin.outputs.release-version', 'v0.2.31'),
            ('steps.pin.outputs.expected-commit', ''),
            ('runner.os', 'macOS'),
            ('runner.os', 'Windows'),
        ]
        for reference, value in skipped:
            with self.subTest(reference=reference, value=value):
                self.assertFalse(evaluate(condition(LINUX_STEP), {**self.UNREACHABLE, reference: value}))
        self.assertTrue(evaluate(condition(LINUX_STEP), self.UNREACHABLE))

    def test_the_step_comes_after_the_cache_and_before_the_decision(self):
        source = ACTION.read_text()
        order = [source.index('    - name: ' + name) for name in [
            'Substitute the selected repro package from the binary cache',
            LINUX_STEP, 'Decide install path', 'Clone reprobuild source',
            'Build repro CLI (Linux/macOS)']]
        self.assertEqual(order, sorted(order))
        step = '\n'.join(step_lines(LINUX_STEP))
        self.assertIn('      id: pin-release-linux', step)
        self.assertIn('REPRO_BUILD_PIN: ${{ steps.pin.outputs.expected-commit }}', step)
        self.assertIn('EXPECTED_VERSION: ${{ steps.pin.outputs.expected-version }}', step)
        self.assertIn('install-pin-release.sh', step)
        self.assertNotIn('require-checksum', step)

    def test_the_bundle_name_is_the_one_the_pins_workflow_publishes(self):
        # linux-pin-release-plan names the asset; install-release.sh looks for
        # reprobuild-<version>-<os>-<arch>.tar.gz. A rename on either side
        # would make every Linux job miss the bundle silently.
        workflow = (REPO / '.github' / 'workflows' / 'pins.yml').read_text()
        self.assertIn('asset="reprobuild-$version-linux-x86_64.tar.gz"', workflow)
        installer = (HERE / 'install-release.sh').read_text()
        self.assertIn('asset_name="reprobuild-${version}-${PLATFORM}-${ARCH}.${ARCHIVE_EXT}"', installer)
        # The package directory inside the archive is the asset name minus .tar.gz.
        self.assertIn('pkg_dir="${extract_dir}/reprobuild-${version}-${PLATFORM}-${ARCH}"', installer)
        package = (REPO / 'tools' / 'package-linux-pin-release.sh').read_text()
        self.assertIn('pkg_name="reprobuild-${version}-linux-${arch}"', package)
        self.assertIn('asset="${pkg_name}.tar.gz"', package)


class MutationControls(unittest.TestCase):
    """Each guard above is load-bearing: break it in a copy of the scripts and
    the case that relies on it must change outcome."""

    def mutated(self, name, old, new):
        scratch = Path(tempfile.mkdtemp(prefix='repro-pin-mutant-'))
        self.addCleanup(shutil.rmtree, scratch)
        for script in ['install-pin-release.sh', 'install-release.sh', 'export-nix-daemon-bin.sh']:
            shutil.copy(HERE / script, scratch / script)
        text = (scratch / name).read_text()
        self.assertEqual(text.count(old), 1, (name, old))
        (scratch / name).write_text(text.replace(old, new))
        return scratch

    def case(self, scripts, test):
        case = PinPrerelease(test)
        case.scripts = scripts
        result = unittest.TestResult()
        case.run(result)
        return result.wasSuccessful()

    def test_the_real_scripts_pass_the_cases_the_mutants_target(self):
        for test in ['test_a_swapped_archive_is_refused_although_its_manifest_agrees',
                      'test_without_a_recorded_hash_the_release_is_not_asked',
                      'test_a_checksum_mismatch_fails_and_does_not_fall_back',
                      'test_require_checksum_false_does_not_reach_this_route',
                      'test_a_prerelease_without_this_platforms_archive_takes_the_source_route',
                      'test_a_published_prerelease_is_installed_from_this_repository',
                      'test_on_linux_the_bundles_nix_daemon_helper_is_exported',
                      'test_on_linux_a_bundle_without_an_executable_helper_fails']:
            with self.subTest(test=test):
                self.assertTrue(self.case(HERE, test))

    def test_a_wrapper_that_does_not_pass_the_recorded_hashes_is_caught(self):
        # Back to SHA256SUMS alone: the swapped archive and its agreeing
        # manifest would be installed.
        scripts = self.mutated('install-pin-release.sh',
                                '  REPRO_PINNED_SHA256S="${recorded}" REPRO_REQUIRE_PINNED_SHA256=true \\\n', '')
        self.assertFalse(self.case(scripts, 'test_a_swapped_archive_is_refused_although_its_manifest_agrees'))

    def test_an_installer_that_does_not_check_the_recorded_hash_is_caught(self):
        scripts = self.mutated('install-release.sh',
                                '    if [ "${pinned_actual}" != "${PINNED_SHA256}" ]; then\n',
                                '    if false; then\n')
        self.assertFalse(self.case(scripts, 'test_a_swapped_archive_is_refused_although_its_manifest_agrees'))

    def test_a_wrapper_that_ignores_the_recorded_commit_is_caught(self):
        scripts = self.mutated('install-pin-release.sh',
                                'if [ "${recorded_commit}" != "${pin}" ] || [ -z "${recorded}" ]; then\n',
                                'if [ -z "${recorded}" ]; then\n')
        self.assertFalse(self.case(scripts, 'test_without_a_recorded_hash_the_release_is_not_asked'))

    def test_a_wrapper_that_falls_back_on_any_failure_is_caught(self):
        scripts = self.mutated('install-pin-release.sh', '  3)\n', '  *)\n')
        self.assertFalse(self.case(scripts, 'test_a_checksum_mismatch_fails_and_does_not_fall_back'))

    def test_a_wrapper_that_honours_require_checksum_false_is_caught(self):
        scripts = self.mutated('install-pin-release.sh', ' REPRO_REQUIRE_CHECKSUM=true', '')
        self.assertFalse(self.case(scripts, 'test_require_checksum_false_does_not_reach_this_route'))

    def test_a_manifest_read_in_a_subshell_is_caught(self):
        # skip() inside `$(...)` exits only the subshell; the ERR trap then
        # turns the routine "no archive here" into a hard error.
        scripts = self.mutated('install-release.sh',
                                '    version_from_sums "${sums_path}"\n    version="${SUMS_VERSION}"\n',
                                '    version="$(version_from_sums "${sums_path}"; printf %s "${SUMS_VERSION}")"\n')
        self.assertFalse(self.case(
            scripts, 'test_a_prerelease_without_this_platforms_archive_takes_the_source_route'))

    def test_a_wrapper_asking_reprobuild_instead_of_this_repository_is_caught(self):
        scripts = self.mutated('install-pin-release.sh',
                                ':-metacraft-labs/metacraft-github-actions}', ':-metacraft-labs/reprobuild}')
        self.assertFalse(self.case(scripts, 'test_a_published_prerelease_is_installed_from_this_repository'))

    def test_a_wrapper_that_does_not_export_the_helper_is_caught(self):
        scripts = self.mutated('export-nix-daemon-bin.sh',
                                '  echo "REPROBUILD_NIX_DAEMON_BIN=${helper}" >> "${GITHUB_ENV}"\n', '')
        self.assertFalse(self.case(scripts, 'test_on_linux_the_bundles_nix_daemon_helper_is_exported'))

    def test_a_wrapper_that_does_not_call_the_shared_export_is_caught(self):
        scripts = self.mutated('install-pin-release.sh',
                                '      export_nix_daemon_bin "${bin_dir}" "the pin prerelease ${repo}@${tag}" || exit 1\n',
                                '')
        self.assertFalse(self.case(scripts, 'test_on_linux_the_bundles_nix_daemon_helper_is_exported'))

    def test_a_wrapper_that_ignores_the_shared_exports_refusal_is_caught(self):
        scripts = self.mutated('install-pin-release.sh',
                                '"the pin prerelease ${repo}@${tag}" || exit 1', '"x" || true')
        self.assertFalse(self.case(scripts, 'test_on_linux_a_bundle_without_an_executable_helper_fails'))

    def test_a_wrapper_that_does_not_check_the_helper_is_caught(self):
        scripts = self.mutated('export-nix-daemon-bin.sh',
                                '[ ! -f "${helper}" ] || [ ! -x "${helper}" ]', 'false')
        self.assertFalse(self.case(scripts, 'test_on_linux_a_bundle_without_an_executable_helper_fails'))

    def test_a_wrapper_that_checks_only_the_execute_bit_is_caught(self):
        scripts = self.mutated('export-nix-daemon-bin.sh',
                                '[ ! -f "${helper}" ] || ', '')
        self.assertFalse(self.case(scripts, 'test_on_linux_a_bundle_without_an_executable_helper_fails'))

    def test_a_non_executable_helper_is_refused_and_the_wrapper_that_does_not_test_it_is_caught(self):
        # Positive control first: with the installer's chmod removed, the real
        # wrapper refuses a helper that has no execute bit.
        chmod = '  chmod +x "${INSTALL_DIR}/bin/"* 2>/dev/null || true\n'
        scripts = self.mutated('install-release.sh', chmod, '')
        self.assertTrue(self.case(scripts, 'a_non_executable_helper_fails'))
        # Then without the shared -x test it is accepted.
        wrapper = scripts / 'export-nix-daemon-bin.sh'
        text = wrapper.read_text()
        old = ' || [ ! -x "${helper}" ]'
        self.assertEqual(text.count(old), 1)
        wrapper.write_text(text.replace(old, ''))
        self.assertFalse(self.case(scripts, 'a_non_executable_helper_fails'))

    def mutated_action(self, old, new):
        scratch = Path(tempfile.mkdtemp(prefix='repro-pin-mutant-'))
        self.addCleanup(shutil.rmtree, scratch)
        action = ACTION.read_text()
        self.assertEqual(action.count(old), 1, old)
        (scratch / 'action.yml').write_text(action.replace(old, new))
        return scratch / 'action.yml'

    def linux_case(self, action, test, context):
        case = LinuxFallback(test)
        case.setUp()
        self.addCleanup(case.doCleanups)
        case.origin.publish()
        return case.chain(context, action,
                          cache_bin=context['steps.cache.outputs.bin-dir'])

    def test_a_linux_step_that_ignores_the_cache_result_is_caught(self):
        # Without the cache clause the bundle would be installed even where
        # the cache served the package; Decide still prefers the cache, but the
        # job would have downloaded the bundle first. The negative control
        # must see the request.
        if platform.system() != 'Linux':
            self.skipTest('Linux archive')
        action = self.mutated_action(" && steps.cache.outputs.bin-dir == '' }}", ' }}')
        case = LinuxFallback('test_the_bundle_is_not_used_when_the_cache_answers')
        case.setUp()
        self.addCleanup(case.doCleanups)
        case.origin.publish()
        served = {**LinuxFallback.UNREACHABLE,
                  'steps.cache.outputs.bin-dir': LinuxFallback.CACHE_BIN}
        case.chain(served, action, cache_bin=LinuxFallback.CACHE_BIN)
        self.assertNotEqual(case.origin.requests, [])

    def test_a_decision_that_ignores_the_linux_step_is_caught(self):
        if platform.system() != 'Linux':
            self.skipTest('Linux archive')
        action = self.mutated_action(' || steps.pin-release-linux.outputs.bin-dir }}', ' }}')
        # The same chain that installs the bundle in
        # test_the_bundle_is_used_when_no_substituter_answers: the bundle is
        # still downloaded, but Decide, reading only the Windows step, routes
        # to the source build.
        case = LinuxFallback('test_the_bundle_is_used_when_no_substituter_answers')
        case.setUp()
        self.addCleanup(case.doCleanups)
        case.origin.publish()
        output = case.chain(LinuxFallback.UNREACHABLE, action)
        self.assertNotEqual(case.origin.requests, [])
        self.assertIn('install-source=source', output)

    def test_a_linux_step_without_the_os_clause_is_caught(self):
        # Without `runner.os == 'Linux'` the Linux step would also run on
        # macOS, which has no bundle; test_what_keeps_the_bundle_away must
        # see it.
        action = self.mutated_action("if: ${{ runner.os == 'Linux' && inputs.repro-package == '' && "
                                      "steps.pin.outputs.release-version == '' && "
                                      "steps.pin.outputs.expected-commit != '' && "
                                      "steps.pin.outputs.source-requested != 'true' && inputs.io-mon-pin",
                                      "if: ${{ inputs.repro-package == '' && "
                                      "steps.pin.outputs.release-version == '' && "
                                      "steps.pin.outputs.expected-commit != '' && "
                                      "steps.pin.outputs.source-requested != 'true' && inputs.io-mon-pin")
        self.assertTrue(evaluate(condition(LINUX_STEP, action),
                                  {**LinuxFallback.UNREACHABLE, 'runner.os': 'macOS'}))

    def test_a_decision_without_the_pin_release_branch_is_caught(self):
        scratch = Path(tempfile.mkdtemp(prefix='repro-pin-mutant-'))
        self.addCleanup(shutil.rmtree, scratch)
        action = ACTION.read_text()
        old = '        elif [ -n "${PIN_RELEASE_BIN_DIR:-}" ]; then\n'
        self.assertEqual(action.count(old), 1)
        (scratch / 'action.yml').write_text(action.replace(old, '        elif false; then\n'))
        result, output = Wiring().decide(scratch / 'action.yml',
                                          PIN_RELEASE_BIN_DIR='C:/t/bin')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('install-source=pin-release', output)


def trust_root_bindings(name, action=ACTION):
    """REPRO_PIN_FILE and REPRO_PIN_RELEASE_REPO as the step's `env:` sets
    them, with `github.action_path` read as this action's directory. Only a
    literal, or the action path followed by a literal, is accepted."""
    out = {}
    for key in ('REPRO_PIN_FILE', 'REPRO_PIN_RELEASE_REPO'):
        prefix = f'        {key}: '
        line = next((l for l in step_lines(name, action) if l.startswith(prefix)), None)
        if line is None:
            continue
        value = line[len(prefix):]
        value = value.replace('${{ github.action_path }}', str(HERE))
        if '${{' in value:
            raise ValueError(f'not a literal binding: {line!r}')
        out[key] = value
    return out


if __name__ == '__main__':
    unittest.main()

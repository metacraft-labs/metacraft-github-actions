"""Exercise the real installer/decision bodies over HTTP and real archives.

Only the SDK executable is a stand-in: SDK runtime qualification belongs to
Reprobuild's real release smoke tests. This suite tests selection, integrity and
error routing, including a misleading ambient CLI; it does not certify a bundle.
"""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import zipfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parent

# The Bash that executes install-release.sh. Defaults to the `bash` on PATH;
# set INSTALL_RELEASE_BASH to run the installer cases under another one, such
# as a Bash 3.2 build, without changing anything else the suite runs.
INSTALL_BASH = os.environ.get('INSTALL_RELEASE_BASH') or 'bash'


def find_bash3():
    """Return a Bash 3.x to parse-check with, or (None, reason).

    BASH32 overrides the search and must name a Bash 3.x. Otherwise /bin/bash
    is used when it is one, which it is on stock macOS, whose runners are where
    the action's scripts meet it."""
    override = os.environ.get('BASH32')
    candidates = [override] if override else ['/bin/bash']
    for candidate in candidates:
        if not os.access(candidate, os.X_OK):
            if override:
                raise AssertionError(f'BASH32={override} is not executable')
            continue
        version = subprocess.run(
            [candidate, '-c', 'printf %s "${BASH_VERSINFO[0]}"'],
            text=True, capture_output=True, timeout=10).stdout.strip()
        if version == '3':
            return candidate, None
        if override:
            raise AssertionError(f'BASH32={override} is Bash {version!r}, not 3.x')
    return None, ('no Bash 3.x found: /bin/bash is not one here; set BASH32 '
                  'to a Bash 3.2 build to run this check off macOS')


def repository_shell_scripts():
    listed = subprocess.run(['git', '-C', str(REPO), 'ls-files', '-z', '--', '*.sh'],
                            capture_output=True)
    if listed.returncode == 0:
        names = [n for n in listed.stdout.decode().split('\0') if n]
        return sorted(REPO / n for n in names)
    return sorted(p for p in REPO.rglob('*.sh') if '.git' not in p.parts)


class Bash32Parse(unittest.TestCase):
    """Every shell script must parse under Bash 3.2, the /bin/bash on macOS.

    Bash 3.2's command-substitution parser rejects bodies newer Bash accepts:
    a `while`/`case` loop with comments inside `$(...)` made install-release.sh
    fail on every macOS runner before running a single line, while the Linux
    legs, on Bash 5, stayed green. Only a real 3.x interpreter detects this, so
    the check runs one rather than linting for known shapes."""

    def test_every_shell_script_parses_under_bash_3(self):
        bash3, reason = find_bash3()
        if bash3 is None:
            self.skipTest(reason)
        scripts = repository_shell_scripts()
        self.assertIn(HERE / 'install-release.sh', scripts)
        for script in scripts:
            with self.subTest(script=str(script.relative_to(REPO))):
                result = subprocess.run([bash3, '-n', str(script)], text=True,
                                        capture_output=True, timeout=20)
                self.assertEqual(result.returncode, 0, result.stderr)


def step_lines(name):
    lines = (HERE / 'action.yml').read_text().splitlines()
    start = lines.index('    - name: ' + name)
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].startswith('    - name: ')), len(lines))
    return lines[start:end]


def step_body(name):
    lines = step_lines(name)
    run = lines.index('      run: |')
    return '\n'.join(line[8:] if line.startswith('        ') else ''
                    for line in lines[run + 1:]) + '\n'


class ReleaseSelection(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='repro-release-contract-')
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
                status, body = routes.get(handler.path, (404, b'absent'))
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
                    if not k.startswith(('REPRO_', 'GITHUB_', 'GH_TOKEN'))}
        self.env.update(REPRO_RELEASE_DOWNLOAD_ORIGIN=f'http://127.0.0.1:{server.server_port}',
                        REPRO_RELEASE_API_ORIGIN=f'http://127.0.0.1:{server.server_port}',
                        REPRO_INSTALL_DIR=str(self.root / 'installed'),
                        REPRO_VERSION='1.2.3', GITHUB_OUTPUT=str(self.root / 'output'),
                        # A release pin of v1.2.3: archive() records the
                        # reviewed digest of what it publishes.
                        REPRO_REVIEWED_TAG='v1.2.3', REPRO_REVIEWED_DIGESTS='',
                        GITHUB_PATH=str(self.root / 'path'), RUNNER_TEMP=str(self.root),
                        GITHUB_ENV=str(self.root / 'env'), RUNNER_OS='Linux')

    def archive(self, reported='1.2.3', corrupt_checksum=False, links=(), helper=0o755,
                reviewed=True, marker=None):
        """Publish a release archive; `links` is (path, target) symlinks to add
        under the package root, after any parent directories they need. Like
        the real Linux and macOS archives (v0.2.0 on), it carries
        bin/reprobuild-nix-daemon with mode `helper`; None leaves it out,
        'dir' makes it a directory. The pin reviews its real digest
        (`reviewed` True), the given digest, or nothing (False). With
        `marker`, running its CLI creates that file."""
        name = f'reprobuild-1.2.3-{self.os_name}-{self.arch}'
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w:gz') as archive:
            touch = f'touch "{marker}"\n' if marker else ''
            body = f'#!/bin/sh\n{touch}printf "%s\\n" "repro {reported}"\n'.encode()
            entry = tarfile.TarInfo(name + '/bin/repro')
            entry.size, entry.mode = len(body), 0o755
            archive.addfile(entry, io.BytesIO(body))
            if helper == 'dir':
                entry = tarfile.TarInfo(name + '/bin/reprobuild-nix-daemon')
                entry.type, entry.mode = tarfile.DIRTYPE, 0o755
                archive.addfile(entry)
            elif helper is not None:
                body = b'#!/bin/sh\nexit 0\n'
                entry = tarfile.TarInfo(name + '/bin/reprobuild-nix-daemon')
                entry.size, entry.mode = len(body), helper
                archive.addfile(entry, io.BytesIO(body))
            for path, target in links:
                parent = name
                for part in Path(path).parent.parts:
                    parent += '/' + part
                    folder = tarfile.TarInfo(parent)
                    folder.type, folder.mode = tarfile.DIRTYPE, 0o755
                    archive.addfile(folder)
                link = tarfile.TarInfo(f'{name}/{path}')
                link.type, link.linkname = tarfile.SYMTYPE, target
                archive.addfile(link)
        payload = data.getvalue()
        asset = name + '.tar.gz'
        prefix = '/metacraft-labs/reprobuild/releases/download/v1.2.3/'
        digest = '0' * 64 if corrupt_checksum else hashlib.sha256(payload).hexdigest()
        self.routes[prefix + 'SHA256SUMS'] = (200, f'{digest}  {asset}\n'.encode())
        self.routes[prefix + asset] = (200, payload)
        if reviewed:
            real = hashlib.sha256(payload).hexdigest()
            self.env['REPRO_REVIEWED_DIGESTS'] = f'{asset}={real if reviewed is True else reviewed}'
        return asset, payload

    def install(self):
        return subprocess.run([INSTALL_BASH, str(HERE / 'install-release.sh')],
                              env=self.env, text=True, capture_output=True, timeout=20)

    def test_parent_forwards_release_and_source_selection_to_published_helper(self):
        # This guards the composite's actual wiring; HTTP tests below exercise
        # the selected child's real installer rather than a replacement SDK.
        parent = (HERE.parent / 'setup-dev-env' / 'action.yml').read_text()
        step = parent.split('    - name: Install the repro CLI (reprobuild)\n', 1)[1]
        step = step.split('    # ------------------------------------------------------------------', 1)[0]
        self.assertRegex(step, r'(?m)^      uses: metacraft-labs/'
                        r'metacraft-github-actions/setup-reprobuild@[0-9a-f]{40}$')
        # The revision is the parent's own pin selection, never the raw inputs.
        # from-source carries the caller's source request, not the resolver's
        # `from-source` (true for every commit selection): the leaf reads it
        # to keep a prebuilt of the commit out, and would otherwise skip
        # Windows' pin prerelease for every caller.
        for child, output in [('repro-version', 'release-version'),
                              ('repro-build-pin', 'build-ref'),
                              ('from-source', 'source-requested')]:
            self.assertIn('        ' + child + ': ${{ steps.repro-pin.outputs.' + output + ' }}\n', step)
        for child, source in [('sibling-owner', 'token-owner'),
                              ('runquota-ref', 'repro-runquota-pin'),
                              ('io-mon-ref', 'repro-io-mon-pin'),
                              ('stackable-hooks-pin', 'repro-stackable-hooks-pin')]:
            self.assertIn('        ' + child + ': ${{ inputs.' + source + ' }}\n', step)
        parent_input = re.search(r'^  repro-version:\n(.*?)(?=^  [a-z])',
                                parent, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(parent_input)
        self.assertIn('    default: ""\n', parent_input.group(1))
        select = parent.split('    - name: Select the Reprobuild revision (reprobuild)\n', 1)[1]
        select = select.split('    - name: ', 1)[0]
        self.assertIn('../setup-reprobuild/resolve-reprobuild-pin.sh', select)
        for name, source in [('REPRO_VERSION', 'repro-version'),
                              ('REPRO_BUILD_PIN', 'repro-build-pin'),
                              ('FROM_SOURCE', 'repro-from-source')]:
            self.assertIn('        ' + name + ': ${{ inputs.' + source + ' }}\n', select)

    def test_no_revision_default_remains(self):
        # The pin is the only default: no `dev` branch and no `latest`
        # release is chosen when the caller names nothing.
        for manifest in (HERE / 'action.yml', HERE.parent / 'setup-dev-env' / 'action.yml'):
            source = manifest.read_text()
            for name in ('repro-version', 'repro-build-pin'):
                block = re.search(r'^  ' + name + r':\n(.*?)(?=^  [a-z]|^outputs:|^runs:)',
                                  source, re.MULTILINE | re.DOTALL)
                self.assertIsNotNone(block, (manifest, name))
                self.assertIn('    default: ""\n', block.group(1), (manifest, name))
            self.assertNotIn(':-dev}', source, manifest)
            self.assertNotIn(':-latest}', source, manifest)
        self.assertNotIn(':-latest}', (HERE / 'install-release.sh').read_text())

    def test_parent_names_a_setup_reprobuild_that_reads_the_pin(self):
        # setup-dev-env runs setup-reprobuild at a fixed commit of this
        # repository. That commit must be in this history, carry the pin and
        # its resolver, keep no revision default, and accept every input the
        # parent forwards; an older commit installs the pre-pin default the
        # moment the parent's selection is empty, and silently drops inputs
        # it does not declare. Reading it needs the full history
        # (`fetch-depth: 0`); a shallow clone fails here instead of skipping.
        parent = (HERE.parent / 'setup-dev-env' / 'action.yml').read_text()
        step = parent.split('    - name: Install the repro CLI (reprobuild)\n', 1)[1]
        step = step.split('    # ------------------------------------------------------------------', 1)[0]
        sha = re.search(r'(?m)^      uses: metacraft-labs/metacraft-github-actions/'
                        r'setup-reprobuild@([0-9a-f]{40})$', step).group(1)

        def git(*args):
            return subprocess.run(['git', '-C', str(REPO), *args],
                                  text=True, capture_output=True, timeout=30)

        exists = git('cat-file', '-e', sha + '^{commit}')
        self.assertEqual(
            exists.returncode, 0,
            f'setup-reprobuild@{sha} is not in this clone; a shallow '
            f'checkout cannot run this check (use fetch-depth: 0)')
        self.assertEqual(
            git('merge-base', '--is-ancestor', sha, 'HEAD').returncode, 0,
            f'setup-reprobuild@{sha} is not in the history of HEAD')
        for path in ('pins/reprobuild.json', 'setup-reprobuild/resolve-reprobuild-pin.sh'):
            self.assertEqual(
                git('cat-file', '-e', f'{sha}:{path}').returncode, 0,
                f'setup-reprobuild@{sha} has no {path}')
        leaf = git('show', f'{sha}:setup-reprobuild/action.yml')
        self.assertEqual(leaf.returncode, 0, leaf.stderr)
        leaf = leaf.stdout
        for name in ('repro-version', 'repro-build-pin'):
            block = re.search(r'^  ' + name + r':\n(.*?)(?=^  [a-z]|^outputs:|^runs:)',
                              leaf, re.MULTILINE | re.DOTALL)
            self.assertIsNotNone(block, (sha, name))
            self.assertIn('    default: ""\n', block.group(1), (sha, name))
        self.assertNotIn(':-dev}', leaf, sha)
        self.assertNotIn(':-latest}', leaf, sha)
        self.assertIn('resolve-reprobuild-pin.sh', leaf, sha)
        inputs = leaf.split('\ninputs:\n', 1)[1].split('\noutputs:\n', 1)[0].split('\nruns:\n', 1)[0]
        declared = set(re.findall(r'(?m)^  ([a-z][a-z0-9-]*):$', inputs))
        with_block = step.split('      with:\n', 1)[1].split('\n    - name: ', 1)[0]
        forwarded = re.findall(r'(?m)^        ([a-z][a-z0-9-]*): ', with_block)
        self.assertTrue(forwarded)
        for name in forwarded:
            self.assertIn(name, declared, f'setup-reprobuild@{sha} has no input {name}')

        # The named commit must also run the setup-reprobuild of this
        # checkout. A fix to the leaf reaches setup-dev-env's callers only
        # through this pin, and the leaf's own jobs here run `./setup-reprobuild`,
        # so a stale pin passes every other check while callers keep the old
        # behaviour. Compare what the leaf executes: its own directory and the
        # sibling directories it reaches through `../`, without their tests.
        dirs = {'setup-reprobuild'}
        dirs.update(re.findall(
            r'(?:GITHUB_ACTION_PATH\}|github\.action_path \}\})/\.\./([A-Za-z0-9_-]+)/',
            (HERE / 'action.yml').read_text()))
        pathspec = sorted(dirs) + [
            ':(exclude,glob)**/test-*',
            ':(exclude,glob)**/*-test.sh',
            ':(exclude,glob)**/__pycache__/**',
        ]
        drift = git('diff', '--name-only', sha, 'HEAD', '--', *pathspec)
        self.assertEqual(drift.returncode, 0, drift.stderr)
        self.assertEqual(
            drift.stdout, '',
            f'setup-dev-env runs setup-reprobuild@{sha}, which differs from this '
            f'checkout in:\n{drift.stdout}Move the pin in setup-dev-env/action.yml '
            f'to the newest commit that changes these files.')

    def test_the_parent_hands_the_leaf_its_own_pin(self):
        # setup-dev-env runs an older setup-reprobuild commit, whose own pin
        # may record another commit's archives; the digests that apply are
        # the ones in the pin the caller selected, the parent's. The leaf
        # reads the file it is handed (resolve-reprobuild-pin.sh reports it
        # absolute for that).
        parent = (HERE.parent / 'setup-dev-env' / 'action.yml').read_text()
        step = parent.split('    - name: Install the repro CLI (reprobuild)\n', 1)[1]
        step = step.split('    # ------------------------------------------------------------------', 1)[0]
        self.assertIn('        pin-file: ${{ steps.repro-pin.outputs.pin-file }}\n', step)
        leaf = (HERE / 'action.yml').read_text()
        self.assertIn('        REPRO_PIN_FILE: ${{ inputs.pin-file }}\n', leaf)

    def test_nested_setup_nix_is_the_newest_commit_that_changes_it(self):
        # setup-reprobuild and setup-dev-env run setup-nix by commit, so that a
        # replay from a checkout at an older commit runs that commit's
        # setup-nix (README, "Replaying a run at that commit"). The named
        # commit must be in this history and run what this checkout's
        # setup-nix runs, or a fix to setup-nix never reaches their callers.
        # Compare setup-nix and every directory it reaches through `../`,
        # transitively, without their tests. Needs the full history.
        def git(*args):
            return subprocess.run(['git', '-C', str(REPO), *args],
                                  text=True, capture_output=True, timeout=30)

        listed = git('ls-files', '-z')
        self.assertEqual(listed.returncode, 0, listed.stderr)
        tracked = [n for n in listed.stdout.split('\0') if n]

        def is_test(name):
            base = name.rsplit('/', 1)[-1]
            return (base.startswith('test-') or base.endswith('-test.sh')
                    or base.endswith('-test.cjs') or '/tests/' in name)

        # A pin file is data setup-nix reads, one tool per file: setup-nix
        # runs `pins/nix.json`, not the other tools' pins, so it reaches that
        # file alone. A Reprobuild or CodeTracer bump does not change what
        # setup-nix runs; a Nix bump does.
        dirs, pin_files, todo = set(), set(), ['setup-nix']
        while todo:
            d = todo.pop()
            if d in dirs:
                continue
            dirs.add(d)
            for name in tracked:
                if name.startswith(d + '/') and not is_test(name):
                    text = (REPO / name).read_text(errors='replace')
                    pin_files.update(
                        'pins/' + f for f in re.findall(r'\.\./pins/([a-z0-9-]+\.json)', text))
                    for ref in re.findall(r'\.\./([A-Za-z0-9_-]+)', text):
                        if ref != 'pins' and (REPO / ref).is_dir():
                            todo.append(ref)
        self.assertIn('git-auth', dirs)
        self.assertIn('pins/nix.json', pin_files)
        for name in pin_files:
            self.assertIn(name, tracked, f'setup-nix reads {name}, which is not tracked')
        pathspec = sorted(dirs) + sorted(pin_files) + [
            ':(exclude,glob)**/test-*',
            ':(exclude,glob)**/*-test.sh',
            ':(exclude,glob)**/*-test.cjs',
            ':(exclude,glob)**/tests/**',
            ':(exclude,glob)**/__pycache__/**',
        ]
        pins = set()
        for parent in ('setup-reprobuild', 'setup-dev-env'):
            text = (REPO / parent / 'action.yml').read_text()
            refs = re.findall(r'(?m)^ +uses: metacraft-labs/metacraft-github-actions/'
                              r'setup-nix@(\S+)$', text)
            self.assertTrue(refs, parent)
            for ref in refs:
                self.assertRegex(ref, r'^[0-9a-f]{40}$', f'{parent} runs setup-nix@{ref}')
                pins.add(ref)
        for sha in sorted(pins):
            self.assertEqual(
                git('cat-file', '-e', sha + '^{commit}').returncode, 0,
                f'setup-nix@{sha} is not in this clone; a shallow checkout '
                f'cannot run this check (use fetch-depth: 0)')
            self.assertEqual(
                git('merge-base', '--is-ancestor', sha, 'HEAD').returncode, 0,
                f'setup-nix@{sha} is not in the history of HEAD')
            drift = git('diff', '--name-only', sha, 'HEAD', '--', *pathspec)
            self.assertEqual(drift.returncode, 0, drift.stderr)
            self.assertEqual(
                drift.stdout, '',
                f'setup-reprobuild or setup-dev-env runs setup-nix@{sha}, which '
                f'differs from this checkout in:\n{drift.stdout}Move both to the '
                f'newest commit that changes these files, then move '
                f'setup-dev-env\'s setup-reprobuild pin to the commit that does.')

    def test_sdk_dependency_provisioner_chooses_no_reprobuild_revision(self):
        # reprobuild-provision follows the checkout setup-reprobuild selected;
        # an input of its own would be a second default beside the pin.
        source = (HERE.parent / 'reprobuild-provision' / 'action.yml').read_text()
        inputs = source.split('\ninputs:\n', 1)[1].split('\nruns:\n', 1)[0]
        for name in ('repro-version', 'repro-build-pin', 'reprobuild-ref', 'reprobuild-rev'):
            self.assertNotRegex(inputs, r'(?m)^  ' + name + r':$')

    def test_parent_has_no_unconditional_sdk_dependency_provisioner(self):
        parent = (HERE.parent / 'setup-dev-env' / 'action.yml').read_text()
        self.assertNotRegex(parent, r'(?m)^\s+uses: metacraft-labs/'
                            r'metacraft-github-actions/reprobuild-provision@')
        # Consumer siblings remain independent of SDK source selection.
        self.assertIn('    - name: Clone cross-repo siblings from the workspace lock\n', parent)
        self.assertIn('    - name: Provision cross-repo siblings from the committed repro.lock\n', parent)

    def test_windows_preparation_preserves_consumer_and_selected_source(self):
        for collision in (False, True):
            with self.subTest(existing_consumer=collision):
                workspace = self.root / ('collision' if collision else 'empty')
                selected = workspace / '.reprobuild-src'
                (selected / 'apps').mkdir(parents=True)
                entrypoints = selected / 'apps' / 'entrypoints.txt'
                entrypoints.write_bytes(b'selected-sdk\r\n')
                consumer = workspace / 'reprobuild'
                if collision:
                    (consumer / 'apps').mkdir(parents=True)
                    (consumer / 'apps' / 'entrypoints.txt').write_bytes(b'consumer\r\n')
                env = dict(self.env, REPROBUILD_SOURCE_ROOT=str(workspace))
                result = subprocess.run(
                    ['bash', '-c', step_body('Prepare selected reprobuild source (Windows)')],
                    env=env, text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(selected.is_dir())
                self.assertEqual(entrypoints.read_bytes(), b'selected-sdk\n')
                if collision:
                    self.assertEqual((consumer / 'apps' / 'entrypoints.txt').read_bytes(),
                                      b'consumer\r\n')
                else:
                    self.assertFalse(consumer.exists())
        # The real PowerShell constructor must consume the same selected tree.
        build = step_body('Build repro CLI (Windows)')
        self.assertIn('Set-Location "$env:REPROBUILD_SOURCE_ROOT\\.reprobuild-src"', build)
        self.assertNotIn('Set-Location "$env:REPROBUILD_SOURCE_ROOT\\reprobuild"', build)

    def test_requested_release_installs_despite_misleading_ambient_cli(self):
        self.archive()
        ambient = self.root / 'ambient'
        ambient.mkdir()
        sentinel = self.root / 'ambient-was-executed'
        cli = ambient / 'repro'
        cli.write_text(f'#!/bin/sh\ntouch "{sentinel}"\necho "repro 1.2.3"\n')
        cli.chmod(0o755)
        self.env['PATH'] = str(ambient) + os.pathsep + self.env['PATH']
        self.env['GITHUB_ACTION_PATH'] = str(HERE)
        body = step_body('Install prebuilt repro CLI from GitHub Release')
        body = body.replace('${{ github.action_path }}', '${GITHUB_ACTION_PATH}')
        result = subprocess.run(['bash', '-c', body], env=self.env, text=True,
                                capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(sentinel.exists())
        self.assertIn('installed=true', Path(self.env['GITHUB_OUTPUT']).read_text())
        self.assertTrue(self.requests)

    def test_old_already_present_flag_cannot_override_selected_release(self):
        self.env.update(ALREADY_PRESENT='true', RELEASE_INSTALLED='true',
                        RELEASE_BIN_DIR='/selected/package/bin', BUILD_REF='a' * 40)
        result = subprocess.run(['bash', '-c', step_body('Decide install path')],
                                env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = Path(self.env['GITHUB_OUTPUT']).read_text()
        self.assertIn('install-source=release', output)
        self.assertIn('repro-bin-dir=/selected/package/bin', output)
        self.assertNotIn('install-source=path', output)
        self.assertNotIn('steps.probe.outputs', (HERE / 'action.yml').read_text())

    def test_checksum_valid_archive_with_wrong_version_is_hard_failure(self):
        self.archive(reported='9.9.9')
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('requested release v1.2.3', result.stderr)
        self.assertNotIn('REPRO_BIN_DIR=', result.stdout)

    def test_native_crlf_version_record_matches_requested_release(self):
        self.archive(reported='1.2.3\r')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('REPRO_BIN_DIR=', result.stdout)

    def test_relative_symlink_inside_the_package_installs(self):
        # The shape of the darwin non-SIP tools bundle: usr/bin/<tool> links
        # climb with `..` but resolve to bin/<tool> inside the same bundle.
        self.archive(links=[('libexec/tools/bin/tee', '../../../bin/repro'),
                            ('libexec/tools/usr/bin/tee', '../../bin/tee')])
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('REPRO_BIN_DIR=', result.stdout)

    def test_relative_symlink_escaping_the_package_is_refused(self):
        self.archive(links=[('libexec/out', '../../../etc/passwd')])
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('pointing outside the package', result.stderr)
        self.assertFalse(Path(self.env['REPRO_INSTALL_DIR']).exists())

    def test_absolute_symlink_is_refused(self):
        self.archive(links=[('bin/host-sh', '/bin/sh')])
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('pointing outside the package', result.stderr)

    def test_symlink_to_the_parent_of_the_package_is_refused(self):
        self.archive(links=[('up', '..')])
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('pointing outside the package', result.stderr)

    def test_trailing_slash_symlink_escaping_the_package_is_refused(self):
        # `dirname "../"` is `.`: without stripping the slash first, only the
        # link's own directory would be judged.
        for target in ('../', '..//', 'bin/../../'):
            with self.subTest(target=target):
                self.archive(links=[('up', target)])
                result = self.install()
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('pointing outside the package', result.stderr)
        self.archive(links=[('libexec/out', '../../')])
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_trailing_slash_symlink_inside_the_package_installs(self):
        self.archive(links=[('libexec/tools/bindir', '../../bin/')])
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_checksum_mismatch_is_not_source_fallback(self):
        self.archive(corrupt_checksum=True)
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('checksum MISMATCH', result.stderr)
        self.assertFalse(Path(self.env['REPRO_INSTALL_DIR']).exists())

    # ── the release route verifies against the pin's reviewed digest too ───

    def test_a_replaced_archive_of_a_reviewed_release_is_refused(self):
        # The release's archive and SHA256SUMS were replaced together. The
        # pin's reviewed digest refuses it, and require-checksum: false does
        # not lift that: it only governs releases the pin does not review.
        marker = self.root / 'replaced-cli-ran'
        asset, built = self.archive()
        reviewed = hashlib.sha256(built).hexdigest()
        self.archive(marker=marker, reviewed=reviewed)
        for require in ['true', 'false']:
            with self.subTest(require_checksum=require):
                self.env['REPRO_REQUIRE_CHECKSUM'] = require
                result = self.install()
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('not the reviewed archive', result.stderr)
                self.assertNotIn('REPRO_BIN_DIR=', result.stdout)
                self.assertFalse(marker.exists())
                self.assertFalse(Path(self.env['REPRO_INSTALL_DIR']).exists())

    def test_a_release_the_pin_does_not_review_is_not_installed(self):
        # A repro-version override: the pin reviews another release (or a
        # commit's prerelease). Nothing is downloaded; the caller falls back
        # to building the release it resolved.
        self.archive()
        for tag in ['v1.2.4', 'pin-' + 'a' * 40, '']:
            with self.subTest(reviewed_tag=tag):
                self.env['REPRO_REVIEWED_TAG'] = tag
                result = self.install()
                self.assertEqual(result.returncode, 3, result.stderr)
                self.assertIn('no reviewed SHA-256', result.stderr)
                self.assertIn('REPRO_RESOLVED_TAG=v1.2.3', result.stdout)
                self.assertNotIn('REPRO_BIN_DIR=', result.stdout)
        self.assertEqual(self.requests, [])

    def test_require_checksum_false_installs_an_unreviewed_release_against_its_sums(self):
        self.archive()
        self.env.update(REPRO_REVIEWED_TAG='v1.2.4', REPRO_REQUIRE_CHECKSUM='false')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('has no reviewed SHA-256 and require-checksum is false', result.stderr)
        self.assertIn('sha256 verified against SHA256SUMS', result.stderr)
        # ...and still refuses an archive its own SHA256SUMS does not list.
        self.archive(corrupt_checksum=True)
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('checksum MISMATCH', result.stderr)

    def test_a_pin_reviewing_the_release_without_digests_is_refused(self):
        self.archive(reviewed=False)
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('records no SHA-256 for any of its archives', result.stderr)

    def test_a_reviewed_release_without_this_platforms_archive_falls_back(self):
        self.archive(reviewed=False)
        self.env['REPRO_REVIEWED_DIGESTS'] = f'reprobuild-1.2.3-windows-aarch64.zip={"c" * 64}'
        result = self.install()
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn('no reviewed SHA-256 for reprobuild-1.2.3-', result.stderr)

    def test_the_release_step_hands_on_the_pins_reviewed_digests(self):
        step = '\n'.join(step_lines('Install prebuilt repro CLI from GitHub Release'))
        self.assertIn('REPRO_REVIEWED_TAG: ${{ steps.pin.outputs.pin-archives-tag }}', step)
        self.assertIn('REPRO_REVIEWED_DIGESTS: ${{ steps.pin.outputs.pin-archives }}', step)
        self.assertIn('REPRO_REQUIRE_CHECKSUM: ${{ inputs.require-checksum }}', step)
        select = '\n'.join(step_lines('Select the Reprobuild revision'))
        self.assertIn('REPRO_PIN_FILE: ${{ inputs.pin-file }}', select)

    def test_an_unnamed_release_is_refused_not_resolved_as_latest(self):
        self.env.pop('REPRO_VERSION')
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('names no release', result.stderr)
        self.assertNotIn('/releases/latest', self.requests)

    def test_missing_asset_retains_source_fallback_status(self):
        result = self.install()
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertFalse(Path(self.env['REPRO_INSTALL_DIR']).exists())

    def test_windows_on_arm_selects_the_machine_not_the_emulated_bash(self):
        # Git Bash answers `uname -m` with x86_64 on Windows on ARM: it runs
        # emulated. The runner's RUNNER_ARCH names the machine.
        shim = self.root / 'uname-shim'
        shim.mkdir()
        (shim / 'uname').write_text('#!/bin/sh\n'
                                    'case "$1" in -s) echo MINGW64_NT-10.0-26100 ;;'
                                    ' -m) echo x86_64 ;; esac\n')
        (shim / 'uname').chmod(0o755)
        prefix = '/metacraft-labs/reprobuild/releases/download/v1.2.3/'
        for runner_arch, arch in (('ARM64', 'aarch64'), ('X64', 'x86_64'), (None, 'x86_64')):
            with self.subTest(runner_arch=runner_arch):
                env = dict(self.env, PATH=f'{shim}{os.pathsep}{self.env["PATH"]}')
                env.pop('RUNNER_ARCH', None)
                if runner_arch:
                    env['RUNNER_ARCH'] = runner_arch
                self.routes[prefix + 'SHA256SUMS'] = (200, b'')
                # The pin reviews only another platform's archive.
                env['REPRO_REVIEWED_DIGESTS'] = f'reprobuild-1.2.3-linux-x86_64.tar.gz={"c" * 64}'
                self.requests.clear()
                result = subprocess.run([INSTALL_BASH, str(HERE / 'install-release.sh')],
                                        env=env, text=True, capture_output=True, timeout=20)
                self.assertEqual(result.returncode, 3, result.stderr)
                self.assertIn(f'reprobuild-1.2.3-windows-{arch}.zip', result.stdout + result.stderr)

    def test_missing_asset_still_reports_the_resolved_release(self):
        # No asset for this platform (the linux-aarch64 case): the script skips
        # with exit 3 but names the release it resolved, so the source fallback
        # can build that tag instead of a moving branch.
        result = self.install()
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn('REPRO_RESOLVED_TAG=v1.2.3', result.stdout.splitlines())

    def test_installed_release_reports_tag_and_keeps_bin_dir_last(self):
        self.archive()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn('REPRO_RESOLVED_TAG=v1.2.3', lines)
        self.assertTrue(lines[-1].startswith('REPRO_BIN_DIR='), lines)

    def test_source_fallback_builds_the_selected_ref_else_the_resolved_release(self):
        # The selected ref wins, then the release this run resolved. With
        # neither there is nothing to build: no branch default.
        base = dict(RELEASE_INSTALLED='false', RELEASE_BIN_DIR='', REPRO_VERSION='latest')
        cases = (
            ('', 'v0.2.26', "'v0.2.26'"),
            ('a' * 40, 'v0.2.26', "'" + 'a' * 40 + "'"),
        )
        for ref, tag, expected in cases:
            with self.subTest(ref=ref, tag=tag):
                self.env.update(base, BUILD_REF=ref, RESOLVED_TAG=tag)
                result = subprocess.run(['bash', '-c', step_body('Decide install path')],
                                        env=self.env, text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('source build of ' + expected, result.stdout)
        self.env.update(base, BUILD_REF='', RESOLVED_TAG='',
                        GITHUB_OUTPUT=str(self.root / 'refused-output'))
        result = subprocess.run(['bash', '-c', step_body('Decide install path')],
                                env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('no revision was selected to build', result.stdout)
        self.assertFalse(Path(self.env['GITHUB_OUTPUT']).exists())
        clone = step_body('Clone reprobuild source')
        self.assertIn('REF="${BUILD_REF:-${RESOLVED_TAG:-}}"', clone)
        for step in ('Decide install path', 'Clone reprobuild source'):
            self.assertIn('BUILD_REF: ${{ steps.pin.outputs.build-ref }}',
                          '\n'.join(step_lines(step)))

    def test_selected_source_route_stays_source(self):
        # A pinned commit selects no release; the build is the route, not a
        # fallback, so it is a notice and not a warning.
        self.env.update(RELEASE_INSTALLED='', RELEASE_BIN_DIR='', REPRO_VERSION='',
                        BUILD_REF='a' * 40, ORIGIN='pin')
        result = subprocess.run(['bash', '-c', step_body('Decide install path')],
                                env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('install-source=source', Path(self.env['GITHUB_OUTPUT']).read_text())
        self.assertIn('::notice::setup-reprobuild: building repro from source at '
                      + 'a' * 40 + ' (pin)', result.stdout)
        self.assertNotIn('::warning::', result.stdout)

    def test_every_route_reads_the_selection_not_the_raw_inputs(self):
        source = (HERE / 'action.yml').read_text()
        self.assertLess(source.index('    - name: Select the Reprobuild revision\n'),
                        source.index('    - name: Use the caller\'s prebuilt repro package\n'))
        release = '\n'.join(step_lines('Install prebuilt repro CLI from GitHub Release'))
        self.assertIn("if: ${{ steps.pin.outputs.release-version != '' && inputs.repro-package == '' }}", release)
        self.assertIn('REPRO_VERSION: ${{ steps.pin.outputs.release-version }}', release)
        package = '\n'.join(step_lines("Use the caller's prebuilt repro package"))
        self.assertIn('REPRO_BUILD_PIN: ${{ steps.pin.outputs.build-ref }}', package)
        for step in ('Install prebuilt repro CLI from GitHub Release', 'Decide install path',
                      'Clone reprobuild source', "Use the caller's prebuilt repro package"):
            body = '\n'.join(step_lines(step))
            self.assertNotIn('inputs.repro-build-pin', body, step)
            self.assertNotIn('inputs.repro-version', body, step)
        check = '\n'.join(step_lines('Check the installed repro is the selected one'))
        self.assertIn('check-installed-repro.sh', check)
        self.assertGreater(source.index('    - name: Check the installed repro is the selected one'),
                            source.index('    - name: Build repro CLI (Windows)'))

    def test_source_dependency_action_is_guarded_and_ordered(self):
        source = (HERE / 'action.yml').read_text()
        provision = 'Provision selected Reprobuild source dependencies'
        step = '\n'.join(step_lines(provision))
        self.assertIn("      if: ${{ steps.decide.outputs.need-source == 'true' }}", step)
        self.assertRegex(step, r'(?m)^      uses: metacraft-labs/'
                        r'metacraft-github-actions/reprobuild-provision@[0-9a-f]{40}$')
        self.assertLess(source.index('    - name: Clone reprobuild source'), source.index(provision))
        for build in ['Install Nix (Linux/macOS, to build repro)',
                      'Build repro CLI (Linux/macOS)',
                      'Prepare selected reprobuild source (Windows)',
                      'Build repro CLI (Windows)']:
            self.assertLess(source.index(provision), source.index('    - name: ' + build))

    def test_source_dependency_inputs_preserve_canonical_defaults_and_overrides(self):
        source = (HERE / 'action.yml').read_text()
        canonical = (HERE.parent / 'reprobuild-provision' / 'action.yml').read_text()
        step = '\n'.join(step_lines('Provision selected Reprobuild source dependencies'))
        for name in ['consumer-directory', 'workspace-directory', 'gh-token',
                    'sibling-owner', 'runquota-ref', 'io-mon-ref', 'stackable-hooks-pin']:
            self.assertIn('        ' + name + ': ${{ inputs.' + name + ' }}', step)
            pattern = r'^  ' + re.escape(name) + r':\n(.*?)(?=^  [a-z]|^outputs:|^runs:)'
            child_input = re.search(pattern, source, re.MULTILINE | re.DOTALL)
            canonical_input = re.search(pattern, canonical, re.MULTILINE | re.DOTALL)
            self.assertIsNotNone(child_input, name)
            self.assertIsNotNone(canonical_input, name)
            default = r'^    default: (.*)$'
            self.assertEqual(re.search(default, child_input.group(1), re.MULTILINE).group(1),
                            re.search(default, canonical_input.group(1), re.MULTILINE).group(1), name)

    def test_source_dependencies_follow_the_cloned_reprobuild_lock(self):
        # The provisioner reads flake.lock from the checkout the source build
        # clones, so its siblings default to what repro-build-pin locks, not
        # to a mainline that may lack modules that lock's RunQuota has.
        source = (HERE / 'action.yml').read_text()
        step = '\n'.join(step_lines('Provision selected Reprobuild source dependencies'))
        self.assertIn('        reprobuild-source-directory: '
                      '${{ steps.roots.outputs.source-root }}/.reprobuild-src', step)
        clone = '\n'.join(step_lines('Clone reprobuild source'))
        self.assertIn('DEST="${REPROBUILD_SOURCE_ROOT}/.reprobuild-src"', clone)
        self.assertIn('REPROBUILD_SOURCE_ROOT: ${{ steps.roots.outputs.source-root }}', clone)
        for name in ['runquota-ref', 'io-mon-ref', 'stackable-hooks-pin']:
            child_input = re.search(r'^  ' + re.escape(name) + r':\n(.*?)(?=^  [a-z])',
                                    source, re.MULTILINE | re.DOTALL)
            self.assertIn('    default: ""\n', child_input.group(1), name)

    def test_release_decision_disables_source_dependencies(self):
        self.env.update(RELEASE_INSTALLED='true', RELEASE_BIN_DIR='/selected/package/bin',
                        BUILD_REF='a' * 40)
        result = subprocess.run(['bash', '-c', step_body('Decide install path')],
                                env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('need-source=false', Path(self.env['GITHUB_OUTPUT']).read_text().splitlines())

    def test_real_no_asset_fallback_selects_source_dependencies(self):
        self.assertEqual(self.install().returncode, 3)
        self.env.update(RELEASE_INSTALLED='false', RELEASE_BIN_DIR='',
                        BUILD_REF='a' * 40)
        result = subprocess.run(['bash', '-c', step_body('Decide install path')],
                                env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = Path(self.env['GITHUB_OUTPUT']).read_text().splitlines()
        self.assertIn('need-source=true', output)
        self.assertIn('install-source=source', output)
        self.assertIn('FALLING BACK to a source build', result.stdout)

    def run_release_step_with_only_bash(self, stdout, status):
        """Run the release step the way a self-hosted runner does when its PATH
        is a Nix profile without coreutils: only `bash` resolves.

        The installer itself puts the system directories back on its own PATH,
        so its real behaviour is captured first (by the caller) under the
        ambient PATH and replayed here by a stand-in that uses only `printf`.
        The stand-in is the only substitution: the step body is the real one."""
        bash = shutil.which('bash')
        self.assertIsNotNone(bash)
        only_bash = self.root / 'only-bash'
        only_bash.mkdir()
        (only_bash / 'bash').symlink_to(bash)
        replay = self.root / 'replay-action'
        replay.mkdir()
        lines = ' '.join(shlex.quote(line) for line in stdout.splitlines())
        (replay / 'install-release.sh').write_text(
            f"printf '%s\\n' {lines}\nexit {status}\n")
        shutil.copy(HERE / 'export-nix-daemon-bin.sh', replay / 'export-nix-daemon-bin.sh')
        body = step_body('Install prebuilt repro CLI from GitHub Release')
        body = body.replace('${{ github.action_path }}', '${GITHUB_ACTION_PATH}')
        env = dict(self.env, PATH=str(only_bash), GITHUB_ACTION_PATH=str(replay))
        # The runner's own invocation of a `shell: bash` step.
        argv = [bash, '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', body]
        return subprocess.run(argv, env=env, text=True, capture_output=True, timeout=20)

    def test_release_step_parses_the_tag_with_bash_builtins_only(self):
        # mcl-bench-001 (macOS): the step exited 127 on `sed: command not found`
        # right after a verified install, because its PATH had no sed.
        self.archive()
        installed = self.install()
        self.assertEqual(installed.returncode, 0, installed.stderr)
        result = self.run_release_step_with_only_bash(installed.stdout, 0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('command not found', result.stderr)
        output = Path(self.env['GITHUB_OUTPUT']).read_text().splitlines()
        self.assertIn('resolved-tag=v1.2.3', output)
        self.assertIn('installed=true', output)
        bin_dir = str(Path(self.env['REPRO_INSTALL_DIR']) / 'bin')
        self.assertIn('bin-dir=' + bin_dir, output)
        self.assertEqual(Path(self.env['GITHUB_PATH']).read_text().splitlines(), [bin_dir])
        # The helper check and export use bash builtins only, too.
        exported = f'REPROBUILD_NIX_DAEMON_BIN={bin_dir}/reprobuild-nix-daemon'
        self.assertEqual(Path(self.env['GITHUB_ENV']).read_text().splitlines(), [exported])

    def test_release_step_reports_the_tag_without_coreutils_on_fallback(self):
        skipped = self.install()
        self.assertEqual(skipped.returncode, 3, skipped.stderr)
        result = self.run_release_step_with_only_bash(skipped.stdout, 3)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = Path(self.env['GITHUB_OUTPUT']).read_text().splitlines()
        self.assertEqual(output, ['resolved-tag=v1.2.3', 'installed=false'])

    def test_release_step_keeps_the_last_tag_and_rejects_non_tags(self):
        cases = (
            ('REPRO_RESOLVED_TAG=v1.0.0\nnoise\nREPRO_RESOLVED_TAG=v1.2.3\n', 'v1.2.3'),
            ('xREPRO_RESOLVED_TAG=v9.9.9\n', ''),
            ('REPRO_RESOLVED_TAG=dev\n', ''),
            ('REPRO_RESOLVED_TAG=v1.2.3$(id)\n', ''),
            ('', ''),
        )
        for index, (stdout, expected) in enumerate(cases):
            with self.subTest(stdout=stdout):
                self.root = Path(self.temporary.name) / f'case-{index}'
                self.root.mkdir()
                self.env['GITHUB_OUTPUT'] = str(self.root / 'output')
                result = self.run_release_step_with_only_bash(stdout, 3)
                self.assertEqual(result.returncode, 0, result.stderr)
                output = Path(self.env['GITHUB_OUTPUT']).read_text().splitlines()
                self.assertEqual(output, ['resolved-tag=' + expected, 'installed=false'])

    def test_explicit_roots_resolve_with_only_bash_and_git_on_path(self):
        # ci-roots/route.sh runs before any tool provisioning. With explicit
        # roots it locates resolve.sh beside itself, which used `dirname`.
        bash, git = shutil.which('bash'), shutil.which('git')
        self.assertIsNotNone(bash)
        self.assertIsNotNone(git)
        tools = self.root / 'bash-and-git'
        tools.mkdir()
        (tools / 'bash').symlink_to(bash)
        (tools / 'git').symlink_to(git)
        workspace = self.root / 'workspace'
        consumer = workspace / 'consumer'
        consumer.mkdir(parents=True)
        quiet = dict(capture_output=True, text=True, check=True, timeout=10)
        subprocess.run([git, 'init', '-q', str(consumer)], **quiet)
        subprocess.run([git, '-C', str(consumer), '-c', 'user.name=t', '-c', 'user.email=t@t',
                        'commit', '-q', '--allow-empty', '-m', 'init'], **quiet)
        rev_parse = [git, '-C', str(consumer), 'rev-parse', 'HEAD']
        head = subprocess.run(rev_parse, **quiet).stdout.strip()
        workspace = workspace.resolve()
        env = dict(self.env, PATH=str(tools), GITHUB_ACTION_PATH=str(HERE))
        env.update(GITHUB_WORKSPACE=str(workspace), GITHUB_SHA=head)
        env.update(MCL_CONSUMER_DIRECTORY='consumer', MCL_WORKSPACE_DIRECTORY='.')
        body = step_body('Resolve explicit checkout and SDK roots')
        argv = [bash, '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', body]
        result = subprocess.run(argv, env=env, text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = Path(self.env['GITHUB_OUTPUT']).read_text().splitlines()
        # The source root is under RUNNER_TEMP, never in the workspace.
        self.assertEqual(output, ['workspace-directory=' + str(workspace),
                                  'legacy-layout=false',
                                  'source-root=' + self.env['RUNNER_TEMP'] + '/rbsrc'])

    def run_release_step(self, **env):
        self.env.update(env, GITHUB_ACTION_PATH=str(HERE))
        body = step_body('Install prebuilt repro CLI from GitHub Release')
        body = body.replace('${{ github.action_path }}', '${GITHUB_ACTION_PATH}')
        return subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', body], env=self.env,
                              text=True, capture_output=True, timeout=20)

    def written(self, name):
        path = Path(self.env[name])
        return path.read_text().splitlines() if path.exists() else []

    def test_release_step_exports_the_nix_daemon_helper_on_linux_and_macos(self):
        # action.yml promises REPROBUILD_NIX_DAEMON_BIN on Linux and macOS for
        # every route; the release archives of both ship it in bin/.
        for runner_os in ['Linux', 'macOS']:
            with self.subTest(runner_os=runner_os):
                self.archive()
                Path(self.env['GITHUB_ENV']).unlink(missing_ok=True)
                result = self.run_release_step(RUNNER_OS=runner_os)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                # The step installs into its own RUNNER_TEMP directory.
                bin_dir = self.root / 'reprobuild-release' / 'bin'
                helper = bin_dir / 'reprobuild-nix-daemon'
                exported = f'REPROBUILD_NIX_DAEMON_BIN={helper}'
                self.assertEqual(self.written('GITHUB_ENV'), [exported])
                self.assertIn(f'bin-dir={bin_dir}', self.written('GITHUB_OUTPUT'))

    def test_release_step_refuses_an_archive_without_an_executable_helper(self):
        # Missing (every v0.1.x archive), or a directory in its place: a hard
        # error before any output, never a source fallback.
        for helper in [None, 'dir']:
            with self.subTest(helper=helper):
                for name in ['GITHUB_OUTPUT', 'GITHUB_PATH', 'GITHUB_ENV']:
                    Path(self.env[name]).unlink(missing_ok=True)
                self.archive(helper=helper)
                result = self.run_release_step()
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('no executable bin/reprobuild-nix-daemon', result.stdout)
                self.assertIn('Not falling back to a source build', result.stdout)
                for name in ['GITHUB_OUTPUT', 'GITHUB_PATH', 'GITHUB_ENV']:
                    self.assertEqual(self.written(name), [], name)

    def test_release_step_exports_no_helper_on_windows(self):
        # As on Windows' other routes. The Windows zip is not held to the
        # Linux and macOS layout.
        self.archive(helper=None)
        result = self.run_release_step(RUNNER_OS='Windows')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.written('GITHUB_ENV'), [])
        self.assertIn('installed=true', self.written('GITHUB_OUTPUT'))

    def test_release_integrity_error_stops_before_source_selection(self):
        self.archive(corrupt_checksum=True)
        self.env['GITHUB_ACTION_PATH'] = str(HERE)
        body = step_body('Install prebuilt repro CLI from GitHub Release')
        body = body.replace('${{ github.action_path }}', '${GITHUB_ACTION_PATH}')
        result = subprocess.run(['bash', '-c', body], env=self.env, text=True,
                                capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('Not falling back to a source build', result.stdout)
        self.assertFalse(Path(self.env['GITHUB_OUTPUT']).exists())



def gnu_tar():
    """A GNU tar, as Git for Windows ships it at /usr/bin/tar, or None."""
    for candidate in (shutil.which('tar'), shutil.which('gtar'), '/usr/bin/tar', '/bin/tar'):
        if candidate and os.access(candidate, os.X_OK):
            banner = subprocess.run([candidate, '--version'], text=True,
                                    capture_output=True, timeout=10).stdout
            if 'GNU tar' in banner:
                return candidate
    return None


class WindowsZipExtraction(unittest.TestCase):
    r"""A Windows zip must be read by a zip-capable extractor whatever PATH says.

    On windows-2025 image 20261207 Git Bash had no `unzip`, and its bare `tar`
    is Git for Windows' GNU tar, which cannot read a zip: every Windows install
    failed with "This does not look like a tar archive" (pins run 48357367436).
    Windows' own bsdtar is %SYSTEMROOT%\System32\tar.exe, not first on PATH.

    The host's `unzip` and `bsdtar` are hidden in a private user+mount
    namespace: the installer puts /usr/bin and /bin on its own PATH, so leaving
    them off the test's PATH would not hide them. The bsdtar at the simulated SYSTEMROOT is a copy of the host's real
    bsdtar when there is one, else a zipfile-backed stand-in that identifies
    itself as bsdtar the same way."""

    setUp = ReleaseSelection.setUp

    def zip_archive(self):
        name = 'reprobuild-1.2.3-windows-x86_64'
        data = io.BytesIO()
        with zipfile.ZipFile(data, 'w', zipfile.ZIP_DEFLATED) as archive:
            entry = zipfile.ZipInfo(name + '/bin/repro.exe')
            entry.external_attr = 0o100755 << 16
            archive.writestr(entry, '#!/bin/sh\nprintf "%s\\r\\n" "repro 1.2.3"\n')
        payload = data.getvalue()
        asset = name + '.zip'
        prefix = '/metacraft-labs/reprobuild/releases/download/v1.2.3/'
        digest = hashlib.sha256(payload).hexdigest()
        self.routes[prefix + 'SHA256SUMS'] = (200, f'{digest}  {asset}\n'.encode())
        self.routes[prefix + asset] = (200, payload)
        self.env['REPRO_REVIEWED_DIGESTS'] = f'{asset}={digest}'

    def system_root(self, tar):
        """A fake %SYSTEMROOT% whose System32/tar.exe is `tar`: 'bsdtar' for a
        real (or stand-in) bsdtar, otherwise the path of a tar to copy."""
        root = self.root / 'Windows'
        (root / 'System32').mkdir(parents=True, exist_ok=True)
        target = root / 'System32' / 'tar.exe'
        if tar == 'bsdtar':
            real = shutil.which('bsdtar')
            if real:
                shutil.copy(os.path.realpath(real), target)
            else:
                target.write_text(
                    f'#!{os.path.realpath(sys.executable)} -I\n'
                    'import sys, zipfile\n'
                    'a = sys.argv[1:]\n'
                    'if a == ["--version"]:\n'
                    '    print("bsdtar 3.7.4 - libarchive 3.7.4 (zipfile stand-in)"); sys.exit(0)\n'
                    'assert a[0] == "-xf" and a[2] == "-C", a\n'
                    'zipfile.ZipFile(a[1]).extractall(a[3])\n')
        else:
            shutil.copy(os.path.realpath(tar), target)
        target.chmod(0o755)
        return root

    def install_in_git_bash(self, system_root):
        """Run the installer as Git Bash on the new image: MINGW64 `uname`, no
        `unzip`, no `bsdtar`, GNU tar first on PATH."""
        tar = gnu_tar()
        if tar is None:
            self.skipTest('no GNU tar on this host to stand in for Git Bash\'s /usr/bin/tar')
        unshare, mount = shutil.which('unshare'), shutil.which('mount')
        if not unshare or not mount:
            self.skipTest('needs unshare and mount to hide the host\'s unzip/bsdtar')
        work = Path(tempfile.mkdtemp(dir=self.root))
        shim = work / 'git-bash'
        shim.mkdir()
        (shim / 'uname').write_text('#!/bin/sh\n'
                                    'case "$1" in -s) echo MINGW64_NT-10.0-26100 ;;'
                                    ' -m) echo x86_64 ;; esac\n')
        (shim / 'uname').chmod(0o755)
        (shim / 'tar').symlink_to(tar)
        env = dict(self.env, PATH=f'{shim}{os.pathsep}{self.env["PATH"]}')
        for name in ('RUNNER_ARCH', 'SYSTEMROOT', 'SystemRoot', 'WINDIR', 'windir'):
            env.pop(name, None)
        if system_root is not None:
            env['SYSTEMROOT'] = str(system_root)
        # Every directory the installer may search that holds one of them is
        # replaced, inside the namespace, by a farm of links to everything
        # else in it. A file merely masked would not do: Bash's `command -v`
        # still answers with a non-executable file when it finds nothing else.
        hidden = {'unzip', 'bsdtar', 'unzip.exe', 'bsdtar.exe'}
        dirs = env['PATH'].split(os.pathsep) + ['/usr/bin', '/bin', '/usr/sbin', '/sbin']
        swaps = []
        for real in dict.fromkeys(os.path.realpath(d) for d in dirs if d and os.path.isdir(d)):
            names = os.listdir(real)
            if hidden.isdisjoint(names):
                continue
            side = work / f'original-{len(swaps)}'
            farm = work / f'farm-{len(swaps)}'
            side.mkdir()
            farm.mkdir()
            for name in names:
                if name not in hidden:
                    (farm / name).symlink_to(side / name)
            swaps += [real, str(side), str(farm)]
        hide = ('while [ "$1" != -- ]; do '
                f'{shlex.quote(mount)} --bind "$1" "$2" && {shlex.quote(mount)} --bind "$3" "$1" '
                '|| exit 97; shift 3; done; shift; exec "$@"')
        command = [unshare, '--user', '--map-root-user', '--mount', '/bin/sh', '-c', hide, 'sh',
                   *swaps, '--']
        probe = subprocess.run(
            command + [INSTALL_BASH, '-c', 'command -v unzip bsdtar; exit 0'],
            env=env, text=True, capture_output=True, timeout=20)
        if probe.returncode != 0:
            self.skipTest('cannot hide unzip/bsdtar in a user+mount namespace here: '
                          + probe.stderr.strip())
        self.assertEqual(probe.stdout, '', 'unzip/bsdtar still reachable inside the namespace')
        return subprocess.run(command + [INSTALL_BASH, str(HERE / 'install-release.sh')],
                              env=env, text=True, capture_output=True, timeout=30)

    def test_zip_installs_with_the_system_bsdtar_when_git_bash_has_no_unzip(self):
        self.zip_archive()
        result = self.install_in_git_bash(self.system_root('bsdtar'))
        self.assertNotIn('does not look like a tar archive', result.stderr)
        self.assertEqual(result.returncode, 0, result.stderr)
        bin_dir = Path(self.env['REPRO_INSTALL_DIR']) / 'bin'
        self.assertEqual(result.stdout.splitlines()[-1], f'REPRO_BIN_DIR={bin_dir}')
        self.assertTrue((Path(self.env['REPRO_INSTALL_DIR']) / 'bin' / 'repro.exe').is_file())

    def test_zip_without_any_zip_extractor_fails_naming_what_is_missing(self):
        # Negative control: no unzip and no bsdtar anywhere -- not on PATH,
        # and either no SYSTEMROOT or one whose tar.exe is GNU tar. A hard
        # error (1, never the source-fallback 3) that says what was missing,
        # not GNU tar's misleading complaint about the archive.
        for case in ('no SYSTEMROOT', 'GNU tar as System32/tar.exe'):
            with self.subTest(case=case):
                shutil.rmtree(self.root / 'Windows', ignore_errors=True)
                self.zip_archive()
                tar = gnu_tar()
                root = None if case == 'no SYSTEMROOT' or tar is None else self.system_root(tar)
                result = self.install_in_git_bash(root)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('no zip extractor found', result.stderr)
                self.assertIn('unzip', result.stderr)
                self.assertNotIn('does not look like a tar archive', result.stderr)
                self.assertNotIn('REPRO_BIN_DIR=', result.stdout)
                self.assertFalse(Path(self.env['REPRO_INSTALL_DIR']).exists())


if __name__ == '__main__':
    unittest.main()

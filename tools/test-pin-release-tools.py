"""The Linux pin bundle's tools: packaging, the off-Nix check, the manifest merge.

    python3 -I tools/test-pin-release-tools.py

package-linux-pin-release.sh runs reprobuild's own stagers in a fake reprobuild
checkout whose stagers are stubs recording their order, so the sequence (the
one reprobuild's release-pipeline.yml runs for its Linux leg) and the
refusals are checked without a two-hour build. The real build is the
`linux-pin-release-build` job.

check-relocatable-bundle.sh runs against a tree built here from a real C
program and the host's real glibc loader and libc, laid out the way
relocate_release_posix.sh lays out a release (bin/<app> launcher ->
lib/<loader> --library-path lib bin/.<app>.real). The passing tree is the
positive control; each negative control changes one thing the check exists to
catch. Those cases need a C compiler and readelf and are skipped without them
(the hosted test runner has both).

merge-pin-release-sums.py is pure; its cases are exact.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
PACKAGE = HERE / 'package-linux-pin-release.sh'
CHECK = HERE / 'check-relocatable-bundle.sh'
MERGE = HERE / 'merge-pin-release-sums.py'
SCRUB = HERE / 'scrub-bundle-store-references.sh'

A, B, C = 'a' * 64, 'b' * 64, 'c' * 64
WIN = 'reprobuild-1.2.3-windows-x86_64.zip'
LIN = 'reprobuild-1.2.3-linux-x86_64.tar.gz'


def scratch(case):
    path = Path(tempfile.mkdtemp(prefix='pin-release-tools-'))
    case.addCleanup(shutil.rmtree, path, True)
    return path


class MergeSums(unittest.TestCase):
    def merge(self, ours, published=None):
        root = scratch(self)
        (root / 'ours').write_text(ours)
        args = ['python3', '-I', str(MERGE), str(root / 'ours')]
        if published is not None:
            (root / 'published').write_text(published)
        args.append(str(root / 'published'))
        return subprocess.run(args, text=True, capture_output=True, timeout=20)

    def test_the_other_platforms_line_is_kept(self):
        result = self.merge(f'{B}  {LIN}\n', f'{A}  {WIN}\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f'{B}  {LIN}\n{A}  {WIN}\n')

    def test_our_line_replaces_the_published_one_for_the_same_archive(self):
        result = self.merge(f'{C}  {LIN}\n', f'{A}  {WIN}\n{B}  {LIN}\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f'{C}  {LIN}\n{A}  {WIN}\n')
        self.assertIn('replacing the published digest', result.stderr)

    def test_no_published_manifest_is_our_manifest(self):
        result = self.merge(f'{B}  {LIN}\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f'{B}  {LIN}\n')

    def test_a_malformed_line_is_refused_on_either_side(self):
        for ours, published in [(f'{B} *{LIN}\n', ''),
                                (f'{B}  {LIN}\n', f'{A.upper()}  {WIN}\n'),
                                (f'{B}  ../{LIN}\n', ''),
                                (f'{B}  {LIN}\n', 'garbage\n')]:
            with self.subTest(ours=ours, published=published):
                result = self.merge(ours, published)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertEqual(result.stdout, '')
                self.assertIn('is not `<sha256>  <name>`', result.stderr)

    def test_an_empty_or_contradictory_manifest_is_refused(self):
        self.assertEqual(self.merge('').returncode, 1)
        result = self.merge(f'{B}  {LIN}\n', f'{A}  {WIN}\n{C}  {WIN}\n')
        self.assertEqual(result.returncode, 1)
        self.assertIn('twice', result.stderr)


STAGERS = ['scripts/release/stage_release_completions.sh',
            'scripts/release/stage_release_sources.sh',
            'scripts/release/stage_release_runquota.sh',
            'scripts/relocate_release_posix.sh',
            'scripts/release/stage_release_macos_tools.sh']


class Package(unittest.TestCase):
    """The packaging sequence, against stub stagers."""

    def checkout(self, version='1.2.3', completion='repro __complete "$@"'):
        root = scratch(self) / 'reprobuild'
        (root / 'build' / 'bin').mkdir(parents=True)
        (root / 'build' / 'lib').mkdir()
        (root / 'build' / 'bin' / 'repro').write_text('#!/bin/sh\n')
        (root / 'build' / 'bin' / 'repro').chmod(0o755)
        (root / 'build' / 'lib' / 'librepro_monitor_shim.so').write_text('shim')
        (root / 'reprobuild.nimble').write_text(f'version       = "{version}"\n')
        for stager in STAGERS:
            path = root / stager
            path.parent.mkdir(parents=True, exist_ok=True)
            body = f'echo {Path(stager).name} >> "$PWD/order"\n'
            if stager.endswith('completions.sh'):
                body += ('mkdir -p "$1/share/repro/completions"\n'
                          f"printf '%s\\n' '{completion}' > \"$1/share/repro/completions/repro.bash\"\n")
            path.write_text('#!/usr/bin/env bash\nset -eu\n' + body)
        return root

    def run_package(self, root, asset):
        return subprocess.run(['bash', str(PACKAGE), asset], cwd=root, text=True,
                              capture_output=True, timeout=60)

    def test_the_release_legs_sequence_produces_the_named_archive(self):
        root = self.checkout()
        result = self.run_package(root, LIN)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ['reprobuild-1.2.3-linux-x86_64', LIN])
        # release-pipeline.yml, "Package release assets (POSIX)": completions,
        # sources, runquota, relocation, macOS tools, in that order.
        self.assertEqual((root / 'order').read_text().split(), [Path(s).name for s in STAGERS])
        with tarfile.open(root / LIN) as tar:
            names = tar.getnames()
        self.assertIn('reprobuild-1.2.3-linux-x86_64/bin/repro', names)
        self.assertIn('reprobuild-1.2.3-linux-x86_64/lib/librepro_monitor_shim.so', names)
        self.assertIn('reprobuild-1.2.3-linux-x86_64/share/repro/completions/repro.bash', names)

    def test_another_version_than_the_pins_is_refused(self):
        root = self.checkout(version='1.2.4')
        result = self.run_package(root, LIN)
        self.assertEqual(result.returncode, 1)
        self.assertIn('not ' + LIN, result.stderr)
        self.assertFalse((root / 'order').exists())

    def test_an_archive_without_the_completion_script_is_refused(self):
        result = self.run_package(self.checkout(completion=''), LIN)
        self.assertEqual(result.returncode, 1)
        self.assertIn('completions/repro.bash', result.stderr)

    def test_a_failing_stager_stops_the_packaging(self):
        root = self.checkout()
        (root / 'scripts/release/stage_release_sources.sh').write_text('#!/usr/bin/env bash\nexit 7\n')
        result = self.run_package(root, LIN)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((root / LIN).exists())

    def test_it_refuses_outside_a_built_reprobuild_checkout(self):
        root = self.checkout()
        shutil.rmtree(root / 'build')
        self.assertIn('just build', self.run_package(root, LIN).stderr)
        self.assertIn('checkout root', self.run_package(root.parent, LIN).stderr)


PROGRAM = r'''
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  const char *name = strrchr(argv[0], '/') ? strrchr(argv[0], '/') + 1 : argv[0];
  if (argc > 1 && strcmp(argv[1], "--version") == 0) {
#ifdef PROBE_SQLITE
    /* runquotad's sqlite binding: the versioned name first. */
    if (!dlopen("libsqlite3.so.0", RTLD_NOW) && !dlopen("libsqlite3.so", RTLD_NOW)) return 3;
#endif
    printf("%s %s\n", strstr(name, "repro") && !strstr(name, "runquota") ? "repro" : name, VERSION);
    return 0;
  }
  if (argc > 1 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "capabilities") == 0 ||
                    strcmp(argv[1], "hooks") == 0)) {
    puts("usage: repro ...");
    return 0;
  }
  return 2;
}
'''

LAUNCHER = '''#!/bin/sh
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
here=$(CDPATH= cd -- "$here" && pwd)
exec "${here}/../lib/LOADER" --library-path "${here}/../lib" "${here}/.APP.real" "$@"
'''


@unittest.skipUnless(shutil.which('cc') and shutil.which('readelf') and shutil.which('ldd'),
                      'needs cc, readelf and ldd to build a real loader-launched tree')
class RelocatableCheck(unittest.TestCase):
    """check-relocatable-bundle.sh: one passing tree, one fault per control."""

    def compile(self, out, *flags):
        # A Nix cc wrapper adds a store RUNPATH of its own (NIX_LDFLAGS from a
        # nix-shell, and its default rpath), which is the very thing a negative
        # control below adds on purpose; keep it out of the positive tree.
        env = {k: v for k, v in os.environ.items() if not k.startswith('NIX_LDFLAGS')}
        env['NIX_DONT_SET_RPATH'] = '1'
        source = out.parent / 'program.c'
        source.write_text(PROGRAM)
        subprocess.run(['cc', '-DVERSION="1.2.3"', '-o', str(out), str(source), *flags],
                        check=True, env=env, timeout=120)
        source.unlink()

    def tree(self):
        pkg = scratch(self) / 'reprobuild-1.2.3-linux-x86_64'
        (pkg / 'bin').mkdir(parents=True)
        (pkg / 'lib').mkdir()
        probe = pkg / 'probe'
        self.compile(probe)
        interp = subprocess.run(['readelf', '-lW', str(probe)], capture_output=True,
                                text=True, check=True).stdout
        loader = Path(interp.split('Requesting program interpreter: ')[1].split(']')[0])
        shutil.copyfile(loader.resolve(), pkg / 'lib' / loader.name)
        for line in subprocess.run(['ldd', str(probe)], capture_output=True, text=True,
                                    check=True).stdout.splitlines():
            if ' => /' in line:
                lib = Path(line.split(' => ')[1].split(' (')[0])
                if not (pkg / 'lib' / lib.name).exists():
                    shutil.copyfile(lib.resolve(), pkg / 'lib' / lib.name)
        (pkg / 'lib' / loader.name).chmod(0o755)
        probe.unlink()
        for app in ['repro', 'runquotad', 'runquota']:
            self.compile(pkg / 'bin' / f'.{app}.real')
            launcher = pkg / 'bin' / app
            launcher.write_text(LAUNCHER.replace('LOADER', loader.name).replace('APP', app))
            launcher.chmod(0o755)
        for path in pkg.rglob('*'):
            path.chmod(path.stat().st_mode | 0o200)
        self.loader = loader.name
        self.loader_path = str(loader)
        return pkg

    def check(self, pkg, version='1.2.3', **env):
        environment = {k: v for k, v in os.environ.items() if k != 'REQUIRE_NO_NIX_STORE'}
        # A tracing sandbox (Agent Harbor's command trace shim) re-injects its
        # LD_PRELOAD into every process, `env -i` included; name it so the
        # check reports it instead of blaming the tree. Unset on CI.
        environment['CHECK_HOST_PRELOAD'] = os.environ.get('LD_PRELOAD', '')
        environment.update(env)
        return subprocess.run(['bash', str(CHECK), str(pkg), version], text=True,
                              capture_output=True, env=environment, timeout=120)

    def assert_fails(self, result, *needles):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for needle in needles:
            self.assertIn(needle, result.stdout)

    def test_a_relocated_tree_passes(self):
        result = self.check(self.tree())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS', result.stdout)
        self.assertIn('repro --version: repro 1.2.3', result.stdout)
        self.assertIn('3 bin/ launcher(s)', result.stdout)

    def test_it_passes_after_the_tree_moves(self):
        pkg = self.tree()
        moved = scratch(self) / 'elsewhere' / pkg.name
        moved.parent.mkdir()
        shutil.move(str(pkg), str(moved))
        self.assertEqual(self.check(moved).returncode, 0)

    def test_a_launcher_naming_the_store_fails(self):
        pkg = self.tree()
        launcher = pkg / 'bin' / 'repro'
        launcher.write_text(launcher.read_text().replace(
            '#!/bin/sh\n', '#!/bin/sh\nexport PYTHONHOME=/nix/store/x-python\n'))
        self.assert_fails(self.check(pkg), 'bin/repro: launcher names /nix/store')

    def test_a_script_with_a_store_interpreter_fails(self):
        pkg = self.tree()
        (pkg / 'libexec').mkdir()
        script = pkg / 'libexec' / 'helper'
        script.write_text('#!/nix/store/x-python3/bin/python3\nprint(1)\n')
        self.assert_fails(self.check(pkg), 'libexec/helper: interpreter line names the store')

    def test_a_store_runpath_fails(self):
        pkg = self.tree()
        self.compile(pkg / 'bin' / '.runquota.real', '-Wl,-rpath,/nix/store/x-fake/lib')
        self.assert_fails(self.check(pkg), 'bin/.runquota.real: R', '/nix/store/x-fake/lib')

    def test_a_directly_executable_store_interpreter_fails(self):
        pkg = self.tree()
        (pkg / 'libexec').mkdir()
        self.compile(pkg / 'libexec' / 'tool', '-Wl,--dynamic-linker=/nix/store/x-fake/ld.so')
        self.assert_fails(self.check(pkg), 'libexec/tool: PT_INTERP /nix/store/x-fake/ld.so')

    def test_a_library_missing_from_the_bundle_fails(self):
        pkg = self.tree()
        libc = next((pkg / 'lib').glob('libc.so*'))
        libc.unlink()
        self.assert_fails(self.check(pkg), 'libc.so')

    def scrub(self, pkg):
        return subprocess.run(['bash', str(SCRUB), str(pkg)], text=True,
                              capture_output=True, timeout=120)

    @unittest.skipUnless(shutil.which('patchelf'), 'needs patchelf')
    def test_the_scrub_removes_a_store_runpath(self):
        pkg = self.tree()
        self.compile(pkg / 'bin' / '.runquota.real', '-Wl,-rpath,/nix/store/x-fake/lib')
        self.compile(pkg / 'bin' / '.repro.real', '-Wl,--disable-new-dtags,-rpath,/nix/store/y-fake/lib')
        self.assert_fails(self.check(pkg), '/nix/store/x-fake/lib', '/nix/store/y-fake/lib')
        result = self.scrub(pkg)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stderr, r'removed RPATH/RUNPATH from [2-9] ELF image')
        after = self.check(pkg)
        self.assertEqual(after.returncode, 0, after.stdout)

    def test_the_scrub_rewrites_a_store_interpreter_line(self):
        pkg = self.tree()
        (pkg / 'libexec').mkdir()
        script = pkg / 'libexec' / 'helper'
        script.write_text('#!/nix/store/x-bash-5.3/bin/sh -e\necho hi\n')
        script.chmod(0o755)
        self.assert_fails(self.check(pkg), 'libexec/helper: interpreter line names the store')
        result = self.scrub(pkg)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(script.read_text(), '#!/usr/bin/env sh -e\necho hi\n')
        self.assertEqual(script.stat().st_mode & 0o777, 0o755)
        self.assertEqual(self.check(pkg).returncode, 0)

    @unittest.skipUnless(shutil.which('patchelf'), 'needs patchelf')
    def test_the_scrub_leaves_the_loader_alone_and_is_idempotent(self):
        pkg = self.tree()
        loader = (pkg / 'lib' / self.loader).read_bytes()
        self.assertEqual(self.scrub(pkg).returncode, 0)
        before = {p: p.read_bytes() for p in pkg.rglob('*') if p.is_file()}
        again = self.scrub(pkg)
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertIn('removed RPATH/RUNPATH from 0 ELF image(s)', again.stderr)
        self.assertEqual({p: p.read_bytes() for p in pkg.rglob('*') if p.is_file()}, before)
        self.assertEqual((pkg / 'lib' / self.loader).read_bytes(), loader)

    def sqlite_probe_tree(self):
        """runquotad dlopens libsqlite3.so.0, then libsqlite3.so; lib/ holds
        only libsqlite3.so, without a SONAME, as the relocation bundles it."""
        pkg = self.tree()
        source = pkg / 'sqlite.c'
        source.write_text('int sqlite3_libversion_number(void) { return 3; }\n')
        env = {k: v for k, v in os.environ.items() if not k.startswith('NIX_LDFLAGS')}
        env['NIX_DONT_SET_RPATH'] = '1'
        subprocess.run(['cc', '-shared', '-fPIC', '-o', str(pkg / 'lib' / 'libsqlite3.so'), str(source)],
                        check=True, env=env, timeout=120)
        source.unlink()
        self.compile(pkg / 'bin' / '.runquotad.real', '-DPROBE_SQLITE')
        return pkg

    def test_a_dlopen_miss_the_nix_loader_searches_the_store_for_fails(self):
        # Only a Nix glibc loader has store directories built in; a host
        # loader (CI's ubuntu) searches /lib and /usr/lib instead.
        pkg = self.sqlite_probe_tree()
        if not self.loader_path.startswith('/nix/store/'):
            self.skipTest(f'the host loader {self.loader_path} has no store directories built in')
        self.assert_fails(self.check(pkg), 'runquotad: libsqlite3.so.0 missed lib/',
                          'searched its built-in directories under /nix/store')

    def test_the_scrub_bundles_the_name_runquotads_sqlite_binding_asks_for(self):
        pkg = self.sqlite_probe_tree()
        result = self.scrub(pkg)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('added 1 library alias(es)', result.stderr)
        alias = pkg / 'lib' / 'libsqlite3.so.0'
        self.assertTrue(alias.is_symlink())
        self.assertEqual(os.readlink(alias), 'libsqlite3.so')
        after = self.check(pkg)
        self.assertEqual(after.returncode, 0, after.stdout)
        self.assertIn('runquotad --version: ', after.stdout)
        again = self.scrub(pkg)
        self.assertIn('added 0 library alias(es)', again.stderr)

    def test_another_version_fails(self):
        self.assert_fails(self.check(self.tree(), version='1.2.4'), "not 'repro 1.2.4'")

    def test_a_host_store_fails_when_none_is_allowed(self):
        result = self.check(self.tree(), REQUIRE_NO_NIX_STORE='1')
        if Path('/nix/store').exists():
            self.assert_fails(result, 'REQUIRE_NO_NIX_STORE=1')
        else:
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn('this host has no /nix/store', result.stdout)


if __name__ == '__main__':
    unittest.main()

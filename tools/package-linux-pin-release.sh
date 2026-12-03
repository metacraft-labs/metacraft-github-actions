#!/usr/bin/env bash
#
# package-linux-pin-release.sh <expected-asset>
#
# Package a Reprobuild checkout's `build/` (made by `just build` in its Nix dev
# shell, REPROBUILD_BUILD_MODE=release) into the portable Linux release
# archive `reprobuild-<version>-linux-<arch>.tar.gz`, the way Reprobuild's own
# release pipeline packages its Linux leg. The `pins` workflow publishes the
# archive in the prerelease `pin-<commit>` (linux-pin-release-build), and
# setup-reprobuild installs it on a Linux job that no binary cache serves.
#
# Run it from the reprobuild checkout's root, inside that checkout's dev shell
# (`nix develop --command bash .../package-linux-pin-release.sh <asset>`): the
# stagers and the relocation need its patchelf, python3, CLINGO_PREFIX and the
# *_SRC variables, exactly as the release leg runs them under `dev-exec`.
#
# WHAT IS RESTATED AND WHAT IS NOT. Every step that decides the archive's
# content or layout is a script of the pinned commit's own tree, so a commit
# that changes its packaging is packaged its way:
#
#   scripts/release/stage_release_completions.sh  share/repro/completions
#   scripts/release/stage_release_sources.sh      share/repro/{source,src} and
#                                                 the reprobuild-packages catalog
#   scripts/release/stage_release_runquota.sh     bin/runquotad, bin/runquota
#   scripts/relocate_release_posix.sh             the off-Nix relocation: the
#                                                 runtime closure and the glibc
#                                                 loader bundled into lib/,
#                                                 every bin/<app> replaced by a
#                                                 /bin/sh launcher that runs
#                                                 bin/.<app>.real through it
#   scripts/release/stage_release_macos_tools.sh  a no-op on Linux
#
# and one step of this repository's after them,
# tools/scrub-bundle-store-references.sh: it removes the RPATH/RUNPATH and
# store interpreter lines the relocation leaves, so nothing in the tree
# searches /nix/store at run time (the requirement on the pin bundle; the
# script says what the relocation leaves and why it matters).
#
# What is restated here is only their order and the tar step around them: the
# "Package release assets (POSIX)" step of reprobuild
# .github/workflows/release-pipeline.yml, which inlines that sequence rather
# than shipping it as one script (Windows has
# scripts/release/package_windows_release.ps1, which windows-pin-release-build
# calls). When reprobuild grows the POSIX counterpart, call it instead.
#
# Siblings the stagers read, beside the checkout: ../runquota and
# ../nim-shm-lease at the revisions flake.lock (and runquota's flake.lock)
# pin, and ../reprobuild-packages holding the revision repro.lock pins.
#
# Prints two lines on stdout: the package directory name, then the archive
# name. Everything else goes to stderr.
set -euo pipefail

expected="${1:?usage: package-linux-pin-release.sh <expected-asset>}"

fail() { echo "package-linux-pin-release: ERROR: $*" >&2; exit 1; }
here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

[ -f reprobuild.nimble ] && [ -f scripts/relocate_release_posix.sh ] ||
  fail "run from the reprobuild checkout root"
[ "$(uname -s)" = Linux ] || fail "this packages the Linux archive; $(uname -s) is not Linux"
[ -x build/bin/repro ] || fail "build/bin/repro is missing: run 'just build' in the dev shell first"
[ -d build/lib ] || fail "build/lib is missing: run 'just build' in the dev shell first"

# The release pipeline's own derivation of the name (release-pipeline.yml,
# `plan` and "Package release assets (POSIX)").
version="$(grep '^version\s*=' reprobuild.nimble | sed -E 's/version\s*=\s*"([^"]+)"/\1/')"
[[ "${version}" =~ ^[0-9A-Za-z.+-]+$ ]] || fail "reprobuild.nimble declares an implausible version '${version}'"
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  *) fail "unsupported machine $(uname -m)" ;;
esac
pkg_name="reprobuild-${version}-linux-${arch}"
asset="${pkg_name}.tar.gz"
[ "${asset}" = "${expected}" ] ||
  fail "this checkout packages ${asset}, not ${expected} (does reprobuild.nimble declare the pinned version?)"
[ ! -e "${pkg_name}" ] && [ ! -e "${asset}" ] ||
  fail "${pkg_name} or ${asset} already exists here; package from a clean checkout"

mkdir -p "${pkg_name}/bin" "${pkg_name}/lib"
cp -a build/bin/* "${pkg_name}/bin/"
cp -a build/lib/* "${pkg_name}/lib/"

bash scripts/release/stage_release_completions.sh "${pkg_name}" >&2
bash scripts/release/stage_release_sources.sh "${pkg_name}" >&2
bash scripts/release/stage_release_runquota.sh "${pkg_name}" >&2
bash scripts/relocate_release_posix.sh "${pkg_name}" >&2
bash scripts/release/stage_release_macos_tools.sh "${pkg_name}" >&2
# Not part of reprobuild's packaging: the run-time /nix/store references the
# relocation leaves (RPATH/RUNPATH, store shebangs). See the script.
bash "${here}/scrub-bundle-store-references.sh" "${pkg_name}" >&2

tar -czf "${asset}" "${pkg_name}"

# The release leg's own check that the packages' completion script survived
# the stagers (v0.2.30 shipped without it). Read into a variable: an early
# grep exit would kill tar with SIGPIPE.
completion="${pkg_name}/share/repro/completions/repro.bash"
script="$(tar -xzOf "${asset}" "${completion}" 2>/dev/null || true)"
[[ "${script}" == *__complete* ]] || fail "${asset} has no non-empty ${completion}"

printf '%s\n%s\n' "${pkg_name}" "${asset}"

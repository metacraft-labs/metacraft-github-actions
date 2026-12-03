#!/usr/bin/env bash
#
# scrub-bundle-store-references.sh <package-dir>
#
# Remove the run-time /nix/store references reprobuild's Linux relocation
# (scripts/relocate_release_posix.sh) leaves in a packaged tree, so the pin
# bundle meets its requirement: nothing it loads or searches at run time is
# under /nix/store. tools/package-linux-pin-release.sh runs it right after
# the relocation; tools/check-relocatable-bundle.sh is the check.
#
# What the relocation leaves, measured on reprobuild's own v0.2.36 Linux
# release archive (2026-12-02) and on the pin bundle of bfcb795f:
#
#   * DT_RPATH / DT_RUNPATH naming /nix/store (and the build runner's work
#     directory) on every bin/.<app>.real and on most libraries it bundled in
#     lib/. The launchers run each image through the bundled loader with
#     `--library-path lib`, and every dependency is bundled there, so these
#     entries are not what makes the tree work. They still reach the loader:
#     the engine (`bin/.reprobuild.real`) and `bin/.reprobuild-helper.real`
#     carry the old-style DT_RPATH, which glibc searches BEFORE
#     --library-path. On a host that has those store paths (any Nix machine
#     with the same closure) the engine loaded libm and librt from
#     /nix/store and the rest from lib/. Removing the entries leaves
#     --library-path as the only search path, on every host.
#   * A `#!/nix/store/<hash>-<name>/bin/<prog>` interpreter line on scripts
#     copied from the build's Python (ctypes/macholib/fetch_macholib): Nix
#     rewrites shebangs when it builds a package. It becomes
#     `#!/usr/bin/env <prog>`, the form the script had before Nix patched it,
#     with any arguments kept.
#   * A library bundled under one name and asked for under another. The
#     bundled loader is Nix's glibc ld.so, whose compiled-in system
#     directories are its own store path, so a dlopen that misses lib/ is
#     looked for under /nix/store next. runquotad's sqlite binding asks for
#     libsqlite3.so.0 before libsqlite3.so, and the relocation bundles only
#     libsqlite3.so (the name the engine's DT_NEEDED gives it; the library
#     has no SONAME). lib/libsqlite3.so.0 becomes a relative symlink to it,
#     so the first name resolves in lib/ to the very file the second would
#     have (one inode: the loader maps it once). check-relocatable-bundle.sh
#     refuses any such probe for the programs it runs.
#
# What it does not touch: the bundled glibc loader (patchelf corrupts it;
# relocate_release_posix.sh says so too), and PT_INTERP. A loader-launched
# bin/.<app>.real is never handed to the kernel (its launcher names the
# bundled loader), so its interpreter is not consulted; leaving the build's
# value makes a stray direct exec fail loudly rather than run against the
# host's glibc. check-relocatable-bundle.sh reports those, and refuses a
# store PT_INTERP on anything that could be exec'd directly.
#
# This belongs in reprobuild's relocate_release_posix.sh, which owns the
# layout; until a pinned reprobuild does it, the pin bundle does it here.
# It is idempotent.
#
# Needs: patchelf, readelf, od, find, sed, ln.
set -euo pipefail

pkg="${1:?usage: scrub-bundle-store-references.sh <package-dir>}"
[ -d "${pkg}/bin" ] && [ -d "${pkg}/lib" ] || { echo "scrub: ${pkg} has no bin/ and lib/" >&2; exit 1; }
command -v readelf >/dev/null 2>&1 || { echo "scrub: readelf is not on PATH" >&2; exit 1; }

is_elf() { [ "$(LC_ALL=C od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')" = 7f454c46 ]; }

rpaths=0
shebangs=0
while IFS= read -r -d '' file; do
  case "${file##*/}" in
    ld-linux*.so*) continue ;;
  esac
  if is_elf "${file}"; then
    if readelf -dW "${file}" 2>/dev/null | grep -qE '\((RPATH|RUNPATH)\)'; then
      command -v patchelf >/dev/null 2>&1 || { echo "scrub: patchelf is not on PATH (needed for ${file})" >&2; exit 1; }
      chmod u+w "${file}"
      patchelf --remove-rpath "${file}"
      rpaths=$((rpaths + 1))
    fi
    continue
  fi
  [ "$(LC_ALL=C head -c 2 "${file}" 2>/dev/null)" = '#!' ] || continue
  line="$(LC_ALL=C head -n 1 "${file}")"
  case "${line}" in
    '#!/nix/store/'*)
      # `#!/nix/store/<hash>-<name>/bin/<prog>[ args]` -> `#!/usr/bin/env <prog>[ args]`
      interpreter="${line#\#!}"
      interpreter="${interpreter%% *}"
      args=""
      [ "${line#\#!"${interpreter}"}" != "" ] && args="${line#\#!"${interpreter}"}"
      chmod u+w "${file}"
      rewritten="$(mktemp "${file}.XXXXXX")"
      { printf '#!/usr/bin/env %s%s\n' "${interpreter##*/}" "${args}"; tail -n +2 "${file}"; } > "${rewritten}"
      # Into the same inode, keeping the file's mode.
      cat "${rewritten}" > "${file}"
      rm -f "${rewritten}"
      shebangs=$((shebangs + 1))
      ;;
  esac
done < <(find "${pkg}" -type f -print0)

# `<name asked for>:<bundled file>`, both in lib/.
alias_table=(libsqlite3.so.0:libsqlite3.so)
aliases=0
for alias in "${alias_table[@]}"; do
  name="${alias%%:*}" file="${alias##*:}"
  if [ -f "${pkg}/lib/${file}" ] && [ ! -e "${pkg}/lib/${name}" ] && [ ! -L "${pkg}/lib/${name}" ]; then
    ln -s "${file}" "${pkg}/lib/${name}"
    aliases=$((aliases + 1))
  fi
done

echo "scrub: removed RPATH/RUNPATH from ${rpaths} ELF image(s); rewrote ${shebangs} store interpreter line(s); added ${aliases} library alias(es)" >&2

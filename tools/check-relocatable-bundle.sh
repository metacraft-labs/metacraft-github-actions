#!/usr/bin/env bash
#
# check-relocatable-bundle.sh <package-dir> <expected-version>
#
# Require that an unpacked Linux Reprobuild bundle (the pin prerelease's
# `reprobuild-<version>-linux-<arch>.tar.gz`, packaged by
# tools/package-linux-pin-release.sh) runs without /nix/store: nothing it
# starts or loads at run time, and no search path it sets, names a store
# path.
#
# What runs at run time, and so what is checked:
#
#   1. Every `#!` script in the tree: its interpreter line. The bin/<app>
#      launchers relocate_release_posix.sh writes are /bin/sh scripts; they
#      must not mention /nix/store anywhere.
#   2. Every ELF: PT_INTERP and DT_RPATH / DT_RUNPATH (readelf). An ELF that
#      a launcher runs through the bundled loader (`bin/.<app>.real`) never has
#      its PT_INTERP consulted -- the loader is named on the command line -- so
#      a store path there is REPORTED, not refused; its RPATH/RUNPATH is
#      searched by that loader and must not name a store path. Any other ELF
#      the kernel could exec directly must not have a store interpreter.
#   3. Every library the bundled loader resolves for every ELF
#      (`lib/<loader> --library-path lib --list <elf>`): inside the tree.
#   4. The CLI itself, with the environment scrubbed (`env -i`,
#      PATH=/usr/bin:/bin, a scratch HOME): `repro --version` reports
#      <expected-version>, `repro --help`, `repro capabilities` and
#      `repro hooks protocol --require=2` succeed,
#      `runquotad --version` and `runquota --version` run, and under
#      LD_DEBUG=libs every object `repro`, `reprobuild` (the engine) and
#      `runquotad` load for --version is inside the tree and no search path
#      the tree sets (RPATH/RUNPATH, --library-path) names the store. The
#      bundled loader is Nix's glibc ld.so, whose compiled-in system
#      directories ARE a store path: after a miss in lib/ it probes them,
#      and on a Nix host holding that glibc it could load from there. So a
#      miss is refused too, naming the library (a name some program asks for
#      that the bundle lacks; scrub-bundle-store-references.sh adds the one
#      runquotad's sqlite binding asks for).
#
# Store paths that are only bytes inside a file (a compiled-in string, a
# Python stdlib comment) are counted and listed, not refused: they are not
# started, loaded or searched by the checks above.
#
# CHECK_HOST_PRELOAD (colon- or space-separated paths) names objects the HOST
# injects into every process despite `env -i` (a tracing sandbox's LD_PRELOAD
# that survives exec), reported instead of refused, like /etc/ld.so.preload.
# CI never sets it.
#
# REQUIRE_NO_NIX_STORE=1 additionally requires that this host has no
# /nix/store at all, so nothing above can be satisfied by the host (the
# pins workflow's hosted check job sets it). Without it, the run is
# reported as weaker.
#
# Needs: bash, readelf (binutils), grep, find, od. Exit 0 when every check
# passes, 1 otherwise, 64 on bad usage.
set -uo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <package-dir> <expected-version>" >&2
  exit 64
fi
pkg="$(cd -- "$1" && pwd)" || { echo "check-relocatable-bundle: no directory $1" >&2; exit 64; }
version="$2"
store=/nix/store

failures=0
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
ok() { echo "ok    $*"; }
note() { echo "note  $*"; }

command -v readelf >/dev/null 2>&1 || { echo "check-relocatable-bundle: readelf is not on PATH" >&2; exit 64; }

if [ -e "$store" ]; then
  if [ "${REQUIRE_NO_NIX_STORE:-0}" = 1 ]; then
    fail "this host has $store, and REQUIRE_NO_NIX_STORE=1"
  else
    note "this host has $store: a missing bundled file could be masked by it (set REQUIRE_NO_NIX_STORE=1 on a host without one)"
  fi
else
  ok "this host has no $store"
fi

is_elf() { [ "$(LC_ALL=C od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')" = 7f454c46 ]; }
rel() { printf '%s' "${1#"$pkg"/}"; }

[ -d "$pkg/bin" ] && [ -d "$pkg/lib" ] || { fail "$pkg has no bin/ and lib/"; echo "$failures failure(s)"; exit 1; }

loaders=("$pkg"/lib/ld-linux*.so*)
if [ "${#loaders[@]}" -ne 1 ] || [ ! -f "${loaders[0]}" ]; then
  fail "lib/ holds no single bundled glibc loader (found: ${loaders[*]})"
  echo "$failures failure(s)"
  exit 1
fi
loader="${loaders[0]}"
ok "bundled loader $(rel "$loader")"

# ── 1. scripts and launchers ────────────────────────────────────────────────
scripts=0
launched=()
while IFS= read -r -d '' file; do
  head="$(LC_ALL=C head -c 2 "$file" 2>/dev/null)"
  [ "$head" = '#!' ] || continue
  scripts=$((scripts + 1))
  shebang="$(LC_ALL=C head -n 1 "$file")"
  case "$shebang" in
    *"$store"*) fail "$(rel "$file"): interpreter line names the store: $shebang" ;;
  esac
  case "$file" in
    "$pkg"/bin/*)
      # Its commands, not its comments (the relocation's launcher says in a
      # comment that it does not depend on the store).
      if LC_ALL=C grep -v '^[[:space:]]*#' "$file" | LC_ALL=C grep -q "$store"; then
        fail "$(rel "$file"): launcher names $store: $(LC_ALL=C grep -v '^[[:space:]]*#' "$file" | LC_ALL=C grep -m1 "$store")"
      fi
      # A launcher of the relocation's shape: exec the bundled loader on .<app>.real.
      base="${file##*/}"
      if [ -f "$pkg/bin/.${base}.real" ] &&
        LC_ALL=C grep -qF -- "--library-path" "$file" &&
        LC_ALL=C grep -qF -- ".${base}.real" "$file" &&
        LC_ALL=C grep -qF -- "/lib/${loader##*/}" "$file"; then
        launched+=("$pkg/bin/.${base}.real")
      fi
      ;;
  esac
done < <(find "$pkg" -type f -print0)
ok "$scripts script(s) checked for store interpreters; ${#launched[@]} bin/ launcher(s) run their .real through the bundled loader"

is_launched() {
  local l
  for l in "${launched[@]}"; do [ "$l" = "$1" ] && return 0; done
  return 1
}

# ── 2 and 3. ELF headers and the bundled loader's resolution ────────────────
elfs=0
inert_interp=0
while IFS= read -r -d '' file; do
  is_elf "$file" || continue
  [ "$file" = "$loader" ] && continue
  elfs=$((elfs + 1))
  name="$(rel "$file")"
  interp="$(readelf -lW "$file" 2>/dev/null | sed -n 's/.*Requesting program interpreter: \(.*\)]$/\1/p')"
  if [ -n "$interp" ]; then
    case "$interp" in
      "$store"/*)
        if is_launched "$file"; then
          inert_interp=$((inert_interp + 1))
        elif [[ "$file" == "$pkg"/lib/* ]]; then
          # A library the loader maps (glibc's libc.so.6 carries an
          # interpreter so it can print its version when run); lib/ holds
          # nothing the launchers or the engine exec.
          inert_interp=$((inert_interp + 1))
        else
          fail "$name: PT_INTERP $interp, and no launcher runs it through the bundled loader"
        fi
        ;;
    esac
  fi
  paths="$(readelf -dW "$file" 2>/dev/null | sed -n 's/.*(\(RPATH\|RUNPATH\)).*\[\(.*\)\]$/\1 \2/p')"
  case "$paths" in
    *"$store"*) fail "$name: $(tr '\n' ' ' <<< "$paths")" ;;
  esac
  # Only what the bundled loader itself would map: an ELF it cannot list
  # (not dynamically linked, or a static object) prints nothing usable.
  if listing="$("$loader" --library-path "$pkg/lib" --list "$file" 2>/dev/null)"; then
    while IFS= read -r line; do
      case "$line" in
        *" => "*)
          target="${line#* => }"
          target="${target% (0x*}"
          case "$target" in
            "not found") fail "$name: ${line%% =>*} is not found in the bundle" ;;
            "$pkg"/*) ;;
            *) fail "$name: ${line%% =>*} resolves outside the bundle, to $target" ;;
          esac
          ;;
      esac
    done <<< "$listing"
  fi
done < <(find "$pkg" -type f -print0)
ok "$elfs ELF image(s): no store RPATH/RUNPATH, no store interpreter the kernel could use, every library resolved inside the bundle (unless FAIL above)"
[ "$inert_interp" -eq 0 ] ||
  note "$inert_interp image(s) keep a build-time store PT_INTERP that is never consulted: loader-launched bin/.<app>.real (the launcher names the bundled loader) or libraries in lib/"

# ── 4. the CLI with a scrubbed environment ──────────────────────────────────
scratch="$(mktemp -d "${TMPDIR:-/tmp}/check-relocatable-bundle.XXXXXX")"
trap 'chmod -R u+w "$scratch" 2>/dev/null; rm -rf "$scratch"' EXIT
scrubbed() { env -i PATH=/usr/bin:/bin HOME="$scratch/home" TMPDIR="$scratch" LANG=C.UTF-8 "$@"; }
mkdir -p "$scratch/home"

if out="$(scrubbed "$pkg/bin/repro" --version 2>&1)" && [ "$out" = "repro $version" ]; then
  ok "repro --version: $out"
else
  fail "repro --version printed '$out', not 'repro $version'"
fi
# `hooks protocol --require=2` is what every managed git hook asks the repro
# it resolves before dispatching (README: the post-commit hook's contract
# probe).
for args in --help capabilities 'hooks protocol --require=2'; do
  # shellcheck disable=SC2086 # split into words on purpose
  if scrubbed "$pkg/bin/repro" $args > "$scratch/out" 2>&1; then
    ok "repro $args ($(wc -l < "$scratch/out") lines)"
  else
    fail "repro $args failed: $(tail -n 5 "$scratch/out")"
  fi
done
for app in runquotad runquota; do
  if out="$(scrubbed "$pkg/bin/$app" --version 2>&1)"; then
    ok "$app --version: $out"
  else
    fail "$app --version failed: $out"
  fi
done
# The command each launcher execs, run directly: tracing the launcher would
# also trace the host's /bin/sh, whose own search is not the bundle's. The
# thin client, the engine (the one image that carried an old-style DT_RPATH,
# which glibc searches before --library-path) and the lease daemon.
for app in repro reprobuild runquotad; do
  real="$pkg/bin/.$app.real"
  if [ ! -f "$real" ]; then
    [ "$app" = repro ] && fail "bin/.repro.real is missing: bin/repro is not a relocated launcher"
    continue
  fi
  rm -f "$scratch"/ld.*
  scrubbed LD_DEBUG=libs LD_DEBUG_OUTPUT="$scratch/ld" \
    "$loader" --library-path "$pkg/lib" "$real" --version > /dev/null 2>&1
  traces=("$scratch"/ld.*)
  if [ ! -f "${traces[0]}" ]; then
    fail "LD_DEBUG=libs wrote no trace for $app --version"
    continue
  fi
  # A search path the bundle configures (an image's RPATH/RUNPATH, or
  # --library-path) must not name the store.
  if LC_ALL=C grep -h 'search path=' "${traces[@]}" | LC_ALL=C grep -v '(system search path)' |
    LC_ALL=C grep "$store" > "$scratch/ld-store"; then
    fail "the loader searched $store for $app --version: $(head -n 2 "$scratch/ld-store" | tr '\n' ' ')"
    continue
  fi
  # Every object it loaded (`calling init: <path>`) is the bundle's, unless
  # the HOST forces it in (/etc/ld.so.preload), which is reported, not the
  # bundle's doing.
  LC_ALL=C sed -n 's/.*calling init: //p' "${traces[@]}" | sort -u > "$scratch/ld-loaded"
  outside="$(LC_ALL=C grep -v -e "^$pkg/" -e '^$' "$scratch/ld-loaded" || true)"
  preloaded="$(cat /etc/ld.so.preload 2>/dev/null || true)"
  [ -z "${CHECK_HOST_PRELOAD:-}" ] || preloaded="$preloaded"$'\n'"$(sed 's/[: ]/\n/g' <<< "$CHECK_HOST_PRELOAD")"
  bad=""
  while IFS= read -r object; do
    [ -n "$object" ] || continue
    if [ -n "$preloaded" ] && LC_ALL=C grep -qxF "$object" <<< "$preloaded"; then
      note "$app: the host preloads $object (/etc/ld.so.preload or CHECK_HOST_PRELOAD), not the bundle"
    else
      bad="$bad $object"
    fi
  done <<< "$outside"
  if [ -n "$bad" ]; then
    fail "$app --version loaded objects from outside the bundle:$bad"
    continue
  fi
  # After a miss in lib/, Nix's glibc loader falls back to its compiled-in
  # system directories, which are its own store path. Name the misses.
  if LC_ALL=C grep -h '(system search path)' "${traces[@]}" | LC_ALL=C grep -q "$store"; then
    missed="$(LC_ALL=C awk '/find library=/ { lib = $0; sub(/.*find library=/, "", lib); sub(/ .*/, "", lib) }
      /\(system search path\)/ && /\/nix\/store/ { print lib }' "${traces[@]}" | sort -u | tr '\n' ' ')"
    fail "$app: ${missed}missed lib/, so the bundled (Nix) loader searched its built-in directories under $store for it"
    continue
  fi
  ok "$app --version: $(wc -l < "$scratch/ld-loaded") object(s) loaded, all from the bundle; no configured search path names $store"
done

# ── informational: store paths as bytes ─────────────────────────────────────
mentions="$(LC_ALL=C grep -rlaF "$store/" "$pkg" 2>/dev/null | wc -l)"
note "$mentions file(s) contain the bytes '$store/' (compiled-in strings, sources, Python stdlib); none of them is an interpreter, search path or launcher checked above"

if [ "$failures" -eq 0 ]; then
  echo "PASS  $pkg runs without $store"
  exit 0
fi
echo "$failures failure(s)"
exit 1

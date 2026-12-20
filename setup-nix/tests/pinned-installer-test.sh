#!/usr/bin/env bash
# Contract suite for ../pinned-installer.sh and the action steps that hand
# its binary to nix-installer-action.
#
# The installer runs as root, so the binary it runs must be the release
# ../nix-installer.pin names, byte for byte: a download that hashes
# otherwise is deleted and fails the step before anything can run it. Real
# script, real curl over file://, a fixture release; the real pin's shape and
# the action's wiring are checked as text. Bash 3.2 and a BSD userland are
# enough, as on the macOS runners.
#
# This file is kept byte-identical in metacraft-labs/devops-modules
# (.github/setup-nix/tests) and metacraft-labs/metacraft-github-actions
# (setup-nix/tests).
#
# Run: bash <setup-nix directory>/tests/pinned-installer-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../pinned-installer.sh"
action="$here/../action.yml"
real_pin="$here/../nix-installer.pin"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*"
  fails=$((fails + 1))
}

sha256() { # the tools the script tries, in its order
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    openssl dgst -sha256 -r "$1" | cut -d' ' -f1
  fi
}

# A fixture release: two systems' binaries of v9.9.9.
mkdir -p "$work/release/v9.9.9"
printf 'installer for x86_64-linux\n' >"$work/release/v9.9.9/nix-installer-x86_64-linux"
printf 'installer for aarch64-darwin\n' >"$work/release/v9.9.9/nix-installer-aarch64-darwin"
good_linux="$(sha256 "$work/release/v9.9.9/nix-installer-x86_64-linux")"
good_darwin="$(sha256 "$work/release/v9.9.9/nix-installer-aarch64-darwin")"
write_pin() { # <file> <lines...>
  local file="$1"
  shift
  printf '%s\n' "# fixture" "$@" >"$file"
}
write_pin "$work/good.pin" "version v9.9.9" "x86_64-linux $good_linux" "aarch64-darwin $good_darwin"

# fetch <name> [VAR=value...]: runs the script in a fresh RUNNER_TEMP;
# sets c (the case directory), rc and out (its GITHUB_OUTPUT).
n=0
fetch() {
  n=$((n + 1))
  c="$work/case-$n"
  mkdir -p "$c/temp"
  out="$c/output"
  : >"$out"
  env -i PATH="$PATH" RUNNER_TEMP="$c/temp" GITHUB_OUTPUT="$out" \
    SETUP_NIX_INSTALLER_PIN="$work/good.pin" SETUP_NIX_INSTALLER_SYSTEM=x86_64-linux \
    SETUP_NIX_INSTALLER_BASE_URL="file://$work/release" SETUP_NIX_INSTALLER_ATTEMPTS=2 \
    SETUP_NIX_INSTALLER_DELAY=0 "$@" bash "${INSTALLER_SCRIPT:-$script}" fetch >"$c/log" 2>&1
  rc=$?
}
refused() { # <name>: the last fetch failed, said why, and left nothing
  if [ "$rc" -ne 0 ] && ! grep -q '^path=' "$out" && [ -z "$(ls -A "$c/temp")" ] &&
    grep -q '^::error::setup-nix: ' "$c/log"; then
    pass "$1"
  else
    fail "$1 (exit $rc, left: $(ls -A "$c/temp"), log: $(tr '\n' ' ' <"$c/log"))"
  fi
}

echo "== a binary that matches the pin is handed over =="
fetch
path="$(sed -n 's/^path=//p' "$out")"
if [ "$rc" -eq 0 ] && [ -n "$path" ] && cmp -s "$path" "$work/release/v9.9.9/nix-installer-x86_64-linux"; then
  pass "the verified binary's path is the step output"
else
  fail "the verified binary's path is the step output (exit $rc, log: $(tr '\n' ' ' <"$c/log"))"
fi
uuid_re='^nix-installer-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
dir="${path%/nix-installer}"
[[ ${dir#"$c/temp/"} =~ $uuid_re ]] && [ "$(dirname "$dir")" = "$c/temp" ] &&
  pass "it lies in RUNNER_TEMP/nix-installer-<uuid>/nix-installer, the action's own layout" ||
  fail "it lies in RUNNER_TEMP/nix-installer-<uuid>/nix-installer, the action's own layout ($path)"
[ "$(ls -A "$dir")" = nix-installer ] && pass "no partial download is left beside it" ||
  fail "no partial download is left beside it ($(ls -A "$dir"))"
grep -qx 'version=v9.9.9' "$out" && pass "the version is a step output" || fail "the version is a step output"
fetch SETUP_NIX_INSTALLER_SYSTEM=aarch64-darwin
[ "$rc" -eq 0 ] && cmp -s "$(sed -n 's/^path=//p' "$out")" "$work/release/v9.9.9/nix-installer-aarch64-darwin" &&
  pass "each system gets its own binary" || fail "each system gets its own binary"

echo "== anything else is refused before it can run =="
write_pin "$work/wrong.pin" "version v9.9.9" "x86_64-linux $good_darwin"
fetch SETUP_NIX_INSTALLER_PIN="$work/wrong.pin"
refused "a binary whose SHA-256 is not the pinned one is deleted and fails the step"
grep -q "hashes to $good_linux, but the pin says $good_darwin for x86_64-linux; refusing to run it" "$c/log" &&
  pass "the refusal names both digests" || fail "the refusal names both digests"
fetch SETUP_NIX_INSTALLER_SYSTEM=aarch64-linux
refused "a system the pin does not name is refused"
fetch SETUP_NIX_INSTALLER_BASE_URL="file://$work/nowhere"
refused "a download that fails is refused after its retries"
grep -q 'Attempt 2 of 2' "$c/log" && pass "the download is retried" || fail "the download is retried"
write_pin "$work/noversion.pin" "x86_64-linux $good_linux"
fetch SETUP_NIX_INSTALLER_PIN="$work/noversion.pin"
refused "a pin without a version is refused"
write_pin "$work/twoversions.pin" "version v9.9.9" "version v9.9.8" "x86_64-linux $good_linux"
fetch SETUP_NIX_INSTALLER_PIN="$work/twoversions.pin"
refused "a pin with two versions is refused"
write_pin "$work/twice.pin" "version v9.9.9" "x86_64-linux $good_linux" "x86_64-linux $good_darwin"
fetch SETUP_NIX_INSTALLER_PIN="$work/twice.pin"
refused "a system pinned twice is refused"
write_pin "$work/short.pin" "version v9.9.9" "x86_64-linux ${good_linux:0:40}"
fetch SETUP_NIX_INSTALLER_PIN="$work/short.pin"
refused "a digest that is not 64 hex digits is refused"
write_pin "$work/upper.pin" "version v9.9.9" "x86_64-linux $(printf '%s' "$good_linux" | tr 'a-f' 'A-F')"
fetch SETUP_NIX_INSTALLER_PIN="$work/upper.pin"
refused "an upper-case digest is refused"
write_pin "$work/extra.pin" "version v9.9.9" "x86_64-linux $good_linux trailing"
fetch SETUP_NIX_INSTALLER_PIN="$work/extra.pin"
refused "text after a digest is refused"
fetch SETUP_NIX_INSTALLER_PIN="$work/missing.pin"
refused "a missing pin is refused"

echo "== the real pin =="
for system in x86_64-linux aarch64-linux aarch64-darwin; do
  line="$(env -i PATH="$PATH" SETUP_NIX_INSTALLER_PIN="$real_pin" SETUP_NIX_INSTALLER_SYSTEM="$system" \
    bash "$script" describe 2>&1)"
  re="^v[0-9]+\.[0-9]+\.[0-9]+ $system [0-9a-f]{64} https://github\.com/DeterminateSystems/nix-installer/releases/download/v[0-9.]+/nix-installer-$system$"
  [[ $line =~ $re ]] && pass "the real pin names a binary for $system" ||
    fail "the real pin names a binary for $system ($line)"
done

echo "== action.yml runs the verified binary in both install steps =="
fetch_at="$(grep -n 'pinned-installer.sh" fetch' "$action" | head -1 | cut -d: -f1)"
install_at="$(grep -n '^      uses: DeterminateSystems/nix-installer-action@' "$action" | head -1 | cut -d: -f1)"
[ -n "$fetch_at" ] && [ -n "$install_at" ] && [ "$fetch_at" -lt "$install_at" ] &&
  pass "the binary is downloaded before the first install" ||
  fail "the binary is downloaded before the first install"
step="$(awk '/^    - name: Download the pinned nix-installer$/ { s = 1; print; next } s && /^    - name: / { s = 0 } s { print }' "$action")"
# The first step that runs the installer: the step holding its first uses:.
install="$(awk '
  /^    - name: / { if (hit) { print block; exit } block = $0; next }
  { block = block "\n" $0 }
  /^      uses: DeterminateSystems\/nix-installer-action@/ { hit = 1 }
  END { if (hit) print block }' "$action")"
step_if="$(grep '^      if: ' <<<"$step" | head -1)"
install_if="$(grep '^      if: ' <<<"$install" | head -1)"
grep -qx '      id: pinned-installer' <<<"$step" &&
  [ -n "$step_if" ] && [ "$step_if" = "$install_if" ] &&
  grep -qxF '        SETUP_NIX_INSTALLER_PIN: ${{ github.action_path }}/nix-installer.pin' <<<"$step" &&
  pass "the download step is pinned-installer, runs exactly when the install does, reads nix-installer.pin" ||
  fail "the download step is pinned-installer, runs exactly when the install does, reads nix-installer.pin ($step_if | $install_if)"
[ "$(grep -c '^      uses: DeterminateSystems/nix-installer-action@' "$action")" -eq 2 ] &&
  [ "$(grep -cxF '        source-binary: ${{ steps.pinned-installer.outputs.path }}' "$action")" -eq 2 ] &&
  pass "the install and its retry both run it (source-binary)" ||
  fail "the install and its retry both run it (source-binary)"
grep -q '^      uses: DeterminateSystems/nix-installer-action@[0-9a-f]\{40\}$' "$action" &&
  pass "the installer action itself is pinned to a commit" ||
  fail "the installer action itself is pinned to a commit"

echo "== negative controls: each guard removed must fail its case =="
# mutant <name> <from> <to> [<before>]: writes $work/m-<name>.sh, the script
# with its first line <from> (the first right after a line <before>, when
# given) replaced by <to>. Line by line, not ${text//from/to}: Bash 3.2 keeps
# the quotes of a quoted replacement there.
mutant() {
  local line prev="" done=0
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$done" -eq 0 ] && [ "$line" = "$2" ] && { [ "$#" -lt 4 ] || [ "$prev" = "$4" ]; }; then
      printf '%s\n' "$3"
      done=1
    else
      printf '%s\n' "$line"
    fi
    prev="$line"
  done <"$script" >"$work/m-$1.sh"
  if [ "$done" -eq 0 ]; then
    fail "mutant $1: the guarded line is in pinned-installer.sh"
    return 1
  fi
}
if mutant compare '    if [ "$got" != "$sha256" ]; then' '    if false; then'; then
  INSTALLER_SCRIPT="$work/m-compare.sh" fetch SETUP_NIX_INSTALLER_PIN="$work/wrong.pin"
  [ "$rc" -eq 0 ] && pass "negative control: a fetch that skips the comparison hands over the wrong binary" ||
    fail "negative control: a fetch that skips the comparison hands over the wrong binary"
fi
if mutant keep '      rm -rf "$dir"' '      :' '    if [ "$got" != "$sha256" ]; then'; then
  INSTALLER_SCRIPT="$work/m-keep.sh" fetch SETUP_NIX_INSTALLER_PIN="$work/wrong.pin"
  [ -n "$(ls -A "$c/temp")" ] && pass "negative control: a refused binary left on disk is seen" ||
    fail "negative control: a refused binary left on disk is seen"
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "pinned-installer: $fails contract(s) broken" >&2
  exit 1
fi
echo "pinned-installer: all contracts hold"

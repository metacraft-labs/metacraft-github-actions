#!/usr/bin/env bash
# Contract test for ../remove-installer-download.sh.
#
# No mocks: the real script runs against a scratch RUNNER_TEMP laid out the
# way DeterminateSystems/nix-installer-action v22 leaves it (a cache-served
# `nix-installer-<uuid>/nix-installer`, or a downloaded `nix-installer-<uuid>`
# file plus the directory holding its cache copy), with the binary at the
# action's mode 0110, beside the action's daemon directory, which must stay. A positive control first shows that such a file cannot
# be read by its owner, which is what failed rsync; each negative control runs
# a mutant of the script with one line changed and requires its case to fail.
#
# The read and the unremovable-entry cases rely on file modes, which root
# ignores; run as root, they are reported as skipped, not passed.
#
# The real installer's layout is checked end to end in test.yml, after the
# job's real `Install Nix`.
#
# Run:  bash setup-nix/tests/remove-installer-download-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../remove-installer-download.sh"
action="$here/../action.yml"
work="$(mktemp -d)"
trap 'chmod -R u+rwx "$work" 2>/dev/null; rm -rf "$work"' EXIT

fails=0
pass() { echo "ok   - $*"; }
fail() { echo "FAIL - $*"; fails=$((fails + 1)); }
skip() { echo "skip - $*"; }
root=false
[ "$(id -u)" -eq 0 ] && root=true

uuid1=f6a97d53-e901-4fb6-8c28-cbd169eac1c5
uuid2=0b5e2a3c-1d4f-4a6b-9c8d-7e6f5a4b3c2d
uuid3=9d3c1b2a-4e5f-4a6b-8c7d-0e1f2a3b4c5d
uuid4=27c8e1f0-6a5b-4c3d-9e8f-1a2b3c4d5e6f

# A scratch RUNNER_TEMP. Arguments say which shapes it holds.
#   cached   nix-installer-<uuid1>/nix-installer, mode 0110
#   download nix-installer-<uuid1> file at mode 0110, and the cache copy
#            nix-installer-<uuid2>/nix-installer at mode 0755
#   missdir  nix-installer-<uuid4>, empty: a cache miss
#   daemon   nix-installer-<uuid3>/daemon.pid and daemon.log: the daemon
#            directory of a runner without systemd, which the post step reads
#   others   entries the script must leave alone
layout() {
  local temp shape
  temp="$(mktemp -d "$work/runner-temp.XXXXXX")"
  for shape in "$@"; do
    case "$shape" in
    cached)
      mkdir "$temp/nix-installer-$uuid1"
      printf 'ELF stand-in\n' >"$temp/nix-installer-$uuid1/nix-installer"
      chmod 0110 "$temp/nix-installer-$uuid1/nix-installer"
      ;;
    download)
      printf 'ELF stand-in\n' >"$temp/nix-installer-$uuid1"
      chmod 0110 "$temp/nix-installer-$uuid1"
      mkdir "$temp/nix-installer-$uuid2"
      printf 'ELF stand-in\n' >"$temp/nix-installer-$uuid2/nix-installer"
      chmod 0755 "$temp/nix-installer-$uuid2/nix-installer"
      ;;
    missdir)
      mkdir "$temp/nix-installer-$uuid4"
      ;;
    daemon)
      mkdir "$temp/nix-installer-$uuid3"
      printf '4242' >"$temp/nix-installer-$uuid3/daemon.pid"
      printf 'log\n' >"$temp/nix-installer-$uuid3/daemon.log"
      ;;
    others)
      mkdir -p "$temp/mcl-job-credentials.abc123" "$temp/nix-installer-notes" "$temp/other"
      printf 'x\n' >"$temp/nix-installer-$uuid1.bak"
      printf 'x\n' >"$temp/nix-installer"
      printf 'x\n' >"$temp/other/nix-installer-$uuid2"
      ;;
    esac
  done
  echo "$temp"
}

# run <script> <RUNNER_TEMP or -> -> sets RC, OUT
run() {
  if [ "$2" = - ]; then
    OUT="$(env -u RUNNER_TEMP bash "$1" 2>&1)"
  else
    OUT="$(RUNNER_TEMP="$2" bash "$1" 2>&1)"
  fi
  RC=$?
}

mutate() { # mutate <from-line> <to-line> -> path of a mutated copy
  local from="$1" to="$2" dst found=0 line
  dst="$(mktemp "$work/mutant.XXXXXX")"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$from" ]; then
      printf '%s\n' "$to"; found=1
    else
      printf '%s\n' "$line"
    fi
  done <"$script" >"$dst"
  if [ "$found" -ne 1 ]; then
    echo "ABORT: mutate could not find the line to replace:" >&2
    echo "  $from" >&2
    exit 2
  fi
  echo "$dst"
}

only_others_left() { # the entries `others` made, and nothing else
  local temp="$1"
  [ "$(cd "$temp" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' ')" = \
    "./mcl-job-credentials.abc123 ./nix-installer ./nix-installer-$uuid1.bak ./nix-installer-notes ./other ./other/nix-installer-$uuid2 " ]
}

case_cached() {
  local temp; temp="$(layout cached missdir others)"
  run "$1" "$temp"
  [ "$RC" -eq 0 ] && only_others_left "$temp"
}
case_daemon() { # the binary goes; the daemon directory and its files stay
  local temp; temp="$(layout cached daemon)"
  run "$1" "$temp"
  [ "$RC" -eq 0 ] &&
    [ "$(cd "$temp" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' ')" = \
      "./nix-installer-$uuid3 ./nix-installer-$uuid3/daemon.log ./nix-installer-$uuid3/daemon.pid " ] &&
    [ "$(cat "$temp/nix-installer-$uuid3/daemon.pid")" = 4242 ]
}
case_download() {
  local temp; temp="$(layout download others)"
  run "$1" "$temp"
  [ "$RC" -eq 0 ] && only_others_left "$temp"
}
case_none() {
  local temp; temp="$(layout others)"
  run "$1" "$temp"
  [ "$RC" -eq 0 ] && only_others_left "$temp" && [[ $OUT == *"no installer download"* ]]
}
case_unremovable() { # a binary in a directory the runner user cannot write
  local temp; temp="$(layout cached)"
  chmod 0500 "$temp/nix-installer-$uuid1"
  run "$1" "$temp"
  chmod 0700 "$temp/nix-installer-$uuid1" 2>/dev/null
  [ "$RC" -eq 1 ] && [[ $OUT == *"::error::"*"nix-installer-$uuid1/nix-installer"* ]]
}
case_no_runner_temp() {
  run "$1" -
  [ "$RC" -ne 0 ] && [[ $OUT == *RUNNER_TEMP* ]]
}
# pinned-installer.sh leaves the binary it verified where the action keeps its
# own copy, nix-installer-<uuid>/nix-installer, and the action chmods it to
# 0110 when it runs it: the `cached` shape, made by the real script from a
# fixture release.
case_pinned() {
  local temp release binary digest path
  temp="$(mktemp -d "$work/runner-temp.XXXXXX")"
  release="$(mktemp -d "$work/release.XXXXXX")"
  binary="$release/v0.0.1/nix-installer-x86_64-linux"
  mkdir "$release/v0.0.1"
  printf 'ELF stand-in\n' >"$binary"
  digest="$( (sha256sum "$binary" 2>/dev/null || shasum -a 256 "$binary") | cut -d' ' -f1)"
  printf '%s\n' "version v0.0.1" "x86_64-linux $digest" >"$release/pin"
  : >"$release/output"
  if ! env -i PATH="$PATH" RUNNER_TEMP="$temp" GITHUB_OUTPUT="$release/output" \
    SETUP_NIX_INSTALLER_PIN="$release/pin" SETUP_NIX_INSTALLER_SYSTEM=x86_64-linux \
    SETUP_NIX_INSTALLER_BASE_URL="file://$release" SETUP_NIX_INSTALLER_ATTEMPTS=1 \
    bash "$here/../pinned-installer.sh" fetch >"$release/log" 2>&1; then
    OUT="pinned-installer.sh fetch failed: $(cat "$release/log")"
    return 1
  fi
  path="$(sed -n 's/^path=//p' "$release/output")"
  if [ ! -f "$path" ]; then
    OUT="pinned-installer.sh fetch named no binary: $(cat "$release/output")"
    return 1
  fi
  chmod 0110 "$path"
  run "$1" "$temp"
  [ "$RC" -eq 0 ] && [ -z "$(ls -A "$temp")" ]
}

check() { # check <case> <description>
  if "$1" "$script"; then pass "$2"; else fail "$2"; printf '%s\n' "$OUT" | sed 's/^/    | /'; fi
}
control() { # control <case> <description> <from> <to>
  local m; m="$(mutate "$3" "$4")" || exit 2
  if "$1" "$m"; then
    fail "negative control: $2 — the case still passes with that line changed"
  else
    pass "negative control: $2"
  fi
}

# Positive control: the fixture reproduces the defect. The runner user cannot
# read the binary the action leaves behind.
if $root; then
  skip "positive control: a mode-0110 file is unreadable to its owner (running as root)"
else
  temp="$(layout cached)"
  if cat "$temp/nix-installer-$uuid1/nix-installer" >/dev/null 2>&1; then
    fail "positive control: a mode-0110 file is unreadable to its owner"
  else
    pass "positive control: a mode-0110 file is unreadable to its owner"
  fi
fi

check case_cached "cache-served installer directory removed, nothing else touched"
check case_download "downloaded installer file and its cache copy removed, nothing else touched"
check case_daemon "the daemon directory keeps daemon.pid and daemon.log for the post step"
check case_none "no installer download: succeeds, touches nothing, says so"
if $root; then
  skip "an entry that cannot be removed fails the step, naming it (running as root)"
else
  check case_unremovable "an entry that cannot be removed fails the step, naming it"
fi
check case_no_runner_temp "no RUNNER_TEMP: fails naming it"
check case_pinned "the binary pinned-installer.sh verified is removed with its directory"

# The step runs after both install attempts, whenever setup-nix installed.
step="$(awk '/^    - name: Remove the installer download$/{f=1; print; next} f && /^    - name: /{exit} f' "$action")"
order="$(grep -nE '^    - name: (Install Nix \(second attempt\)|Remove the installer download|Configure Nix authentication)$' "$action" | cut -d: -f2- | tr '\n' '|')"
if [[ $step == *"if: steps.nix_check.outputs.preinstalled != 'true'"* ]] &&
  [[ $step == *'remove-installer-download.sh'* ]] &&
  [ "$order" = "    - name: Install Nix (second attempt)|    - name: Remove the installer download|    - name: Configure Nix authentication|" ]; then
  pass "action.yml removes the download after the second install attempt, before Nix authentication is configured"
else
  fail "action.yml removes the download after the second install attempt, before Nix authentication is configured"
  printf '%s\n%s\n' "$step" "$order" | sed 's/^/    | /'
fi

control case_cached "removing the binary" \
  '  if rm -f -- "$path" && [ ! -e "$path" ] && [ ! -L "$path" ]; then' \
  '  if true; then'
control case_pinned "removing the binary pinned-installer.sh verified" \
  '  if rm -f -- "$path" && [ ! -e "$path" ] && [ ! -L "$path" ]; then' \
  '  if true; then'
control case_cached "removing the directory the binary leaves empty" \
  '    rmdir -- "$entry" 2>/dev/null || true' \
  '    :'
control case_daemon "keeping a directory that still holds something" \
  '    rmdir -- "$entry" 2>/dev/null || true' \
  '    rm -rf -- "$entry"'
control case_cached "matching only the action's own names" \
  '  [[ $name =~ $uuid_name ]] || continue' \
  '  :'
if ! $root; then
  control case_unremovable "failing when a binary is left behind" \
    '  exit 1' \
    '  exit 0'
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "$fails failure(s)"
  exit 1
fi
echo "all remove-installer-download cases and controls passed"

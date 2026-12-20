#!/usr/bin/env bash
# Contract suite for ../attic.sh, the Attic client setup-nix runs to upload.
#
# What is held:
#   * nothing under $HOME: no attic configuration, before or after, and the
#     server `ci` earlier versions left there is removed (scrub-home);
#   * attic sees its configuration in a 0700 directory under RUNNER_TEMP,
#     and that directory is gone when attic.sh returns, so no file that names
#     the push token outlives the step;
#   * the token is in no process's arguments and not in attic's environment,
#     and attic still receives it (through its token-file);
#   * attic is the attic-client of the fleet nixpkgs pins/nix.json locks,
#     built with accept-flake-config off, never `nixpkgs#attic-client`.
#
# How: PATH holds only logging shims, one per external command attic.sh runs,
# each recording its arguments and then running the real command; `nix` is a
# stand-in that records its arguments and answers with a store path whose
# bin/attic is a stand-in that reads its configuration and token-file the way
# attic-client does (once, at start-up) and records its arguments,
# environment and what it read. A command attic.sh runs with no shim fails,
# so a new one cannot slip past the argument log.
#
# Negative controls: each guard is removed from a copy of attic.sh, one at a
# time, and the case that holds it must then fail.
#
# The netrc half (the pull token only) is held by ../nix-netrc-test.sh and
# refresh-build-auth/job-credentials-test.cjs, which run the real step body.
#
# Run:  bash setup-nix/tests/attic-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../attic.sh"
action="$here/../action.yml"
real_pin="$here/../../pins/nix.json"
work="$(mktemp -d)"
cleanup() {
  local pidfile
  for pidfile in "$work"/case-*/temp/attic-watch-store.pid; do
    [ -f "$pidfile" ] && kill "$(<"$pidfile")" 2>/dev/null
  done
  rm -rf "$work"
}
trap cleanup EXIT

fails=0
pass() { echo "ok   - $*"; }
fail() { echo "FAIL - $*"; fails=$((fails + 1)); }

TOKEN="attic-push-fixture-$$-not-a-credential"
BASH_BIN="$(command -v bash)"
LOCKED_REF="$(grep -oE 'github:NixOS/nixpkgs/[0-9a-f]{40}\?narHash=sha256-[A-Za-z0-9+/]{43}=' "$real_pin" | head -n 1)"
[ -n "$LOCKED_REF" ] || {
  echo "FAIL - pins/nix.json names a locked fleet nixpkgs"
  exit 1
}

# --- the shims, the stand-in nix and the stand-in attic ---------------------
# A shim runs its command through the PATH this suite started with, so the
# command is whatever this machine runs for that name.
shims="$work/shims"
mkdir -p "$shims"
for cmd in dirname mktemp chmod mkdir mkfifo rm mv sleep nohup ls; do
  command -v "$cmd" >/dev/null || {
    echo "FAIL - $cmd is on this machine's PATH"
    exit 1
  }
  printf '#!%s\n{ printf %%q "%s"; printf " %%q" "$@"; printf "\\n"; } >>"$ARGV_LOG"\nPATH=%q exec %q "$@"\n' \
    "$BASH_BIN" "$cmd" "$PATH" "$cmd" >"$shims/$cmd"
  chmod +x "$shims/$cmd"
done
store="$work/store/0000-attic-client"
mkdir -p "$store/bin"
printf '#!%s\n{ printf nix; printf " %%q" "$@"; printf "\\n"; } >>"$ARGV_LOG"\n{ printf nix; printf " %%q" "$@"; printf "\\n"; } >>"$NIX_LOG"\necho %q\n' \
  "$BASH_BIN" "$store" >"$shims/nix"
chmod +x "$shims/nix"
cat >"$store/bin/attic" <<EOF
#!$BASH_BIN
log="\$FAKE_ATTIC_LOG"
{ printf attic; printf ' %q' "\$@"; printf '\n'; } >>"\$ARGV_LOG"
{
  printf 'argv:'; printf ' %q' "\$@"; printf '\n'
  printf 'xdg: %s\n' "\${XDG_CONFIG_HOME-<unset>}"
  for v in \$(compgen -e); do printf 'env: %s=%s\n' "\$v" "\${!v}"; done
} >>"\$log"
[ -n "\${FAKE_ATTIC_EXIT_EARLY:-}" ] && exit 7
cfg="\${XDG_CONFIG_HOME:-\$HOME/.config}/attic/config.toml"
printf 'dir: %s\n' "\$(ls -ld "\${cfg%/attic/config.toml}")" >>"\$log"
conf=""
IFS= read -r -d '' conf <"\$cfg" || :
re='token-file = "([^"]*)"'
if [[ \$conf =~ \$re ]]; then
  tok=""
  IFS= read -r -d '' tok <"\${BASH_REMATCH[1]}" || :
  printf 'token: %s\n' "\$tok" >>"\$log"
fi
case "\${1:-}" in
watch-store) sleep 30 ;;
push) exit "\${FAKE_ATTIC_STATUS:-0}" ;;
esac
EOF
chmod +x "$store/bin/attic"

# run_case <name> <script> <mode> [args...]; env: the case's extras via CASE_ENV
n=0
run_case() {
  local name="$1" scr="$2"
  shift 2
  n=$((n + 1))
  c="$work/case-$n"
  mkdir -p "$c/home" "$c/temp"
  : >"$c/argv.log"
  : >"$c/nix.log"
  : >"$c/attic.log"
  : >"$c/github-env"
  env -i PATH="$shims" HOME="$c/home" RUNNER_TEMP="$c/temp" GITHUB_ENV="$c/github-env" \
    ARGV_LOG="$c/argv.log" NIX_LOG="$c/nix.log" FAKE_ATTIC_LOG="$c/attic.log" \
    SETUP_NIX_NIX_PIN="${CASE_PIN:-$real_pin}" RUNNER_OS="${CASE_OS:-Linux}" \
    ATTIC_TOKEN="$TOKEN" ATTIC_CACHE=ci-cache ATTIC_ENDPOINT=https://cache.example.com/ \
    ${CASE_ENV:-} \
    "$BASH_BIN" "$scr" "$@" >"$c/out" 2>&1
  rc=$?
  # A watcher has had time to read its token once attic.sh returned, but
  # give the stand-in a moment to write what it read.
  sleep 0.3
  echo "  [$name] exit $rc"
}

# Each check is a function of the last case; returns non-zero on a breach.
token_never_in_argv() { ! grep -qF -- "$TOKEN" "$c/argv.log"; }
token_not_in_attic_env() { ! grep -E '^env: ' "$c/attic.log" | grep -qF -- "$TOKEN"; }
attic_got_token() { grep -qxF "token: $TOKEN" "$c/attic.log"; }
config_dir_private() {
  grep -qE "^xdg: $c/temp/mcl-attic\.[A-Za-z0-9]+$" "$c/attic.log" &&
    grep -qE '^dir: drwx------ ' "$c/attic.log"
}
nothing_left() {
  [ ! -e "$c/home/.config/attic" ] &&
    [ -z "$(ls -A "$c/home")" ] &&
    ! ls -d "$c/temp"/mcl-attic.* >/dev/null 2>&1 &&
    ! grep -rqF -- "$TOKEN" "$c/home" "$c/temp"
}
pinned_attic() {
  local want
  want="nix --extra-experimental-features nix-command\\ flakes build --no-link --print-out-paths --option accept-flake-config false $(printf %q "$LOCKED_REF#attic-client")"
  [ "$(cat "$c/nix.log")" = "$want" ] && ! grep -qE 'nixpkgs#|--accept-flake-config' "$c/argv.log"
}

check() { # <description> <check function>...
  local d="$1" f ok=true
  shift
  for f in "$@"; do "$f" || ok=false; done
  if $ok; then pass "$d"; else
    fail "$d"
    sed 's/^/      /' "$c/out" "$c/attic.log" 2>/dev/null | head -n 20
  fi
}

echo "== watch (Linux): the watcher gets the token, nothing is left =="
run_case watch "$script" watch
[ "$rc" -eq 0 ] && pass "watch exits 0" || fail "watch exits 0"
check "attic reads the token from its token-file" attic_got_token
check "the token is in no process's arguments" token_never_in_argv
check "the token is not in attic's environment" token_not_in_attic_env
check "attic's configuration directory is a 0700 directory under RUNNER_TEMP" config_dir_private
check "nothing under HOME, no configuration left under RUNNER_TEMP, the token nowhere on disk" nothing_left
check "attic is attic-client of the pinned nixpkgs, accept-flake-config off" pinned_attic
grep -q -- '--jobs 1 ci-cache' "$c/attic.log" && pass "watch-store runs for the cache" || fail "watch-store runs for the cache"
[ -s "$c/temp/attic-watch-store.pid" ] && pass "the watcher's pid is recorded" || fail "the watcher's pid is recorded"
grep -qxF "MCL_ATTIC_SH=$(cd "$here/.." && pwd)/attic.sh" "$c/github-env" && grep -qxF 'MCL_ATTIC_CACHE=ci-cache' "$c/github-env" &&
  grep -qxF 'MCL_ATTIC_ENDPOINT=https://cache.example.com/' "$c/github-env" && ! grep -qF -- "$TOKEN" "$c/github-env" &&
  pass "later steps learn where to push, not the token" || fail "later steps learn where to push, not the token"

echo "== watch (macOS): nothing starts and nothing is stored =="
CASE_OS=macOS run_case watch-macos "$script" watch
[ "$rc" -eq 0 ] && [ ! -s "$c/attic.log" ] && [ ! -s "$c/nix.log" ] && pass "no watcher on macOS" || fail "no watcher on macOS"
check "macOS: nothing under HOME or RUNNER_TEMP" nothing_left
grep -q 'MCL_ATTIC_SH' "$c/out" && pass "macOS: the notice says how to push" || fail "macOS: the notice says how to push"

echo "== push: one upload, attic's status, nothing left =="
CASE_ENV="FAKE_ATTIC_STATUS=3" run_case push "$script" push /nix/store/0000-a /nix/store/0000-b
[ "$rc" -eq 3 ] && pass "push exits with attic's status" || fail "push exits with attic's status (got $rc)"
grep -qF 'argv: push ci-cache /nix/store/0000-a /nix/store/0000-b' "$c/attic.log" && pass "push names the cache and the paths" || fail "push names the cache and the paths"
check "push: attic reads the token" attic_got_token
check "push: the token is in no process's arguments" token_never_in_argv
check "push: the token is not in attic's environment" token_not_in_attic_env
check "push: the configuration directory is private" config_dir_private
check "push: nothing left" nothing_left
CASE_ENV="MCL_ATTIC_CACHE=from-env" run_case push-default "$script" push /nix/store/0000-a
grep -qF 'argv: push ci-cache' "$c/attic.log" && pass "ATTIC_CACHE wins over MCL_ATTIC_CACHE" || fail "ATTIC_CACHE wins over MCL_ATTIC_CACHE"

echo "== an attic that exits before it reads its token fails the step, bounded =="
start=$SECONDS
CASE_ENV="FAKE_ATTIC_EXIT_EARLY=1" run_case early "$script" watch
[ "$rc" -ne 0 ] && [ $((SECONDS - start)) -lt 30 ] && pass "watch fails, without waiting out the bound" || fail "watch fails, without waiting out the bound"
check "early exit: nothing left" nothing_left
CASE_ENV="FAKE_ATTIC_EXIT_EARLY=1" run_case early-push "$script" push /nix/store/0000-a
[ "$rc" -ne 0 ] && pass "push fails" || fail "push fails"

echo "== the pin must be locked =="
printf '{"fleet": {"nixpkgs": "github:NixOS/nixpkgs/nixos-unstable"}}\n' >"$work/unlocked.json"
CASE_PIN="$work/unlocked.json" run_case unlocked "$script" resolve
[ "$rc" -ne 0 ] && [ ! -s "$c/nix.log" ] && pass "an unlocked fleet nixpkgs is refused before nix runs" || fail "an unlocked fleet nixpkgs is refused before nix runs"
run_case resolve "$script" resolve
[ "$rc" -eq 0 ] && grep -qxF "$store/bin/attic" "$c/out" && pass "resolve prints the pinned attic" || fail "resolve prints the pinned attic"
check "resolve: attic-client of the pinned nixpkgs" pinned_attic

echo "== scrub-home: the server earlier versions left under HOME =="
scrub_run() { # <config> [script]: scrub-home on a fresh HOME; sets c, cfg, rc
  n=$((n + 1))
  c="$work/case-$n"
  mkdir -p "$c/home/.config/attic" "$c/temp"
  cfg="$c/home/.config/attic/config.toml"
  printf '%s' "$1" >"$cfg"
  : >"$c/argv.log"
  env -i PATH="$shims" HOME="$c/home" RUNNER_TEMP="$c/temp" ARGV_LOG="$c/argv.log" \
    "$BASH_BIN" "${2:-$script}" scrub-home >"$c/out" 2>&1
  rc=$?
}
scrub() { # <name> <config> <expected or DELETED>
  local name="$1" want="$3"
  scrub_run "$2"
  if [ "$want" = DELETED ]; then
    [ "$rc" -eq 0 ] && [ ! -e "$cfg" ] && pass "$name" || fail "$name"
  else
    [ "$rc" -eq 0 ] && [ "$(cat "$cfg")" = "$want" ] && pass "$name" || fail "$name"
  fi
}
old_login=$'default-server = "ci"\n\n[servers.ci]\nendpoint = "https://cache.example.com/"\ntoken = "'"$TOKEN"$'"\n'
scrub "the login an earlier setup-nix wrote is deleted" "$old_login" DELETED
scrub "another server is kept, ci removed" \
  $'default-server = "ci"\n\n[servers.ci]\nendpoint = "https://cache.example.com/"\ntoken = "'"$TOKEN"$'"\n\n[servers.mine]\nendpoint = "https://other.example/"\n' \
  $'\n[servers.mine]\nendpoint = "https://other.example/"'
scrub "a configuration without ci is left alone" \
  $'[servers.mine]\nendpoint = "https://other.example/"\n' $'[servers.mine]\nendpoint = "https://other.example/"'

echo "== action.yml runs attic.sh, and nothing of the old login is left =="
attic_step="$(awk '/^    - name: Start Attic watch-store$/ { s = 1; print; next } s && /^    - name: / { s = 0 } s { print }' "$action")"
grep -qF 'bash "${{ github.action_path }}/attic.sh" watch' <<<"$attic_step" && pass "the Attic step runs attic.sh watch" || fail "the Attic step runs attic.sh watch"
grep -qF 'SETUP_NIX_NIX_PIN: ${{ github.action_path }}/../pins/nix.json' <<<"$attic_step" && pass "the Attic step reads the fleet pin" || fail "the Attic step reads the fleet pin"
scrub_step="$(awk '/^    - name: Remove the Attic login earlier versions left in HOME$/ { s = 1; print; next } s && /^    - name: / { s = 0 } s { print }' "$action")"
grep -qF 'attic.sh" scrub-home' <<<"$scrub_step" && ! grep -q '^      if:' <<<"$scrub_step" && pass "every run scrubs HOME" || fail "every run scrubs HOME"
if grep -vE '^[[:space:]]*#' "$action" | grep -qE 'attic login|nixpkgs#attic-client|--accept-flake-config'; then
  fail "action.yml no longer logs in, resolves nixpkgs# or accepts flake config"
else
  pass "action.yml no longer logs in, resolves nixpkgs# or accepts flake config"
fi

echo "== negative controls: each guard removed must fail its case =="
mutant() { # <name> <from> <to>: writes $work/m-<name>.sh
  local text
  IFS= read -r -d '' text <"$script" || :
  case "$text" in *"$2"*) ;; *)
    fail "mutant $1: the guarded line is in attic.sh"
    return 1
    ;;
  esac
  printf '%s' "${text//"$2"/"$3"}" >"$work/m-$1.sh"
}
expect_breach() { # <description> <mutant> <mode> <check function>
  local d="$1" m="$2" mode="$3" f="$4"
  run_case "mutant $m" "$work/m-$m.sh" "$mode" /nix/store/0000-a
  if "$f"; then fail "negative control: $d"; else pass "negative control: $d"; fi
}
mutant argv "(printf '%s' \"\$token\" >\"\$fifo\") &" "(\"\$attic\" --token \"\$token\" >/dev/null 2>&1; printf '%s' \"\$token\" >\"\$fifo\") &" &&
  expect_breach "the token as an argument is seen" argv watch token_never_in_argv
mutant env 'unset ATTIC_TOKEN ATTIC_PULL_TOKEN' ':' &&
  expect_breach "the token left in attic's environment is seen" env watch token_not_in_attic_env
mutant left '  rm -rf "$attic_dir"
  trap - EXIT' '  trap - EXIT' &&
  expect_breach "a configuration directory left behind is seen" left push nothing_left
mutant home 'root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"' 'root="$HOME"' &&
  expect_breach "a configuration under HOME is seen" home watch config_dir_private
mutant registry '"$ref#attic-client"' 'nixpkgs#attic-client' &&
  expect_breach "attic from the flake registry is seen" registry watch pinned_attic
mutant flakeconf '--option accept-flake-config false' '--accept-flake-config' &&
  expect_breach "accepting flake configuration is seen" flakeconf watch pinned_attic
if mutant scrub '  $had_ci || return 0' '  return 0'; then
  scrub_run "$old_login" "$work/m-scrub.sh"
  if [ "$rc" -eq 0 ] && [ ! -e "$cfg" ]; then
    fail "negative control: a scrub that removes nothing is seen"
  else
    pass "negative control: a scrub that removes nothing is seen"
  fi
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "attic: $fails contract(s) broken" >&2
  exit 1
fi
echo "attic: all contracts hold"

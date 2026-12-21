#!/usr/bin/env bash
#
# Tests for assert-no-persisted-credential.sh. Each case builds a scratch HOME,
# XDG_CONFIG_HOME and checkout, so nothing on the host is read or written, and
# each refusal has a passing control beside it.
#
# Run: bash .github/assert-no-persisted-credential-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/assert-no-persisted-credential.sh"
PASS=0
FAIL=0
pass() {
  PASS=$((PASS + 1))
  echo "ok   $1"
}
fail() {
  FAIL=1
  echo "FAIL $1"
  [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/     /'
}

SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH:?}"' EXIT

TOKEN="ghs_assertTestToken0123456789abcdefABCDEF"
OTHER="ghs_someOtherToken9876543210fedcbaFEDCBA"

# A fresh world per case: HOME, XDG_CONFIG_HOME, NIX_CONF_DIR and a checkout.
fresh() {
  CASE="$(mktemp -d "$SCRATCH/case.XXXXXX")"
  mkdir -p "$CASE/home" "$CASE/xdg" "$CASE/nixconf" "$CASE/repo"
  git -C "$CASE/repo" init -q
}

# run_script [VAR=VALUE...] -- [DIR...]: the script under the case's world,
# with git's system configuration out of the picture.
run_script() {
  local envs=()
  while [[ $# -gt 0 && $1 != -- ]]; do
    envs+=("$1")
    shift
  done
  [[ ${1:-} != -- ]] || shift
  OUT="$(cd "$CASE/repo" && env -i PATH="$PATH" HOME="$CASE/home" \
    XDG_CONFIG_HOME="$CASE/xdg" NIX_CONF_DIR="$CASE/nixconf" GIT_CONFIG_NOSYSTEM=1 \
    ${envs[@]+"${envs[@]}"} bash "$SCRIPT" "$@" 2>&1)"
  STATUS=$?
}

expect() { # expect STATUS PATTERN NAME
  if [[ $STATUS -eq $1 ]] && grep -qE -- "$2" <<<"$OUT"; then
    pass "$3"
  else
    fail "$3 (exit $STATUS, wanted $1 and /$2/)" "$OUT"
  fi
}

no_token_in_output() { # the value is never printed
  if grep -qF -- "$TOKEN" <<<"$OUT"; then
    fail "$1: the token value was printed" "$OUT"
  else
    pass "$1: the token value was not printed"
  fi
}

# 1. A clean world passes, with and without a token to look for.
fresh
run_script --
expect 0 "only the checkout configuration was checked" "clean checkout, no ASSERT_TOKEN*: passes"
run_script ASSERT_TOKEN="$TOKEN" --
expect 0 "ok   the token in ASSERT_TOKEN is in no git configuration" "clean world with a token: passes"
no_token_in_output "clean world"

# 2. An empty ASSERT_TOKEN* (its mint step did not run) is skipped, not failed.
run_script ASSERT_TOKEN= --
expect 0 "skip ASSERT_TOKEN is empty" "an empty ASSERT_TOKEN is skipped"

# 3. The token in each store is found, and named by file only. Git reads its
#    configuration files on every command, so those hold a well-formed entry.
put() { # put STORE VALUE
  mkdir -p "$(dirname "$CASE/$1")"
  case "$1" in
  */.gitconfig | */git/config | */.git/config) printf '[user]\n\tnote = %s\n' "$2" >>"$CASE/$1" ;;
  *) printf 'some = setting\naccess-tokens = github.com=%s\n' "$2" >>"$CASE/$1" ;;
  esac
}
for store in home/.gitconfig xdg/git/config home/.git-credentials xdg/git/credentials \
  home/.netrc xdg/gh/hosts.yml xdg/nix/nix.conf nixconf/nix.conf repo/.git/config; do
  fresh
  put "$store" "$TOKEN"
  run_script ASSERT_TOKEN="$TOKEN" --
  expect 1 "FAIL the token in ASSERT_TOKEN is stored in .*/${store##*/}" "the token in $store is refused"
  no_token_in_output "$store"
  # Control: another token in the same file is not this job's token.
  fresh
  put "$store" "$OTHER"
  run_script ASSERT_TOKEN="$TOKEN" --
  expect 0 "ok   the token in ASSERT_TOKEN is in no" "control: another token in $store passes"
done

# 4. Every ASSERT_TOKEN* variable is checked, not only the first.
fresh
printf '[user]\n\tnote = %s\n' "$TOKEN" >"$CASE/home/.gitconfig"
run_script ASSERT_TOKEN="$OTHER" ASSERT_TOKEN_FRESH="$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN_FRESH is stored in" "the second of two tokens is checked"

# 5. Each named checkout is checked, the local credential keys included.
fresh
git init -q "$CASE/second"
git -C "$CASE/second" config --local http.https://github.com/.extraheader "AUTHORIZATION: basic eA=="
run_script -- . "$CASE/second"
expect 1 "FAIL the checkout persisted a catch-all Authorization header" "a second checkout's extraheader is refused"
run_script -- .
expect 0 "no stored credential found" "control: the first checkout alone passes"
fresh
run_script -- "$CASE/not-a-checkout"
expect 2 "is not a git repository" "a directory that is not a checkout is a usage error"

echo
if [[ $FAIL -eq 0 ]]; then
  echo "assert-no-persisted-credential-test: all $PASS checks passed"
else
  echo "assert-no-persisted-credential-test: FAILED"
fi
exit "$FAIL"

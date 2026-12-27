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

# 6. A later step's environment: the token under another name (a script's
#    GITHUB_ENV export), a name Bash cannot hold included, is refused; another
#    token there, or the token only in ASSERT_TOKEN*, passes.
fresh
run_script ASSERT_TOKEN="$TOKEN" EXPORTED_BY_A_SCRIPT="prefix-$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable EXPORTED_BY_A_SCRIPT" "the token in another environment variable is refused"
no_token_in_output "environment"
run_script ASSERT_TOKEN="$OTHER" EXPORTED_BY_A_SCRIPT="$TOKEN" --
expect 0 "ok   the token in ASSERT_TOKEN is in no other environment variable" "control: another token in the environment passes"
run_script ASSERT_TOKEN="$TOKEN" ASSERT_TOKEN_TWO="$TOKEN" --
expect 0 "ok   the token in ASSERT_TOKEN is in no other environment variable" "control: the token in two ASSERT_TOKEN* variables passes"
run_script ASSERT_TOKEN="$TOKEN" HYPHEN-NAME="$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable HYPHEN-NAME" "the token under a name Bash cannot hold is refused"

# 6b. The search does not depend on compgen, which a Nix shell's Bash lacks, or
#     on what a value or a name looks like.
fresh
printf 'enable -n compgen 2>/dev/null || :\n' >"$CASE/no-compgen"
run_script BASH_ENV="$CASE/no-compgen" ASSERT_TOKEN="$TOKEN" EXPORTED_BY_A_SCRIPT="prefix-$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable EXPORTED_BY_A_SCRIPT" "without compgen: the token in another variable is refused"
no_token_in_output "environment without compgen"
MANY=$'first line\ndeclare -x GHOST="x"\nlast '
run_script ASSERT_TOKEN="$TOKEN" MANY_LINES="$MANY$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable MANY_LINES" "the token on a later line of a value is refused"
run_script LC_ALL=en_US.UTF-8 ASSERT_TOKEN="$TOKEN" BAD_BYTES=$'bad\xff\xfebytes' LATER="$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable LATER" "the token beside a value that is not UTF-8 is refused"
run_script LC_ALL=en_US.UTF-8 ASSERT_TOKEN="$TOKEN" BAD_BYTES=$'bad\xff\xfe'"$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable BAD_BYTES" "the token inside a value that is not UTF-8 is refused"
run_script ASSERT_TOKEN="$TOKEN" "BASH_FUNC_holder%%=() { echo $TOKEN; }" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable BASH_FUNC_holder" "the token in an exported function is refused"
for used in n name value kv dir other file held found checked ASSERT_RECORD; do
  run_script ASSERT_TOKEN="$TOKEN" "$used=$TOKEN" --
  expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable $used\$" "the token in a variable the script uses itself, $used, is refused"
done
run_script LC_ALL=en_US.UTF-8 ASSERT_TOKEN="$TOKEN" MANY_LINES="$MANY" BAD_BYTES=$'bad\xff\xfebytes' value=plain --
expect 0 "ok   the token in ASSERT_TOKEN is in no other environment variable" "control: the same names and values without the token pass"

run_script "BASH_FUNC_env%%=() { printf 'A=b\\0'; }" ASSERT_TOKEN="$TOKEN" LATER="$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable LATER" "an exported function named env does not hide the token"
run_script SHELLOPTS=xtrace ASSERT_TOKEN="$TOKEN" LATER="$TOKEN" --
expect 1 "FAIL the token in ASSERT_TOKEN is in the environment variable LATER" "with xtrace on: the token is refused"
no_token_in_output "with xtrace on"

# 6c. An environment that was not listed to its end fails the check.
mkdir -p "$CASE/bin"
for listing in 'exit 1' 'printf "ASSERT_TOKEN=x\0"; exit 1' 'exit 0'; do
  printf '#!/bin/sh\n%s\n' "$listing" >"$CASE/bin/env"
  chmod +x "$CASE/bin/env"
  run_script PATH="$CASE/bin:$PATH" ASSERT_TOKEN="$TOKEN" --
  expect 1 "FAIL the environment could not be searched for ASSERT_TOKEN" "an env that fails or lists nothing is refused ($listing)"
done

# 7. RUNNER_TEMP: a file a script left there that holds the token is refused,
#    by path only; the same tree without it passes; the search is bounded.
fresh
mkdir -p "$CASE/temp/a/b"
printf 'nothing here\n' >"$CASE/temp/a/clean.txt"
run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$CASE/temp" --
expect 0 "ok   the token in ASSERT_TOKEN is in no file under RUNNER_TEMP" "control: a RUNNER_TEMP without the token passes"
printf 'GH_TOKEN=%s\n' "$TOKEN" >"$CASE/temp/a/b/saved-env"
run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$CASE/temp" --
expect 1 "FAIL the token in ASSERT_TOKEN is stored in .*/temp/a/b/saved-env" "a file under RUNNER_TEMP holding the token is refused"
no_token_in_output "RUNNER_TEMP"
run_script ASSERT_TOKEN="$OTHER" RUNNER_TEMP="$CASE/temp" --
expect 0 "ok   the token in ASSERT_TOKEN is in no file under RUNNER_TEMP" "control: another token's file under RUNNER_TEMP passes"
run_script ASSERT_TOKEN="$OTHER" RUNNER_TEMP="$CASE/temp" ASSERT_MAX_TEMP_FILES=1 --
expect 0 "only the first 1 were searched" "a search past the bound says so"

# 8. The runner's own files for a step's outputs and state. GitHub's mint
#    action writes the token there, as `token`; that record alone passes.
GUID="084dae0f-3309-4514-8b60-522c8faf16f9"
DELIMITER="ghadelimiter_5b0f3c1e-7a52-4c53-9d7e-2f1f0f3a9b11"
COMMANDS="temp/_runner_file_commands"
record() { # record NAME VALUE [EOL]: one record as @actions/core writes it
  local eol=${3:-$'\n'}
  printf '%s<<%s%s%s%s%s%s' "$1" "$DELIMITER" "$eol" "$2" "$eol" "$DELIMITER" "$eol"
}
command_file() { # command_file PATH-UNDER-COMMANDS: a fresh case, content from stdin
  fresh
  mkdir -p "$(dirname "$CASE/$COMMANDS/$1")"
  cat >"$CASE/$COMMANDS/$1"
  run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$CASE/temp" --
}
refused() { # refused FILE NAME
  expect 1 "FAIL the token in ASSERT_TOKEN is stored in .*/$1\$" "$2 is refused"
  no_token_in_output "$2"
}
for eol in $'\n' $'\r\n'; do
  label=LF
  [[ $eol == $'\n' ]] || label=CRLF
  fresh
  mkdir -p "$CASE/$COMMANDS"
  { record token "$TOKEN" "$eol" && record installation-id 1234 "$eol" && record app-slug some-app "$eol"; } \
    >"$CASE/$COMMANDS/set_output_$GUID"
  { record token "$TOKEN" "$eol" && record expiresAt 2030-01-01T00:00:00Z "$eol"; } \
    >"$CASE/$COMMANDS/save_state_$GUID"
  for temp in "$CASE/temp" "$CASE/temp/"; do
    run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$temp" --
    expect 0 "ok   the token in ASSERT_TOKEN is in no other file under RUNNER_TEMP" "the mint action's output and state pass ($label, RUNNER_TEMP=.../temp${temp#"$CASE/temp"})"
    no_token_in_output "mint action's files"
  done
  # Those files excuse no other one beside them.
  printf '%s\n' "$TOKEN" >"$CASE/temp/saved"
  run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$CASE/temp" --
  expect 1 "FAIL the token in ASSERT_TOKEN is stored in .*/temp/saved\$" "another file beside the mint action's is refused ($label)"
done

for name in "set_output_$GUID" "save_state_$GUID"; do
  kind=${name%_*}
  command_file "$name" < <(record credential "$TOKEN")
  refused "$name" "$kind: the token under another name"
  command_file "$name" < <(record token "$TOKEN" && record credential "$TOKEN")
  refused "$name" "$kind: the token under another name beside \`token\`"
  command_file "$name" < <(record token "prefix-$TOKEN")
  refused "$name" "$kind: a \`token\` that only contains the token"
  command_file "$name" < <(record token "$TOKEN"$'\n'"second line")
  refused "$name" "$kind: the token with a line after it"
  command_file "$name" < <(record token "first line"$'\n'"$TOKEN")
  refused "$name" "$kind: the token with a line before it"
  command_file "$name" < <(printf 'token=%s\n' "$TOKEN")
  refused "$name" "$kind: the token as NAME=VALUE"
  command_file "$name" < <(printf 'token<<EOF\n%s\nEOF\n' "$TOKEN")
  refused "$name" "$kind: the token under another delimiter"
  command_file "$name" < <(printf 'token<<%s\n%s\n' "$DELIMITER" "$TOKEN")
  refused "$name" "$kind: the token in an unfinished record"
  command_file "$name" < <(record "$TOKEN" value)
  refused "$name" "$kind: the token as a name"
  command_file "$name" < <(record token "$TOKEN" && printf 'token<<%s\n%s\n' "$DELIMITER" "$TOKEN")
  refused "$name" "$kind: an unfinished record after a finished one"
  command_file "$name" < <(printf 'credential<<EOF\n' && record token "$TOKEN" && printf 'EOF\n')
  refused "$name" "$kind: a \`token\` record inside another record's value"
done
for name in "set_env_$GUID" "add_path_$GUID" "step_summary_$GUID" "nested/set_output_$GUID" \
  "set_output_$GUID.bak" "set_output_not-a-guid" "xset_output_$GUID"; do
  command_file "$name" < <(record token "$TOKEN")
  refused "$name" "a \`token\` record in ${name//$GUID/GUID}"
done
# A name that only starts like the runner's, up to a newline.
fresh
mkdir -p "$CASE/$COMMANDS"
record token "$TOKEN" >"$CASE/$COMMANDS/set_output_$GUID"
record token "$TOKEN" >"$CASE/$COMMANDS/set_output_$GUID"$'\n'
run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$CASE/temp" --
expect 1 "FAIL the token in ASSERT_TOKEN is stored in .*/set_output_$GUID\$" "a file name with a newline after the GUID is refused"
# The same file name in another directory is not the runner's.
fresh
mkdir -p "$CASE/temp/a/_runner_file_commands"
record token "$TOKEN" >"$CASE/temp/set_output_$GUID"
record token "$TOKEN" >"$CASE/temp/a/_runner_file_commands/set_output_$GUID"
run_script ASSERT_TOKEN="$TOKEN" RUNNER_TEMP="$CASE/temp" --
expect 1 "FAIL .*/temp/set_output_$GUID\$" "a \`token\` record outside the runner's directory is refused"
expect 1 "FAIL .*/temp/a/_runner_file_commands/set_output_$GUID\$" "a \`token\` record in a directory of the same name is refused"

echo
if [[ $FAIL -eq 0 ]]; then
  echo "assert-no-persisted-credential-test: all $PASS checks passed"
else
  echo "assert-no-persisted-credential-test: FAILED"
fi
exit "$FAIL"

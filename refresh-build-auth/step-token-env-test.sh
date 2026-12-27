#!/usr/bin/env bash
#
# step-token-env-test.sh -- contract suite for step-token-env.sh: a token
# handed to ONE step reaches that step's Git and Nix, and no later step.
#
#   1. In the step: a private repository of the named owner is cloned over
#      real HTTP (401 challenge, then the helper's credential); NIX_CONFIG
#      carries the access token; GH_TOKEN is set.
#   2. A later step (the job environment as the runner builds it from
#      GITHUB_ENV, which the step wrote nothing to): the same clone fails, no
#      token is in GITHUB_ENV or in any file under HOME or RUNNER_TEMP, and
#      `git credential fill` answers nothing.
#   3. NEGATIVE CONTROLS: a job credential planted the way setup-nix used to
#      install it (a helper in GIT_CONFIG_* through GITHUB_ENV, reading a
#      token file under RUNNER_TEMP) makes the later step's clone succeed and
#      the file scan find the token -- so the probes in (2) can see one.
#   4. MUTANTS of step-token-env.sh that export the token to GITHUB_ENV, or
#      write it to a file, are caught by (2).
#   5. No token: nothing is configured. A token with whitespace, or a URL base
#      that is not github.com or loopback, is refused.
#
# NO MOCKS: real git against ../git-auth/git-http-auth-server.py, which
# journals only a verdict per request. Tokens are constants that authenticate
# nothing.
#
# Run: bash refresh-build-auth/step-token-env-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/step-token-env.sh"
SERVER="$HERE/../git-auth/git-http-auth-server.py"
TEST_PYTHON="${MCL_TEST_PYTHON_EXECUTABLE:-python3}"

PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "ok   $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "FAIL $1"
  [[ -n ${2:-} ]] && echo "     $2"
}
check() { # <desc> <actual> <expected>
  if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi
}

TMPROOT="$(mktemp -d)"
SRV_PID=""
cleanup() {
  [[ -n $SRV_PID ]] && kill "$SRV_PID" 2>/dev/null
  rm -rf "${TMPROOT:?}"
}
trap cleanup EXIT

TOKEN="ghs_TESTONLYstepTokenEnv0000000000000000"
printf '%s' "$TOKEN" >"$TMPROOT/token"

SRV="$TMPROOT/srv"
mkdir -p "$SRV/metacraft-labs" "$SRV/third-party" "$TMPROOT/build"
git_q() { git "$@" >/dev/null 2>&1; }
mk_repo() { # <bare>
  local work="$TMPROOT/build/${1//\//_}"
  git_q init --bare -b main "$SRV/$1.git"
  git_q init -b main "$work"
  printf 'content of %s\n' "$1" >"$work/README"
  git_q -C "$work" add README
  git_q -C "$work" -c user.name=t -c user.email=t@example.invalid commit -m init
  git_q -C "$work" push "$SRV/$1.git" main
}
mk_repo metacraft-labs/private
mk_repo third-party/public

JOURNAL="$TMPROOT/journal"
"$TEST_PYTHON" "$SERVER" --root "$SRV" --journal "$JOURNAL" \
  --auth-prefix=/metacraft-labs/ --auth-file "$TMPROOT/token" --mismatch-status 401 \
  >"$TMPROOT/port" 2>"$TMPROOT/server.err" &
SRV_PID=$!
for _ in $(seq 1 100); do
  [[ -s $TMPROOT/port ]] && break
  sleep 0.1
done
read -r _tag PORT _ <"$TMPROOT/port" || true
if [[ ${_tag:-} != PORT || ! ${PORT:-} =~ ^[0-9]+$ ]]; then
  echo "step-token-env-test: server did not start" >&2
  cat "$TMPROOT/server.err" >&2
  exit 2
fi
BASE="http://127.0.0.1:$PORT"

# A runner-shaped job: HOME, RUNNER_TEMP and the GITHUB_ENV file.
JOB="$TMPROOT/job"
mkdir -p "$JOB/home" "$JOB/runner-temp"
: >"$JOB/github_env"
job_env=(env -i PATH="$PATH" HOME="$JOB/home" RUNNER_TEMP="$JOB/runner-temp"
  GITHUB_ENV="$JOB/github_env" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0)

# `step <script> <command>` -- one step that sources <script> with the token.
step() {
  "${job_env[@]}" STEP_GITHUB_TOKEN="$TOKEN" STEP_GITHUB_TOKEN_URL_BASE="$BASE" \
    bash -c 'set -euo pipefail; . "$1"; eval "$2"' _ "$1" "$2"
}

# `later <command>` -- a later step: the job environment from GITHUB_ENV only.
later() {
  local line
  local -a extra=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -n $line ]] && extra+=("$line")
  done <"$JOB/github_env"
  "${job_env[@]}" "${extra[@]}" bash -c "$1"
}

# `token_files` -- files under HOME, RUNNER_TEMP or GITHUB_ENV holding the token.
token_files() {
  grep -rlF -- "$TOKEN" "$JOB" 2>/dev/null | sed "s|^$JOB/||" | sort | tr '\n' ' '
}

clone_private() { echo "git clone -q '$BASE/metacraft-labs/private.git' \"\$RUNNER_TEMP/clone-\$RANDOM\""; }

echo "== 1. the step that holds the token =="
rc=0
out="$(step "$SCRIPT" "$(clone_private) && printf '%s\n' \"\$NIX_CONFIG\" && printf 'GH=%s\n' \"\$GH_TOKEN\"" 2>&1)" || rc=$?
check "the step clones the named owner's private repository" "$rc" "0"
if [[ $(grep -c '^ok /metacraft-labs/private' "$JOURNAL") -gt 0 ]]; then
  ok "...answering the server's challenge with the token"
else
  bad "...answering the server's challenge with the token" "journal: $(tr '\n' ' ' <"$JOURNAL")"
fi
check "NIX_CONFIG in the step carries the access token" \
  "$(grep -cx "access-tokens = github.com=$TOKEN" <<<"$out")" "1"
check "GH_TOKEN is set in the step" "$(grep -cx "GH=$TOKEN" <<<"$out")" "1"
: >"$JOURNAL"
rc=0
step "$SCRIPT" "git clone -q '$BASE/third-party/public.git' \"\$RUNNER_TEMP/public\"" >/dev/null 2>&1 || rc=$?
check "a public repository is cloned" "$rc" "0"
check "...without the token" "$(grep -c '^ok ' "$JOURNAL")" "0"

echo "== 2. a later step =="
check "the step wrote nothing to GITHUB_ENV" "$(wc -c <"$JOB/github_env" | tr -d ' ')" "0"
check "the token is in no file under HOME or RUNNER_TEMP" "$(token_files)" ""
rc=0
later "$(clone_private)" >/dev/null 2>&1 || rc=$?
check "a later step cannot clone the private repository" "$([[ $rc != 0 ]] && echo refused)" "refused"
check "a later step's Git has no credential for the owner" \
  "$(later "printf 'url=$BASE/metacraft-labs/private.git\n\n' | git credential fill 2>/dev/null | grep -c '^password=' || true")" "0"
check "a later step's environment has no token" \
  "$(later 'env' | grep -cF -- "$TOKEN" || true)" "0"

echo "== 3. negative controls: a job credential the probes must see =="
mkdir -p "$JOB/runner-temp/mcl-job-credentials.planted"
printf '%s\n' "$TOKEN" >"$JOB/runner-temp/mcl-job-credentials.planted/git-token"
{
  echo "GIT_CONFIG_COUNT=1"
  echo "GIT_CONFIG_KEY_0=credential.$BASE/metacraft-labs/.helper"
  echo "GIT_CONFIG_VALUE_0=!f() { test \"\$1\" = get || exit 0; echo username=x-access-token; echo \"password=\$(cat '$JOB/runner-temp/mcl-job-credentials.planted/git-token')\"; }; f"
} >"$JOB/github_env"
rc=0
later "$(clone_private)" >/dev/null 2>&1 || rc=$?
check "CONTROL: with a planted job credential a later step clones" "$rc" "0"
check "CONTROL: the file scan finds the planted token file" \
  "$(token_files)" "runner-temp/mcl-job-credentials.planted/git-token "
rm -rf "$JOB/runner-temp/mcl-job-credentials.planted"
: >"$JOB/github_env"

echo "== 4. mutants =="
mutant() { # <name> <line appended to the script>
  { cat "$SCRIPT"; printf '%s\n' "$2"; } >"$TMPROOT/mutant-$1.sh"
  : >"$JOB/github_env"
  rm -rf "$JOB/runner-temp"/*
  step "$TMPROOT/mutant-$1.sh" true >/dev/null 2>&1 || true
}
# shellcheck disable=SC2016 # expanded by the mutant
mutant env 'printf "GH_TOKEN=%s\n" "$GH_TOKEN" >>"$GITHUB_ENV"'
check "MUTANT: a token exported to GITHUB_ENV is found" "$(token_files)" "github_env "
# shellcheck disable=SC2016
mutant gitenv 'for i in $(seq 0 $((GIT_CONFIG_COUNT - 1))); do k="GIT_CONFIG_KEY_$i"; v="GIT_CONFIG_VALUE_$i"; printf "%s=%s\n%s=%s\n" "$k" "${!k}" "$v" "${!v}"; done >>"$GITHUB_ENV"; printf "GIT_CONFIG_COUNT=%s\nMCL_STEP_GITHUB_TOKEN=%s\n" "$GIT_CONFIG_COUNT" "$MCL_STEP_GITHUB_TOKEN" >>"$GITHUB_ENV"'
rc=0
later "$(clone_private)" >/dev/null 2>&1 || rc=$?
check "MUTANT: an exported Git credential lets a later step clone" "$rc" "0"
# shellcheck disable=SC2016
mutant file 'printf "%s\n" "$GH_TOKEN" >"$RUNNER_TEMP/git-token"'
check "MUTANT: a token file is found" "$(token_files)" "runner-temp/git-token "
: >"$JOB/github_env"
rm -rf "$JOB/runner-temp"/*

echo "== 5. refusals and the anonymous case =="
rc=0
out="$("${job_env[@]}" bash -c '. "$1"; printf "%s|%s|%s" "${GIT_CONFIG_COUNT-unset}" "${NIX_CONFIG-unset}" "${GH_TOKEN-unset}"' _ "$SCRIPT" 2>/dev/null)" || rc=$?
check "no token: nothing is configured" "$rc|$out" "0|unset|unset|unset"
rc=0
"${job_env[@]}" STEP_GITHUB_TOKEN="a b" bash -c '. "$1"' _ "$SCRIPT" >/dev/null 2>&1 || rc=$?
check "a token with whitespace is refused" "$rc" "1"
rc=0
"${job_env[@]}" STEP_GITHUB_TOKEN="$TOKEN" STEP_GITHUB_TOKEN_URL_BASE=https://example.com \
  bash -c '. "$1"' _ "$SCRIPT" >/dev/null 2>&1 || rc=$?
check "a URL base other than github.com or loopback is refused" "$rc" "1"
rc=0
out="$("${job_env[@]}" STEP_GITHUB_TOKEN="$TOKEN" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false \
  bash -c '. "$1"; printf "%s|%s=%s" "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$GIT_CONFIG_VALUE_0"' _ "$SCRIPT" 2>/dev/null)" || rc=$?
check "an inherited Git configuration entry is kept, the token's appended" "$rc|$out" "0|4|core.autocrlf=false"

echo
echo "assertions: $((PASS + FAIL))  pass: $PASS  fail: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  echo "step-token-env: CONTRACTS BROKEN." >&2
  exit 1
fi
echo "step-token-env: all contracts hold."

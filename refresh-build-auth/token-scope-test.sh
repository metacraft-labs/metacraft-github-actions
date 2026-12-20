#!/usr/bin/env bash
# Contract suite for refresh-build-auth/token-scope.sh and the action steps
# that feed it to actions/create-github-app-token.
#
# The token refresh-build-auth mints reaches every later step of the job, so
# it must carry only what the caller declared: `contents: read` on the
# workflow's own repository unless the caller names more. Each case runs the
# real script under an empty environment and reads the step output it writes.
#
# Run: bash refresh-build-auth/token-scope-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/token-scope.sh"
action="$here/action.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*"
  fails=$((fails + 1))
}

# scope <name> <want: repositories value, or REFUSED> [VAR=value...]
scope() {
  local name="$1" want="$2" out="$work/output" log="$work/log" rc
  shift 2
  : >"$out"
  env -i PATH="$PATH" GITHUB_OUTPUT="$out" OWNER=metacraft-labs \
    GITHUB_REPOSITORY=metacraft-labs/this-repo PERMISSION_CONTENTS=read "$@" \
    bash "${SCOPE_SCRIPT:-$script}" >"$log" 2>&1
  rc=$?
  if [ "$want" = REFUSED ]; then
    if [ "$rc" -ne 0 ] && [ ! -s "$out" ] && grep -q '^::error::refresh-build-auth: ' "$log"; then
      pass "$name"
    else
      fail "$name (exit $rc, output: $(cat "$out"))"
    fi
  elif [ "$rc" -eq 0 ] && [ "$(cat "$out")" = "repositories=$want" ]; then
    pass "$name"
  else
    fail "$name (exit $rc, output: $(cat "$out"), log: $(cat "$log"))"
  fi
}

echo "== the default is contents:read on the workflow's own repository =="
scope "no repositories: this workflow's repository" this-repo
scope "the owner matches case-insensitively" this-repo GITHUB_REPOSITORY=Metacraft-Labs/this-repo
scope "another owner's workflow must name its repositories" REFUSED GITHUB_REPOSITORY=agent-harbor/other
scope "no GITHUB_REPOSITORY, no default" REFUSED GITHUB_REPOSITORY=
env -i PATH="$PATH" GITHUB_OUTPUT="$work/output" OWNER=metacraft-labs GITHUB_REPOSITORY=metacraft-labs/this-repo \
  PERMISSION_CONTENTS=read bash "$script" >"$work/log" 2>&1
grep -qx 'refresh-build-auth: minting a token for metacraft-labs/this-repo with contents:read' "$work/log" &&
  pass "the requested scope is printed" || fail "the requested scope is printed: $(cat "$work/log")"

echo "== named repositories =="
scope "names separated by commas, spaces and newlines, deduplicated" "a,b.c,d_e,f-g" \
  REPOSITORIES=$'a, b.c\nd_e  f-g,a'
scope "* is every repository of the installation" "" "REPOSITORIES=*"
scope "* cannot be mixed with names" REFUSED "REPOSITORIES=*,a"
scope "an owner/name entry is refused" REFUSED REPOSITORIES=metacraft-labs/a
scope "a name with other characters is refused" REFUSED "REPOSITORIES=a;b"
scope "a dot-dot name is refused" REFUSED REPOSITORIES=..
scope "an owner that is not an account name is refused" REFUSED OWNER='me/you'
scope "an empty owner is refused" REFUSED OWNER=

echo "== permissions =="
scope "contents write is accepted" this-repo PERMISSION_CONTENTS=write
scope "an empty contents permission is refused" REFUSED PERMISSION_CONTENTS=
scope "contents admin is refused" REFUSED PERMISSION_CONTENTS=admin
scope "pull-requests write is accepted" this-repo PERMISSION_PULL_REQUESTS=write
scope "actions read is accepted" this-repo PERMISSION_ACTIONS=read
scope "an unknown pull-requests level is refused" REFUSED PERMISSION_PULL_REQUESTS=all
scope "an unknown actions level is refused" REFUSED PERMISSION_ACTIONS=admin

echo "== action.yml feeds the scope to the mint =="
step() { # <name>: the step's lines
  awk -v want="    - name: $1" '$0 == want { s = 1; print; next } s && /^    - name: / { s = 0 } s { print }' "$action"
}
input() { # <name>: the input's lines
  awk -v want="  $1:" '$0 == want { s = 1; print; next } s && /^  [a-z]/ { s = 0 } s && /^[a-z]/ { s = 0 } s { print }' "$action"
}
scope_step="$(step "Scope the installation token")"
mint_step="$(step "Mint a fresh installation token")"
[ -n "$scope_step" ] && [ -n "$mint_step" ] &&
  [ "$(grep -n '^    - name: Scope the installation token$' "$action" | cut -d: -f1)" -lt \
    "$(grep -n '^    - name: Mint a fresh installation token$' "$action" | cut -d: -f1)" ] &&
  pass "the scope step runs before the mint" || fail "the scope step runs before the mint"
grep -qF 'run: bash "${GITHUB_ACTION_PATH}/token-scope.sh"' <<<"$scope_step" &&
  pass "the scope step runs token-scope.sh" || fail "the scope step runs token-scope.sh"
for binding in 'OWNER: ${{ inputs.owner }}' 'REPOSITORIES: ${{ inputs.repositories }}' \
  'PERMISSION_CONTENTS: ${{ inputs.permission-contents }}' \
  'PERMISSION_PULL_REQUESTS: ${{ inputs.permission-pull-requests }}' \
  'PERMISSION_ACTIONS: ${{ inputs.permission-actions }}'; do
  grep -qF "        $binding" <<<"$scope_step" && pass "the scope step reads ${binding%%:*}" ||
    fail "the scope step reads ${binding%%:*}"
done
for binding in 'repositories: ${{ steps.scope.outputs.repositories }}' \
  'permission-contents: ${{ inputs.permission-contents }}' \
  'permission-pull-requests: ${{ inputs.permission-pull-requests }}' \
  'permission-actions: ${{ inputs.permission-actions }}' 'owner: ${{ inputs.owner }}'; do
  grep -qF "        $binding" <<<"$mint_step" && pass "the mint is given ${binding%%:*}" ||
    fail "the mint is given ${binding%%:*}"
done
grep -qx '    default: read' <<<"$(input permission-contents)" &&
  pass "permission-contents defaults to read" || fail "permission-contents defaults to read"
grep -qx '    default: ""' <<<"$(input repositories)" &&
  pass "repositories defaults to empty (this workflow's repository)" ||
  fail "repositories defaults to empty (this workflow's repository)"
for name in permission-pull-requests permission-actions; do
  grep -qx '    default: ""' <<<"$(input "$name")" && pass "$name grants nothing by default" ||
    fail "$name grants nothing by default"
done

echo "== negative controls: each guard removed must fail its case =="
# mutant <name> <from> <to>: writes $work/m-<name>.sh, the script with one guard removed.
mutant() {
  local text
  IFS= read -r -d '' text <"$script" || :
  case "$text" in *"$2"*) ;; *)
    fail "mutant $1: the guarded text is in token-scope.sh"
    return 1
    ;;
  esac
  printf '%s' "${text//"$2"/"$3"}" >"$work/m-$1.sh"
}
# expect_breach <description> <mutant> <case name> <want> [VAR=value...]
expect_breach() {
  local description="$1" name="$2" before="$fails"
  shift 2
  SCOPE_SCRIPT="$work/m-$name.sh" scope "$@" >/dev/null
  if [ "$fails" -gt "$before" ]; then
    fails="$before"
    pass "negative control: $description"
  else
    fail "negative control: $description"
  fi
}
mutant everything '  repositories="${self#*/}"' '  repositories=""' &&
  expect_breach "an empty default that reaches every repository is seen" everything \
    "probe" this-repo
mutant owner '  if [ "$(lower "${self%%/*}")" != "$(lower "$owner")" ]; then' '  if false; then' &&
  expect_breach "a default that ignores the owner is seen" owner \
    "probe" REFUSED GITHUB_REPOSITORY=agent-harbor/other
mutant contents '  read | write) ;;
  *) die "permission-contents' '  *) ;;
  ...) die "permission-contents' &&
  expect_breach "an empty contents permission that is let through is seen" contents \
    "probe" REFUSED PERMISSION_CONTENTS=

echo
if [ "$fails" -ne 0 ]; then
  echo "token-scope: $fails contract(s) broken" >&2
  exit 1
fi
echo "token-scope: all contracts hold"

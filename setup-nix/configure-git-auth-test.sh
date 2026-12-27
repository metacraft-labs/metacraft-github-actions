#!/usr/bin/env bash
#
# configure-git-auth-test.sh — contract suite for configure-git-auth.sh and for
# the parts of setup-nix/action.yml around it.
#
# setup-nix no longer installs a GitHub credential for the job's later steps.
# The contract: after it ran, a later step finds no credential for a GitHub
# URL by ANY channel Git has -- a credential in a rewritten URL, a preemptive
# header, a credential helper -- none in the environment the step exported
# (GITHUB_ENV), none in the global Git configuration, and the token in no file
# under HOME or RUNNER_TEMP. The negative controls plant each channel and the
# mutants put the old job credential back, to show the probes see it.
#
# NO MOCKS. Every assertion runs the real `configure-git-auth.sh` against a real
# `git` binary in a sandbox HOME, and asks git itself which credential it would
# present -- via `git config --get-urlmatch` (the matcher git uses for a
# preemptive header), `git credential fill` (which runs the credential helpers
# git selects for the URL, exactly as an HTTP request answered with 401 does)
# and `git ls-remote --get-url` (the rewriter it applies before making one).
#
# Run: bash setup-nix/configure-git-auth-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/configure-git-auth.sh"
ACTION_YML="$HERE/action.yml"
[[ -f $SCRIPT ]] || {
  echo "configure-git-auth-test: cannot find $SCRIPT" >&2
  exit 2
}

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
trap 'rm -rf "$TMPROOT"' EXIT

# Every git query below runs from HERE, not from the checkout — and that is a
# correctness requirement, not tidiness.
#
# `actions/checkout` with its default `persist-credentials: true` writes
#
#     http.https://github.com/.extraheader = AUTHORIZATION: basic <workflow token>
#
# into the checkout's LOCAL `.git/config`. That is the same catch-all shape this
# change removes from `setup-nix`, and `git config --get-urlmatch` run with a cwd
# inside the checkout picks it up — so every negative contract here reported the
# workflow's own token and failed, on CI only, while passing locally. Asking git
# from a directory that is not a repository, with system config neutralised,
# isolates the answers to the configuration under test.
#
# (The checkout-local header is real and is NOT fixed by this change: any `git`
# command a job runs with its cwd inside the checkout still sends the workflow
# token to every github.com URL unless the caller sets
# `persist-credentials: false`. That belongs to the calling workflows.)
NEUTRAL_CWD="$TMPROOT/not-a-repo"
mkdir -p "$NEUTRAL_CWD"

# A token shaped like a real GitHub App installation token, so a substring
# search for it cannot accidentally match ordinary text.
TOKEN="ghs_TESTONLYnotarealtoken0000000000000000"

# `run_auth <case-name> [env assignments...]` — run configure-git-auth.sh in a
# fresh sandbox HOME. Sets, for the caller:
#   CASE_HOME    the sandbox HOME
#   CASE_ENV     the captured GITHUB_ENV file
#   CASE_OUT     merged stdout+stderr
#   CASE_RC      exit status
run_auth() {
  local name="$1"
  shift
  CASE_HOME="$TMPROOT/$name/home"
  CASE_ENV="$TMPROOT/$name/github_env"
  CASE_OUT="$TMPROOT/$name/out"
  CASE_TEMP="$TMPROOT/$name/runner_temp"
  mkdir -p "$CASE_HOME" "$CASE_TEMP"
  : >"$CASE_ENV"
  CASE_RC=0
  env -i \
    PATH="$PATH" \
    HOME="$CASE_HOME" \
    RUNNER_TEMP="$CASE_TEMP" \
    GITHUB_ENV="$CASE_ENV" \
    GH_TOKEN="$TOKEN" \
    "$@" \
    bash "$SCRIPT" >"$CASE_OUT" 2>&1 || CASE_RC=$?
}

# `urlmatch <url>` — ask git, using the emitted process-scoped configuration and
# nothing else, which Authorization header it would send for <url>. The captured
# GITHUB_ENV lines are handed straight to `env` as KEY=VALUE, which is exactly
# what the Actions runner does with them for the following steps.
urlmatch() {
  local url="$1" line
  local -a envv=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $line ]] && continue
    envv+=("$line")
  done <"$CASE_ENV"
  env -i PATH="$PATH" HOME="$CASE_HOME" GIT_CONFIG_SYSTEM=/dev/null \
    GIT_CEILING_DIRECTORIES="$TMPROOT" "${envv[@]}" \
    git -C "$NEUTRAL_CWD" config --get-urlmatch http.extraHeader "$url" 2>/dev/null
}

# `sent_url <url>` — the URL git would actually contact for <url>, after every
# `url.*.insteadOf` rewrite in effect. Offline; `--get-url` only resolves.
#
# This exists because `http.extraHeader` matching CANNOT see a credential
# smuggled into the URL by a rewrite, which is precisely the shape of the defect
# being fixed. A suite that only asked `--get-urlmatch` would report every
# third-party URL as unauthenticated while the old catch-all was busily
# injecting a token into all of them, and would therefore pass unchanged against
# the code it is supposed to condemn.
sent_url() {
  local url="$1" line
  local -a envv=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $line ]] && continue
    envv+=("$line")
  done <"$CASE_ENV"
  env -i PATH="$PATH" HOME="$CASE_HOME" GIT_CONFIG_SYSTEM=/dev/null \
    GIT_CEILING_DIRECTORIES="$TMPROOT" "${envv[@]}" \
    git -C "$NEUTRAL_CWD" ls-remote --get-url "$url" 2>/dev/null
}

# `helper_for <url>` — the credential git's helpers hand over for <url> when
# the server challenges, as `helper: <username>:<password>`, or nothing. This
# is `git credential fill`, which selects `credential.<url>.*` with the same
# matcher an HTTP 401 retry uses and then runs the selected helpers. With
# prompting disabled (the emitted GIT_TERMINAL_PROMPT=0) a URL no helper
# answers for fails, and prints nothing here.
helper_for() {
  local url="$1" line user="" pass=""
  local -a envv=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $line ]] && continue
    envv+=("$line")
  done <"$CASE_ENV"
  while IFS= read -r line; do
    case "$line" in
    username=*) user="${line#username=}" ;;
    password=*) pass="${line#password=}" ;;
    esac
  done < <(printf 'url=%s\n\n' "$url" |
    env -i PATH="$PATH" HOME="$CASE_HOME" GIT_CONFIG_SYSTEM=/dev/null \
      GIT_CEILING_DIRECTORIES="$TMPROOT" "${envv[@]}" \
      git -C "$NEUTRAL_CWD" credential fill 2>/dev/null)
  [[ -n $pass ]] && printf 'helper: %s:%s\n' "$user" "$pass"
  return 0
}

# `credential_for <url>` — everything git would present as authentication when
# fetching <url>, by EVERY available channel: a credential in the URL, a
# preemptive header, and the helpers git calls on a challenge. Empty output
# means the fetch is genuinely unauthenticated; that is what the negative
# contracts assert.
credential_for() {
  local url="$1" hdr rewritten
  hdr="$(urlmatch "$url")"
  rewritten="$(sent_url "$url")"
  [[ $rewritten != "$url" ]] && printf 'url rewritten to: %s\n' "$rewritten"
  [[ -n $hdr ]] && printf '%s\n' "$hdr"
  helper_for "$url"
  return 0
}

# `token_anywhere <dir>...` -- the files under <dir> that hold the token.
token_anywhere() {
  grep -rlF -- "$TOKEN" "$@" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# A later step finds no GitHub credential: none in the environment the step
# exported, none in Git's configuration, none in a file.
# ---------------------------------------------------------------------------
# A job credential directory an earlier version of this action filled.
OLD_DIR="$TMPROOT/default/runner_temp/mcl-job-credentials.old"
mkdir -p "$OLD_DIR"
chmod 700 "$OLD_DIR"
printf '%s\n' "$TOKEN" >"$OLD_DIR/git-token"
run_auth default MCL_JOB_CREDENTIALS_DIR="$OLD_DIR" \
  TOKEN_OWNERS="metacraft-labs other-org" \
  EXTRA_TOKEN_URL_PREFIXES="https://github.com/some-partner/one-repo.git"
check "runs clean with GH_TOKEN set" "$CASE_RC" "0"
check "nothing is exported to GITHUB_ENV" "$(wc -c <"$CASE_ENV" | tr -d ' ')" "0"
for url in \
  https://github.com/metacraft-labs/codetracer.git \
  https://github.com/metacraft-labs/codetracer \
  https://github.com/other-org/x \
  https://github.com/some-partner/one-repo.git \
  https://github.com/NixOS/nixpkgs; do
  check "no credential by any channel for $url" "$(credential_for "$url")" ""
done
check "the token is in no file under HOME or RUNNER_TEMP" \
  "$(token_anywhere "$CASE_HOME" "$TMPROOT/default/runner_temp")" ""
check "the token file an earlier version left is removed" \
  "$([[ -e $OLD_DIR/git-token ]] && echo present || echo gone)" "gone"
check "the token is never printed" "$(grep -cF "$TOKEN" "$CASE_OUT" || true)" "0"
check "ssh scp-style submodule URLs are still rewritten" \
  "$(sent_url git@github.com:metacraft-labs/codetracer.git)" \
  "https://github.com/metacraft-labs/codetracer.git"
check "ssh:// submodule URLs are still rewritten" \
  "$(sent_url ssh://git@github.com/metacraft-labs/codetracer.git)" \
  "https://github.com/metacraft-labs/codetracer.git"

run_auth notoken GH_TOKEN=
check "runs clean with no token at all" "$CASE_RC" "0"

# NEGATIVE CONTROLS for the probe: a credential planted by each channel the
# old job credential used must be reported, or "no credential" above proves
# nothing.
CASE_ENV="$TMPROOT/default/planted-header"
printf '%s\n' GIT_CONFIG_COUNT=1 \
  'GIT_CONFIG_KEY_0=http.https://github.com/metacraft-labs/.extraHeader' \
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic $TOKEN" >"$CASE_ENV"
check "CONTROL: a planted job header is reported" \
  "$(credential_for https://github.com/metacraft-labs/codetracer.git)" \
  "AUTHORIZATION: basic $TOKEN"
CASE_ENV="$TMPROOT/default/planted-helper"
printf '%s\n' GIT_CONFIG_COUNT=1 \
  'GIT_CONFIG_KEY_0=credential.https://github.com/metacraft-labs/.helper' \
  "GIT_CONFIG_VALUE_0=!f() { echo username=x-access-token; echo password=$TOKEN; }; f" \
  GIT_TERMINAL_PROMPT=0 >"$CASE_ENV"
check "CONTROL: a planted job credential helper is reported" \
  "$(credential_for https://github.com/metacraft-labs/codetracer.git)" \
  "helper: x-access-token:$TOKEN"
CASE_ENV="$TMPROOT/default/github_env"

# MUTANTS of the script: the old job credential put back, by environment and
# by file. The contracts above must fail for each.
mutant() { # <name> <line appended to the script>
  local m="$TMPROOT/mutant-$1.sh"
  # HERE pinned to the real directory: the script sources ../git-auth from it.
  { sed "s|^HERE=.*|HERE=\"$HERE\"|" "$SCRIPT"; printf '%s\n' "$2"; } >"$m"
  SCRIPT_SAVED="$SCRIPT"
  SCRIPT="$m"
  run_auth "mutant-$1" MCL_JOB_CREDENTIALS_DIR="$TMPROOT/mutant-$1/runner_temp"
  SCRIPT="$SCRIPT_SAVED"
}
mutant env 'printf "GIT_CONFIG_COUNT=1\nGIT_CONFIG_KEY_0=credential.https://github.com/metacraft-labs/.helper\nGIT_CONFIG_VALUE_0=!f() { echo username=x-access-token; echo password=%s; }; f\nGIT_TERMINAL_PROMPT=0\n" "$GH_TOKEN" >>"$GITHUB_ENV"'
check "MUTANT: an exported job credential is caught" \
  "$(credential_for https://github.com/metacraft-labs/codetracer.git)" \
  "helper: x-access-token:$TOKEN"
mutant file 'printf "%s\n" "$GH_TOKEN" >"$MCL_JOB_CREDENTIALS_DIR/git-token"'
check "MUTANT: a token file left for later steps is caught" \
  "$(token_anywhere "$TMPROOT/mutant-file/runner_temp")" \
  "$TMPROOT/mutant-file/runner_temp/git-token"
mutant global 'git config --global credential.https://github.com/metacraft-labs/.helper "!f() { echo username=x-access-token; echo password=$GH_TOKEN; }; f"'
check "MUTANT: a credential in the global Git configuration is caught" \
  "$(credential_for https://github.com/metacraft-labs/codetracer.git)" \
  "helper: x-access-token:$TOKEN"

# ---------------------------------------------------------------------------
# Migration: a runner whose $HOME predates this change carries a live token in
# ~/.gitconfig. It must be evicted, or it keeps catching everything.
# ---------------------------------------------------------------------------
STALE_HOME="$TMPROOT/stale/home"
mkdir -p "$STALE_HOME"
HOME="$STALE_HOME" git config --global \
  url."https://x-access-token:ghs_STALEtokenFromAPreviousJob000000000@github.com/".insteadOf \
  "https://github.com/"
check "precondition: the stale rewrite is installed" \
  "$(HOME="$STALE_HOME" git config --global --get-regexp '^url\.' | grep -c 'x-access-token')" "1"
CASE_RC=0
: >"$TMPROOT/stale/env"
env -i PATH="$PATH" HOME="$STALE_HOME" RUNNER_TEMP="$TMPROOT/stale" GITHUB_ENV="$TMPROOT/stale/env" GH_TOKEN="$TOKEN" \
  bash "$SCRIPT" >"$TMPROOT/stale/out" 2>&1 || CASE_RC=$?
check "the run over a stale HOME still succeeds" "$CASE_RC" "0"
check "a stale credential-bearing rewrite from an earlier job is evicted" \
  "$(HOME="$STALE_HOME" git config --global --get-regexp '^url\.' 2>/dev/null |
    grep -c 'x-access-token')" "0"
if grep -rqF "ghs_STALEtokenFromAPreviousJob000000000" "$STALE_HOME" 2>/dev/null; then
  bad "the stale token is gone from ~/.gitconfig"
else
  ok "the stale token is gone from ~/.gitconfig"
fi

# The same migration for the OTHER credential shape a reused home carries: an
# owner-scoped `http.<url>.extraHeader` holding an earlier job's token. Left in
# place it is combined with the header emitted above -- two `Authorization`
# headers at the same URL (GitHub: 400), or a narrower one that wins the match
# outright (GitHub: 401). The wire-level proof of both is in
# git-auth/authenticated-clone-test.sh section 9; this pins the setup-nix path.
XH_HOME="$TMPROOT/stale-xh/home"
mkdir -p "$XH_HOME"
XH_STALE="ghs_STALEheaderFromAPreviousJob0000000000"
HOME="$XH_HOME" git config --file "$XH_HOME/.gitconfig" \
  http."https://github.com/metacraft-labs/".extraheader "AUTHORIZATION: basic $XH_STALE"
HOME="$XH_HOME" git config --file "$XH_HOME/.gitconfig" \
  http."https://github.com/metacraft-labs/codetracer.git/".extraHeader "AUTHORIZATION: basic $XH_STALE"
HOME="$XH_HOME" git config --file "$XH_HOME/.gitconfig" \
  http."https://gitlab.com/".extraheader "X-Not-Ours: keep"
HOME="$XH_HOME" git config --file "$XH_HOME/.gitconfig" core.autocrlf false
CASE_RC=0
: >"$TMPROOT/stale-xh/env"
env -i PATH="$PATH" HOME="$XH_HOME" RUNNER_TEMP="$TMPROOT/stale-xh" GITHUB_ENV="$TMPROOT/stale-xh/env" GH_TOKEN="$TOKEN" \
  bash "$SCRIPT" >"$TMPROOT/stale-xh/out" 2>&1 || CASE_RC=$?
check "the run over a home with stale extraheaders succeeds" "$CASE_RC" "0"
check "every stale github.com extraheader is evicted from ~/.gitconfig" \
  "$(git config --file "$XH_HOME/.gitconfig" --list --name-only | grep -ci '^http\.https://github\.com/.*\.extraheader$')" "0"
check "an extraheader for another host is left alone" \
  "$(git config --file "$XH_HOME/.gitconfig" http."https://gitlab.com/".extraheader)" "X-Not-Ours: keep"
check "unrelated settings are left alone" \
  "$(git config --file "$XH_HOME/.gitconfig" core.autocrlf)" "false"
check "the eviction is reported by count" \
  "$(grep -c 'evicted 2 stale credential header(s) from .*; 0 left' "$TMPROOT/stale-xh/out")" "1"
check "the stale value is never printed" \
  "$(grep -cF "$XH_STALE" "$TMPROOT/stale-xh/out" || true)" "0"
# The narrower `.../codetracer.git/` key would otherwise win this URL outright.
check "no stale header, and no credential at all, is in effect for an own-org repo" \
  "$(CASE_HOME="$XH_HOME" CASE_ENV="$TMPROOT/stale-xh/env" credential_for \
    https://github.com/metacraft-labs/codetracer.git)" ""

# Re-running in the same HOME must not accumulate duplicate rewrite values.
env -i PATH="$PATH" HOME="$STALE_HOME" RUNNER_TEMP="$TMPROOT/stale" GITHUB_ENV="$TMPROOT/stale/env" GH_TOKEN="$TOKEN" \
  bash "$SCRIPT" >/dev/null 2>&1
check "re-running does not duplicate the scheme rewrites" \
  "$(HOME="$STALE_HOME" git config --global --get-all url."https://github.com/".insteadOf | wc -l | tr -d ' ')" "2"

# ---------------------------------------------------------------------------
# Static contracts over action.yml — the wiring the suite above cannot see.
# ---------------------------------------------------------------------------
if [[ -f $ACTION_YML ]]; then
  # The defect in one line. A credential-bearing rewrite anywhere in the action
  # re-globalises the token no matter what this script does.
  check "action.yml installs no credential-bearing url rewrite" \
    "$(grep -c 'x-access-token:\${{' "$ACTION_YML")" "0"
  check "action.yml has no catch-all insteadOf for https://github.com/" \
    "$(grep -c 'insteadOf "https://github.com/"' "$ACTION_YML")" "0"
  # gh-token is ignored: its value reaches no step, by `env:`, `with:` or
  # interpolation. Only whether one was passed is read, to warn.
  check "action.yml hands the gh-token value to no step" \
    "$(grep -cE 'inputs\.gh-token[[:space:]]*\}\}' "$ACTION_YML")" "0"
  check "action.yml reads only whether gh-token was passed" \
    "$(grep -c 'inputs\.gh-token' "$ACTION_YML")" \
    "$(grep -cE "inputs\.gh-token != ''" "$ACTION_YML")"
  check "action.yml delegates git auth to configure-git-auth.sh" \
    "$(grep -cE '^[[:space:]]*run:.*configure-git-auth\.sh' "$ACTION_YML")" "1"
else
  bad "action.yml is present next to this suite"
fi

echo
echo "assertions: $((PASS + FAIL))  pass: $PASS  fail: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  echo "configure-git-auth: CONTRACTS BROKEN." >&2
  exit 1
fi
echo "configure-git-auth: all contracts hold."

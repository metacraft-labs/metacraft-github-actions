#!/usr/bin/env bash
#
# authenticated-clone-test.sh — contract suite for git-auth/, i.e. for how
# `clone-repo` and `clone-siblings` hand a CI GitHub token to git.
#
# WHY THESE ASSERTIONS AND NOT CHEAPER ONES
# -----------------------------------------
# The cheap way to test a git credential is to ask git's own matchers what they
# would do: `git config --get-urlmatch`, `git ls-remote --get-url`. That is what
# `setup-nix/configure-git-auth-test.sh` does, correctly, because the thing it
# guards IS a piece of configuration.
#
# It is not enough here, and the reason is on the record: the first version of
# that suite passed unchanged against the unfixed action, because
# `--get-urlmatch` cannot see a credential smuggled into a URL. Right answer,
# wrong reason. The defect this suite guards has exactly that shape — a token
# inside `https://x-access-token:...@github.com/...` — so asking a matcher would
# reproduce the same false pass.
#
# So this suite does not ask. It stands up a REAL git server over HTTP
# (`git http-backend`, the CGI that ships with git, behind
# ./git-http-auth-server.py), serves real repositories from it, requires HTTP
# Basic authentication on one owner's path prefix and not another's, and makes
# the real `authenticated-clone.sh` clone through it. The server journals, per
# request, whether a credential arrived and whether it matched. The assertions
# read that journal and the resulting clone on disk. Both directions —
# "authentication still works" and "the credential is nowhere it should not be" —
# are observed rather than modelled.
#
# MUTATION-VERIFIED. Several assertions are paired with a deliberate
# reproduction of the code they replaced (`legacy_clone`, the shape on `main`:
# a token in the clone URL plus a catch-all `insteadOf` in the clone's own
# `.git/config`). The suite asserts the detector fires on that shape and stays
# quiet on the new one. An assertion nobody has ever seen fail is a comment.
#
# NO MOCKS. Real git, real HTTP, real submodules, real nested submodules. The
# only synthetic thing is the token, which is a constant that is not a
# credential to anything — the same convention `configure-git-auth-test.sh`
# already uses. Nothing in this suite prints it.
#
# Run: bash git-auth/authenticated-clone-test.sh
set -uo pipefail

# Optional genuine interpreter path for native Windows NuGet Python.
# Unix callers retain the original python3 selection; no executable alias.
TEST_PYTHON="${MCL_TEST_PYTHON_EXECUTABLE:-python3}"
if [[ -n "${MCL_TEST_PYTHON_EXECUTABLE:-}" ]]; then
  case "$TEST_PYTHON" in
    /* | [A-Za-z]:/*) ;;
    *) printf '%s\n' 'Explicit test Python must be an absolute executable' >&2; exit 1 ;;
  esac
  if [[ ! -f "$TEST_PYTHON" || ! -x "$TEST_PYTHON" || -L "$TEST_PYTHON" ]]; then
    printf '%s\n' 'Explicit test Python is not a regular executable' >&2
    exit 1
  fi
  if ! "$TEST_PYTHON" -B -I -c 'import sys; sys.exit(0 if sys.version_info.major == 3 else 1)'; then
    printf '%s\n' 'Explicit test Python is not Python 3' >&2
    exit 1
  fi
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIB="$HERE/scoped-git-auth.sh"
CLONE="$HERE/authenticated-clone.sh"
SERVER="$HERE/git-http-auth-server.py"

for f in "$LIB" "$CLONE" "$SERVER"; do
  [[ -f $f ]] || {
    echo "authenticated-clone-test: cannot find $f" >&2
    exit 2
  }
done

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
assert() { # <desc> <0/1>
  if [[ $2 == 0 ]]; then ok "$1"; else bad "$1"; fi
}

TMPROOT="$(mktemp -d)"
SRV_PID=""
cleanup() {
  # By PID, recorded when this suite started it. Never by name pattern: this
  # repo's suites run on shared self-hosted runners carrying other people's
  # jobs, and a `pkill -f python3` would take them with it.
  [[ -n $SRV_PID ]] && kill "$SRV_PID" 2>/dev/null
  rm -rf "$TMPROOT"
}
trap cleanup EXIT

# A constant shaped like a GitHub App installation token so a substring search
# for it cannot match ordinary text. It authenticates nothing.
TOKEN="ghs_TESTONLYnotarealtoken0000000000000000"
printf '%s' "$TOKEN" >"$TMPROOT/token"

# ---------------------------------------------------------------------------
# Fixtures: four repositories, two of them reachable only through a submodule.
#
# This is the codetracer shape on purpose, because preserving it is a hard
# requirement: `codetracer` has a PRIVATE submodule (`libs/tree-sitter-nim`)
# inside a public repository, and `codetracer-native-backend` clones and then
# recurses into a private `codetracer-rr`. Both spellings that appear in this
# org's `.gitmodules` files are exercised — scp-style `git@github.com:` at the
# first level and `ssh://git@github.com/` at the second — because the ssh
# spellings are the ones that only work if the credential-free `insteadOf`
# rewrites travel with the credential.
# ---------------------------------------------------------------------------
SRV="$TMPROOT/srv"
mkdir -p "$SRV/metacraft-labs" "$SRV/third-party"

git_q() { git "$@" >/dev/null 2>&1; }

# `mk_repo <bare> [<gitmodules-content> <submodule-path> <submodule-sha>]`
mk_repo() {
  local bare="$1" gm="${2:-}" sub_path="${3:-}" sub_sha="${4:-}"
  local work="$TMPROOT/build/${bare//\//_}"
  git_q init --bare -b main "$SRV/$bare"
  mkdir -p "$work"
  git_q -C "$work" init -b main .
  printf 'content of %s\n' "$bare" >"$work/README"
  git_q -C "$work" add README
  if [[ -n $gm ]]; then
    printf '%s' "$gm" >"$work/.gitmodules"
    git_q -C "$work" add .gitmodules
    # A gitlink cannot be created by `submodule add` here: the URL in
    # `.gitmodules` is a github.com URL that does not exist. Write the index
    # entry directly, which is what a gitlink is.
    git -C "$work" update-index --add --cacheinfo "160000,$sub_sha,$sub_path" >/dev/null 2>&1
  fi
  git -C "$work" -c user.name=t -c user.email=t@t commit -qm init >/dev/null 2>&1
  git_q -C "$work" push "$SRV/$bare" main
  git -C "$work" rev-parse HEAD
}

DEEP_SHA="$(mk_repo metacraft-labs/deep.git)"
TSN_SHA="$(mk_repo metacraft-labs/tree-sitter-nim.git \
  '[submodule "deep"]
  path = deep
  url = ssh://git@github.com/metacraft-labs/deep.git
' deep "$DEEP_SHA")"
HOST_SHA="$(mk_repo metacraft-labs/host.git \
  '[submodule "libs/tree-sitter-nim"]
  path = libs/tree-sitter-nim
  url = git@github.com:metacraft-labs/tree-sitter-nim.git
' libs/tree-sitter-nim "$TSN_SHA")"
THIRD_SHA="$(mk_repo third-party/dep.git)"

# ---------------------------------------------------------------------------
# The server. `/metacraft-labs/` requires the credential; `/third-party/` does
# not, and journals whether one turned up anyway.
# ---------------------------------------------------------------------------
JOURNAL="$TMPROOT/journal"
# One line per request: how many Authorization headers arrived, and the path.
AUTH_COUNTS="$TMPROOT/auth-counts"
# The HTTP route is not a filesystem path. Preserve inherited MSYS argument
# policy and exclude only this named route argument for the native server.
_server_arg_conv_excl="${MSYS2_ARG_CONV_EXCL:-}"
if [[ "$_server_arg_conv_excl" != "*" ]]; then
  _server_arg_conv_excl="${_server_arg_conv_excl:+$_server_arg_conv_excl;}--auth-prefix="
fi
MSYS2_ARG_CONV_EXCL="$_server_arg_conv_excl" \
  "$TEST_PYTHON" "$SERVER" --root "$SRV" --journal "$JOURNAL" \
  --auth-prefix=/metacraft-labs/ --auth-file "$TMPROOT/token" \
  --header-count-journal "$AUTH_COUNTS" \
  >"$TMPROOT/port" 2>"$TMPROOT/server.err" &
SRV_PID=$!
for _ in $(seq 1 100); do
  [[ -s $TMPROOT/port ]] && break
  sleep 0.1
done
PORT=""
_port_tag=""
_port_extra=""
_port_complete=0
if IFS=' ' read -r _port_tag PORT _port_extra <"$TMPROOT/port"; then
  _port_complete=1
  PORT="${PORT%$'\r'}"
fi
[[ "$_port_complete" == 1 && "$_port_tag" == PORT && -z "$_port_extra" && "$PORT" =~ ^[0-9]{1,5}$ ]] \
  && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || {
  echo "authenticated-clone-test: server did not start" >&2
  cat "$TMPROOT/server.err" >&2
  exit 2
}
BASE="http://127.0.0.1:${PORT}/"

journal_verdicts() { # <path-substring> -> the verdicts recorded for it
  local want="$1" v p
  while read -r v p; do
    case "$p" in *"$want"*) printf '%s\n' "$v" ;; esac
  done <"$JOURNAL"
}

# ---------------------------------------------------------------------------
# `credential_files <dir>` — an INDEPENDENT search for the credential on disk.
#
# Deliberately not the walker inside authenticated-clone.sh: a check that shares
# its implementation with the thing it checks agrees with it by construction,
# including about what it forgot to look at. This one greps the whole tree,
# working files and git objects alike, and reports only file names.
# ---------------------------------------------------------------------------
credential_files() {
  local dir="$1"
  [[ -d $dir ]] || return 0
  grep -rlF "$TOKEN" "$dir" 2>/dev/null
  grep -rlF "x-access-token" "$dir" 2>/dev/null
}

# A sandbox HOME with a `credential.helper`, and system/global config
# neutralised. Both halves are load-bearing, and the second one was found the
# hard way.
#
# WHY A SANDBOX HOME. Running these clones against the developer's real HOME
# lets the machine answer for the code. It is not hypothetical: the first run of
# this suite passed a negative contract for the wrong reason because a globally
# configured `credential.helper = store` had captured the credential from the
# EARLIER `legacy_clone` (a URL carries userinfo, git calls `credential approve`
# on success, the helper writes it to `~/.git-credentials`) and then handed it
# back for a later clone that was supposed to be unauthenticated. That is the
# same class of contamination that made `configure-git-auth-test.sh`'s first CI
# run answer from the checkout's own header. It also means the suite had written
# its token into the developer's credential store, which is the sort of thing a
# test fixture must never do to the machine it runs on.
#
# WHY A HELPER IS CONFIGURED IN THE SANDBOX ANYWAY. Because that capture is a
# real, unlisted property of the shape being removed — a FOURTH place the old
# code persisted the token, alongside the clone URL, the `.git/config` and the
# submodule `.git/config`s — and it is worth an assertion of its own (below).
#
# The legacy mutation gets a SEPARATE sandbox. Once it runs, the helper holds a
# credential for the test server, and every later "this must be unauthenticated"
# assertion would answer from the store instead of from the code — which is the
# exact failure this isolation exists to prevent, reintroduced by the fixture.
SANDBOX="$TMPROOT/home"
SANDBOX_LEGACY="$TMPROOT/home-legacy"
mkdir -p "$SANDBOX" "$SANDBOX_LEGACY"
git config --file "$SANDBOX/.gitconfig" credential.helper store
git config --file "$SANDBOX_LEGACY/.gitconfig" credential.helper store

# `sandboxed <cmd...>` — run with the machine's git configuration out of the
# way. The system config is neutralised; the sandbox's own `~/.gitconfig` is
# still read, because that is where the helper under test lives.
sandboxed() {
  env HOME="$SANDBOX" GIT_CONFIG_SYSTEM=/dev/null GIT_CEILING_DIRECTORIES="$TMPROOT" "$@"
}
sandboxed_legacy() {
  env HOME="$SANDBOX_LEGACY" GIT_CONFIG_SYSTEM=/dev/null GIT_CEILING_DIRECTORIES="$TMPROOT" "$@"
}

# `run_clone <name> <args...>` — the real thing: derive the scope with the real
# library, export it into the process, run the real clone script. Exactly what
# clone-repo/action.yml and clone-siblings/action.yml do.
run_clone() {
  local name="$1"
  shift
  CASE_OUT="$TMPROOT/$name.out"
  CASE_RC=0
  sandboxed \
    GH_TOKEN="$TOKEN" \
    GIT_AUTH_URL_BASE="$BASE" \
    TOKEN_OWNERS="${CASE_OWNERS:-metacraft-labs}" \
    SCOPED_GIT_AUTH_REWRITES=1 \
    bash -c '
      set -euo pipefail
      . "$1"; shift
      scoped_git_auth_build
      scoped_git_auth_export
      exec bash "$@"
    ' _ "$LIB" "$CLONE" "$@" >"$CASE_OUT" 2>&1 || CASE_RC=$?
}

# `legacy_clone <repo> <dest>` — the shape on `main`, reproduced so the
# detectors above can be shown to fire on it. This is the mutation.
legacy_clone() {
  local repo="$1" dest="$2"
  local tok="${BASE%%//*}//x-access-token:${TOKEN}@${BASE#*//}"
  rm -rf "$dest"
  sandboxed_legacy git clone --quiet --no-checkout "${tok}${repo}.git" "$dest" >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" fetch --quiet --depth 1 origin main >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" checkout --quiet --detach FETCH_HEAD >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" config --add url."$tok".insteadOf "${BASE}" >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" config --add url."$tok".insteadOf "git@github.com:" >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" config --add url."$tok".insteadOf "ssh://git@github.com/" >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" submodule update --init --recursive >/dev/null 2>&1
}

# ===========================================================================
# 1. The private clone, with submodules, at two levels of nesting.
# ===========================================================================
run_clone host --repo metacraft-labs/host --dest "$TMPROOT/host" \
  --rev "$HOST_SHA" --shallow --submodules

check "a private repo clones through the scoped header" "$CASE_RC" "0"
check "the private repo's content is there" \
  "$([[ -f $TMPROOT/host/README ]] && echo yes)" "yes"
check "a private scp-style submodule is checked out (codetracer libs/tree-sitter-nim)" \
  "$([[ -f $TMPROOT/host/libs/tree-sitter-nim/README ]] && echo yes)" "yes"
check "a private ssh:// NESTED submodule is checked out (native-backend -> rr)" \
  "$([[ -f $TMPROOT/host/libs/tree-sitter-nim/deep/README ]] && echo yes)" "yes"

# The wire, not the configuration: the server says a credential arrived and
# matched, for the superproject and for both submodules.
for repo in host tree-sitter-nim deep; do
  V="$(journal_verdicts "/metacraft-labs/${repo}.git/info/refs")"
  case "$V" in
  *ok*) ok "the server received a matching credential for ${repo}" ;;
  *) bad "the server received a matching credential for ${repo}" "journal said: ${V:-<nothing>}" ;;
  esac
  case "$V" in
  *none* | *mismatch*) bad "no unauthenticated attempt was made for ${repo}" "journal said: $V" ;;
  *) ok "no unauthenticated attempt was made for ${repo}" ;;
  esac
done

# ===========================================================================
# 2. Nothing was written down. This is the defect.
# ===========================================================================
FOUND="$(credential_files "$TMPROOT/host" | while IFS= read -r f; do printf '%s ' "${f#"$TMPROOT/host/"}"; done)"
check "no credential anywhere under the clone, submodules included" "$FOUND" ""

check ".git/config records a credential-free remote" \
  "$(git -C "$TMPROOT/host" config --get remote.origin.url)" \
  "${BASE}metacraft-labs/host.git"
check "no url.*.insteadOf was written into the clone at all" \
  "$({ git -C "$TMPROOT/host" config --local --name-only --get-regexp '^url\.' 2>/dev/null || true; } | grep -c . || true)" "0"
check "no extraheader was written into the clone" \
  "$({ git -C "$TMPROOT/host" config --local --name-only --get-regexp '^http\..*extraheader$' 2>/dev/null || true; } | grep -c . || true)" "0"

# The FOURTH persistence channel, which neither the `setup-nix` change nor its
# rationale names: a credential carried in a URL is one git hands to `credential
# approve` after a successful fetch, so on any runner with a `credential.helper`
# — and this org's runners reuse $HOME — the old shape additionally wrote the
# App token into `~/.git-credentials`, where it survives the job under a name
# nobody greps for. `setup-nix` deliberately does not reset `credential.helper`
# (doing so would break consumers that authenticate through `gh auth
# setup-git`), so this is mitigated nowhere else; it is fixed only by keeping the
# credential out of the URL, which is what this change does.
#
# The sandbox HOME has `credential.helper = store` configured precisely so this
# is observable. It must be asserted BEFORE the mutation below, which is what
# makes it happen.
check "nothing was captured into ~/.git-credentials by a helper" \
  "$([[ -f $SANDBOX/.git-credentials ]] && grep -cF "$TOKEN" "$SANDBOX/.git-credentials" || echo 0)" "0"

# MUTATION. Same server, same repos, the shape this change removes. If the
# search above cannot tell the two apart, it is not testing anything.
legacy_clone metacraft-labs/host "$TMPROOT/legacy"

if [[ -f $SANDBOX_LEGACY/.git-credentials ]] && grep -qF "$TOKEN" "$SANDBOX_LEGACY/.git-credentials"; then
  ok "mutation: the URL shape DOES get captured by a credential helper"
else
  bad "mutation: the URL shape DOES get captured by a credential helper" \
    "nothing was stored, so the assertion above proves nothing"
fi
LEGACY_FOUND="$(credential_files "$TMPROOT/legacy" | grep -c . || true)"
if [[ $LEGACY_FOUND -gt 0 ]]; then
  ok "mutation: the same search DOES find the credential in the shape this replaces ($LEGACY_FOUND file(s))"
else
  bad "mutation: the same search DOES find the credential in the shape this replaces" \
    "it found nothing, so the assertion above proves nothing"
fi
check "mutation: the legacy clone also persisted a catch-all insteadOf" \
  "$({ git -C "$TMPROOT/legacy" config --local --name-only --get-regexp '^url\.' 2>/dev/null || true; } | grep -c . || true)" "3"

# ===========================================================================
# 3. Breadth: the credential does not attach to a third party.
# ===========================================================================
run_clone third --repo third-party/dep --dest "$TMPROOT/third" \
  --rev "$THIRD_SHA" --shallow
check "a repo outside the scope still clones (it is public)" "$CASE_RC" "0"
V="$(journal_verdicts "/third-party/dep.git")"
case "$V" in
*public-auth*) bad "no credential is sent to an owner outside the scope" "journal said: $V" ;;
"") bad "no credential is sent to an owner outside the scope" "the third party was never contacted" ;;
*) ok "no credential is sent to an owner outside the scope" ;;
esac

# An owner whose name merely starts with ours. GitHub owner names are
# first-come, so this is registerable by anyone. Git's own path match breaks on
# `/` and refuses it; this pins that behaviour, which the scope format depends
# on.
mkdir -p "$SRV/metacraft-labs-evil"
EVIL_SHA="$(mk_repo metacraft-labs-evil/x.git)"
run_clone evil --repo metacraft-labs-evil/x --dest "$TMPROOT/evil" \
  --rev "$EVIL_SHA" --shallow
V="$(journal_verdicts "/metacraft-labs-evil/x.git")"
case "$V" in
*public-auth*) bad "an owner prefixed by ours receives no credential" "journal said: $V" ;;
"") bad "an owner prefixed by ours receives no credential" "it was never contacted" ;;
*) ok "an owner prefixed by ours receives no credential" ;;
esac

# ===========================================================================
# 3b. THE MIRROR IMAGE, AND THE ONE THIS SUITE WAS MISSING: an IN-SCOPE repo
#     that the server never challenges must STILL receive the credential.
# ===========================================================================
#
# Every case above authenticates against `/metacraft-labs/`, which this server
# protects — so every one of them is a repo that answers 401. That is the
# PRIVATE shape, and it hid a defect for as long as this suite has existed,
# because git's behaviour differs on exactly the axis nothing here varied:
#
#   git does NOT preemptively send a URL's userinfo. It issues the first
#   `info/refs` request anonymously and attaches `Authorization` only after a
#   401. A private repo challenges, so a URL credential works. A PUBLIC repo
#   answers 200, so a URL credential is never sent at all and the whole clone
#   is anonymous — with the token sitting in the URL, looking authenticated.
#
# `reprobuild-provision` cloned its siblings with a URL credential and was
# therefore fetching the PUBLIC ones (`runquota`, `io-mon`, `codetracer`,
# `nim-stackable-hooks`) anonymously. Anonymous github.com traffic is
# rate-limited per IP and this org's ephemeral fleet shares one address, so
# those clones died with "GitHub is temporarily limiting some unauthenticated
# downloads" and exit 128, three seconds after a PRIVATE sibling in the same
# list had cloned fine with the same token. Nothing in the suite could see it:
# case 3 asserts the credential does NOT go to a public THIRD-PARTY repo, which
# is a different and also-correct property, and no case asked whether it DOES
# go to a public repo we own.
#
# An `http.<url>.extraHeader` is not conditional on being challenged — git
# attaches it to every request, including the first — which is precisely what
# makes it correct here and a URL credential wrong. This case observes that on
# the wire: the server records `public-auth` (a credential arrived at a path it
# does not protect) rather than `public-noauth`.
#
# `metacraft-labs-open` is outside the server's `--auth-prefix
# /metacraft-labs/` — git's path match breaks on `/`, which case 3's
# `metacraft-labs-evil` fixture already pins — so the server serves it
# publicly, with no 401, which is the whole point.
mkdir -p "$SRV/metacraft-labs-open"
OPEN_SHA="$(mk_repo metacraft-labs-open/pub.git)"

CASE_OWNERS=metacraft-labs-open \
  run_clone open --repo metacraft-labs-open/pub --dest "$TMPROOT/open" \
  --rev "$OPEN_SHA" --shallow
check "an in-scope PUBLIC repo clones" "$CASE_RC" "0"
V="$(journal_verdicts "/metacraft-labs-open/pub.git/info/refs")"
case "$V" in
*public-auth*) ok "an in-scope PUBLIC repo is fetched WITH the credential, unchallenged" ;;
"") bad "an in-scope PUBLIC repo is fetched WITH the credential, unchallenged" \
  "it was never contacted" ;;
*) bad "an in-scope PUBLIC repo is fetched WITH the credential, unchallenged" \
  "journal said: $V — the clone was ANONYMOUS. This is the reprobuild-provision defect: on a repo that never answers 401, the credential is not sent, and the fetch burns GitHub's per-IP anonymous budget." ;;
esac

# THE MUTATION. Without this, the assertion above could pass for a reason that
# has nothing to do with the code — and this is a suite whose own header records
# a previous case passing for the wrong reason. The shape being replaced is run
# against the SAME public repo, and must be seen to fail the same check.
legacy_clone metacraft-labs-open/pub "$TMPROOT/open-legacy"
V="$(journal_verdicts "/metacraft-labs-open/pub.git/info/refs")"
case "$V" in
*public-noauth*)
  ok "mutation: the URL-credential shape sends NOTHING to the same public repo"
  ;;
*)
  bad "mutation: the URL-credential shape sends NOTHING to the same public repo" \
    "journal said: ${V:-<nothing>} — no unauthenticated fetch was recorded, so the assertion above proves nothing"
  ;;
esac

# ===========================================================================
# 4. .gitmodules: normalised for Nix, and never carrying a credential.
# ===========================================================================
run_clone gm --repo metacraft-labs/host --dest "$TMPROOT/gm" \
  --rev "$HOST_SHA" --submodules --commit-https-gitmodules
check "the --commit-https-gitmodules path succeeds" "$CASE_RC" "0"
check "the worktree .gitmodules no longer has an scp-style URL" \
  "$(grep -c 'git@github\.com:' "$TMPROOT/gm/.gitmodules" || true)" "0"
check "the worktree .gitmodules was rewritten to the https base" \
  "$(grep -cF "${BASE}metacraft-labs/tree-sitter-nim.git" "$TMPROOT/gm/.gitmodules" || true)" "1"
# ...and the rewritten spelling is one that actually resolves. The point of the
# rewrite is that a fetcher which cannot apply `insteadOf` (Nix, via libgit2's
# git_submodule_resolve_url) can still reach the submodule; a file that is
# merely differently spelled would satisfy a grep and fail a fetch.
check "the rewritten submodule URL is fetchable" \
  "$([[ -f $TMPROOT/gm/libs/tree-sitter-nim/README ]] && echo yes)" "yes"
check "the COMMITTED .gitmodules carries no credential" \
  "$(git -C "$TMPROOT/gm" show HEAD:.gitmodules | grep -c 'x-access-token' || true)" "0"
check "the commit was actually made" \
  "$(git -C "$TMPROOT/gm" log -1 --format=%s)" "CI: rewrite submodule URLs to HTTPS"
FOUND="$(credential_files "$TMPROOT/gm" | grep -c . || true)"
check "no credential under the clone that committed .gitmodules" "$FOUND" "0"

# MUTATION of the refusal path. A `.gitmodules` that already carries a
# credential must abort the commit rather than write a secret into a git object,
# which is the one place a later push or a packed artifact carries it off the
# machine. Reachable, so tested.
POISON_SHA="$(mk_repo metacraft-labs/poison.git \
  "[submodule \"s\"]
  path = s
  url = https://x-access-token:${TOKEN}@github.com/metacraft-labs/deep.git
" s "$DEEP_SHA")"
run_clone poison --repo metacraft-labs/poison --dest "$TMPROOT/poison" \
  --rev "$POISON_SHA" --commit-https-gitmodules
check "a credential-bearing .gitmodules is refused, not committed" "$CASE_RC" "1"
check "...and the refusal names no credential" \
  "$(grep -cF "$TOKEN" "$CASE_OUT" || true)" "0"
check "...and nothing was committed" \
  "$(git -C "$TMPROOT/poison" log -1 --format=%s 2>/dev/null)" "init"

# ===========================================================================
# 5. `--shallow` is economical -- and the tree is unchanged by being so.
#
# WHY THIS IS ASSERTED AS AN ABSENT OBJECT AND NOT AS A BYTE COUNT. A byte
# threshold over a network is a measurement of the machine and the day: it
# drifts with the pack heuristics, the git version and how the fixture happens
# to delta-compress, and a test that fails on a fast laptop and passes in CI is
# worse than no test. So the fixture is built so the economy has a NAME. One
# early commit adds a large blob; a later commit deletes it; the pinned revision
# is after the deletion. That blob is therefore unreachable from the pin and
# reachable from history, which makes "did this transfer history?" a question
# with a yes/no answer: `git cat-file -e <blob>` in the resulting clone.
#
# The shape this replaces answered YES. It ran `git clone --no-checkout`, which
# has no `--depth`, no `--filter` and no `--single-branch`, so it downloaded the
# complete object graph; the `--depth 1` that followed was on a FETCH, which
# adds objects and subtracts none. The comment above it claimed the opposite.
# `legacy_shallow_clone` below is that shape, reproduced, so the assertion is
# shown to be capable of failing -- the same mutation convention section 2 uses.
# ===========================================================================

# A repository with real history: a big blob added early, deleted late.
# The blob's content is deterministic (a seeded PRNG) so its object id is
# stable, and incompressible enough that it cannot be delta'd into nothing.
HIST_WORK="$TMPROOT/build/history"
git_q init --bare -b main "$SRV/metacraft-labs/history.git"
mkdir -p "$HIST_WORK"
git_q -C "$HIST_WORK" init -b main .
"$TEST_PYTHON" -c "
import random, sys
r = random.Random(20260906)
sys.stdout.buffer.write(bytes(r.getrandbits(8) for _ in range(1 << 20)))
" >"$HIST_WORK/big.bin"
printf 'v1\n' >"$HIST_WORK/README"
git_q -C "$HIST_WORK" add big.bin README
git -C "$HIST_WORK" -c user.name=t -c user.email=t@t commit -qm "add big" >/dev/null 2>&1
BIG_BLOB="$(git -C "$HIST_WORK" rev-parse HEAD:big.bin)"
for n in 2 3 4 5; do
  printf 'v%s\n' "$n" >"$HIST_WORK/README"
  git_q -C "$HIST_WORK" add README
  git -C "$HIST_WORK" -c user.name=t -c user.email=t@t commit -qm "edit $n" >/dev/null 2>&1
done
git_q -C "$HIST_WORK" rm -q big.bin
git -C "$HIST_WORK" -c user.name=t -c user.email=t@t commit -qm "drop big" >/dev/null 2>&1
HIST_SHA="$(git -C "$HIST_WORK" rev-parse HEAD)"
git_q -C "$HIST_WORK" push "$SRV/metacraft-labs/history.git" main

# `legacy_shallow_clone <repo> <rev> <dest>` -- the `--shallow` arm as it was
# before this change, reproduced verbatim. THIS IS THE MUTATION.
#
# It authenticates the way `legacy_clone` above does, with the token in the URL,
# for the same reason: the point is to reproduce the OLD SHAPE, and reproducing
# it means getting a populated clone out of it. An unauthenticated attempt would
# produce an empty directory, and an empty directory holds no blob -- which
# would make the mutation assertion below pass for the wrong reason, the exact
# false-pass this suite's header is about. It runs in the LEGACY sandbox so the
# credential it stores cannot answer for a later assertion.
legacy_shallow_clone() {
  local repo="$1" rev="$2" dest="$3"
  local tok="${BASE%%//*}//x-access-token:${TOKEN}@${BASE#*//}"
  rm -rf "$dest"
  sandboxed_legacy git clone --no-checkout --quiet "${tok}${repo}.git" "$dest" >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" fetch --quiet --depth 1 origin "$rev" >/dev/null 2>&1
  sandboxed_legacy git -C "$dest" checkout --quiet --detach FETCH_HEAD >/dev/null 2>&1
}

has_object() { # <dir> <oid> -> yes/no
  if sandboxed git -C "$1" cat-file -e "$2" >/dev/null 2>&1; then echo yes; else echo no; fi
}
# `held_objects <dir>` -- how many objects the clone PHYSICALLY holds.
#
# Deliberately `count-objects`, not `rev-list --objects --all`. The two answer
# different questions and only one of them is "what did this transfer":
# `rev-list` measures REACHABILITY, and the shape this replaces ends with a
# `.git/shallow` grafting the history at the pinned revision, so `rev-list`
# reports the same small number for both shapes while one of them has the whole
# repository on disk. That is precisely the illusion the old comment traded on.
held_objects() { # <dir> -> loose + packed
  local loose packed k v
  loose=0
  packed=0
  while read -r k v; do
    case "$k" in
    count:) loose="$v" ;;
    in-pack:) packed="$v" ;;
    esac
  done < <(sandboxed git -C "$1" count-objects -v 2>/dev/null)
  echo "$((loose + packed))"
}
tree_id() { # <dir> -> the id of the checked-out tree
  sandboxed git -C "$1" rev-parse 'HEAD^{tree}' 2>/dev/null
}

run_clone hist --repo metacraft-labs/history --dest "$TMPROOT/hist" \
  --rev "$HIST_SHA" --shallow
check "the economical --shallow arm clones a pinned revision" "$CASE_RC" "0"
check "  and checks the revision out" \
  "$(sandboxed git -C "$TMPROOT/hist" rev-parse HEAD)" "$HIST_SHA"

legacy_shallow_clone metacraft-labs/history "$HIST_SHA" "$TMPROOT/hist-legacy"
# The mutation has to have WORKED to be worth comparing against. A legacy clone
# that silently produced nothing would satisfy every "fewer than" assertion
# below by being empty.
check "mutation: the shape this replaces produced a real clone" \
  "$(sandboxed_legacy git -C "$TMPROOT/hist-legacy" rev-parse HEAD 2>/dev/null)" "$HIST_SHA"

# THE PROPERTY. The blob is unreachable from the pinned revision, so an
# economical clone has no reason to hold it.
check "a blob deleted before the pinned revision is NOT transferred" \
  "$(has_object "$TMPROOT/hist" "$BIG_BLOB")" "no"
# MUTATION: the same probe on the shape this replaces. If this says "no", the
# assertion above is vacuous -- it would pass against the unfixed script.
check "mutation: the shape this replaces DID transfer it" \
  "$(has_object "$TMPROOT/hist-legacy" "$BIG_BLOB")" "yes"

NEW_OBJS="$(held_objects "$TMPROOT/hist")"
OLD_OBJS="$(held_objects "$TMPROOT/hist-legacy")"
check "strictly fewer objects than the shape this replaces" \
  "$((NEW_OBJS < OLD_OBJS))" "1"
# The fixture has six commits; the pinned revision needs one commit, one tree
# and one blob. Anything close to the legacy count would mean history came
# down anyway, so the margin is stated rather than left to "strictly fewer".
check "  and the reduction is history-sized, not incidental ($NEW_OBJS vs $OLD_OBJS)" \
  "$((OLD_OBJS - NEW_OBJS >= 10))" "1"

# ...and none of that changed the answer. Same tree id, and the working files
# are the ones the revision names.
check "the resulting tree is identical to the one the old shape produced" \
  "$(tree_id "$TMPROOT/hist")" "$(tree_id "$TMPROOT/hist-legacy")"
check "the working tree holds the pinned revision's content" \
  "$(cat "$TMPROOT/hist/README" 2>/dev/null)" "v5"
check "  and not the file the pinned revision deleted" \
  "$([[ -e $TMPROOT/hist/big.bin ]] && echo present || echo absent)" "absent"

# The economy must not have cost the credential contract, which is what the
# rest of this suite exists for. A private repo is still reached with a
# matching credential, and still writes nothing down.
V="$(journal_verdicts "/metacraft-labs/history.git/info/refs")"
case "$V" in
*ok*) ok "the economical arm still authenticates through the scoped header" ;;
*) bad "the economical arm still authenticates through the scoped header" "journal said: ${V:-<nothing>}" ;;
esac
check "the economical arm writes no credential to disk" \
  "$(credential_files "$TMPROOT/hist" | grep -c . || true)" "0"
check "  and records a credential-free remote" \
  "$(sandboxed git -C "$TMPROOT/hist" config --get remote.origin.url)" \
  "${BASE}metacraft-labs/history.git"

# ---------------------------------------------------------------------------
# 5b. The fallback, exercised for real: a server that will not serve an object
# by id.
#
# Asking for a revision by SHA is a server CAPABILITY. Protocol v2 always
# offers it; protocol v0 offers it only when the repository sets one of the
# `uploadpack.allow*SHA1InWant` switches. A server that does neither is not
# broken, it is old -- and `publish-workspace-lock` already treats exactly this
# case as "retry whole", which is the shape this fallback copies.
#
# NOT A MOCK. Both halves are real git: the served repository really does
# refuse unadvertised objects, and the client really does speak v0. Nothing
# about `authenticated-clone.sh` is stubbed, replaced or told it is under test;
# it discovers the refusal the same way it would against an old server.
git_q init --bare -b main "$SRV/metacraft-labs/oldserver.git"
git_q -C "$HIST_WORK" push "$SRV/metacraft-labs/oldserver.git" main
for k in allowAnySHA1InWant allowReachableSHA1InWant allowTipSHA1InWant; do
  git_q -C "$SRV/metacraft-labs/oldserver.git" config "uploadpack.${k}" false
done
# A revision that is NOT the branch tip, so it is not advertised and the
# refusal is reached rather than dodged.
OLD_SHA="$(git -C "$HIST_WORK" rev-parse 'HEAD~1')"

GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.version GIT_CONFIG_VALUE_0=0 \
  run_clone oldsrv --repo metacraft-labs/oldserver --dest "$TMPROOT/oldsrv" \
  --rev "$OLD_SHA" --shallow
check "a server that refuses an object-by-id request still yields a clone" "$CASE_RC" "0"
check "  at exactly the pinned revision" \
  "$(sandboxed git -C "$TMPROOT/oldsrv" rev-parse HEAD)" "$OLD_SHA"
check "  with the revision's content" \
  "$(cat "$TMPROOT/oldsrv/README" 2>/dev/null)" "v5"
# Non-vacuity: the fallback must have been REACHED. If the economical path had
# quietly succeeded here, the assertions above would pass without testing the
# fallback at all.
if grep -q "falling back to a whole-repository clone" "$TMPROOT/oldsrv.out"; then
  ok "  by taking the fallback, not by the economical path succeeding"
else
  bad "  by taking the fallback, not by the economical path succeeding" \
    "the run never reported a fallback: $(head -c 400 "$TMPROOT/oldsrv.out")"
fi
check "  and the degradation is not reported as an error" \
  "$(grep -c '::error::' "$TMPROOT/oldsrv.out" || true)" "0"
check "  and it still wrote no credential" \
  "$(credential_files "$TMPROOT/oldsrv" | grep -c . || true)" "0"

# ===========================================================================
# 6. Nothing the scripts print carries the credential.
# ===========================================================================
LEAKED=0
for f in "$TMPROOT"/*.out; do
  [[ -f $f ]] || continue
  grep -qF "$TOKEN" "$f" && LEAKED=1
done
assert "no output of any run in this suite contains the token" "$LEAKED"

# The failure path is where a diagnostic gets written without thinking. Force
# one: a private repo with the credential scoped to the wrong owner.
CASE_OWNERS="some-other-org" run_clone denied --repo metacraft-labs/host \
  --dest "$TMPROOT/denied" --rev "$HOST_SHA" --shallow
check "an out-of-scope private clone FAILS rather than hanging on a prompt" \
  "$([[ $CASE_RC -ne 0 ]] && echo failed)" "failed"
if grep -q "metacraft-labs is not one of them" "$TMPROOT/denied.out"; then
  ok "...naming the owner that was not covered"
else
  bad "...naming the owner that was not covered" "diagnostic: $(head -c 400 "$TMPROOT/denied.out")"
fi
if grep -q "token-owner" "$TMPROOT/denied.out"; then
  ok "...and naming the input that fixes it"
else
  bad "...and naming the input that fixes it" "the diagnostic did not mention token-owner"
fi
check "...without printing the token" "$(grep -cF "$TOKEN" "$TMPROOT/denied.out" || true)" "0"

# ===========================================================================
# 7. The scoping library's own contracts.
# ===========================================================================
lib_case() { # runs a snippet with the library sourced, prints its output
  env -i PATH="$PATH" HOME="$TMPROOT" GH_TOKEN="$TOKEN" bash -c "
    set -euo pipefail
    . '$LIB'
    $1
  " 2>&1
}

# Appending, not clobbering. A caller may run after `setup-nix` has already put
# its own numbered configuration into the job environment; renumbering from zero
# would silently drop it for every later step.
OUT="$(env -i PATH="$PATH" HOME="$TMPROOT" GH_TOKEN="$TOKEN" \
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="user.name" GIT_CONFIG_VALUE_0="pre-existing" \
  bash -c "
    set -euo pipefail
    . '$LIB'
    scoped_git_auth_build
    scoped_git_auth_export
    printf '%s|%s|%s\n' \"\$GIT_CONFIG_COUNT\" \"\$GIT_CONFIG_KEY_0\" \"\$GIT_CONFIG_KEY_1\"
  " 2>&1)"
check "export appends to a pre-existing GIT_CONFIG_COUNT" \
  "$OUT" "2|user.name|http.https://github.com/metacraft-labs/.extraHeader"

# An identical pair added twice makes git send the same Authorization header
# twice, which is a malformed request and not a doubly-authenticated one.
OUT="$(lib_case "
  scoped_git_auth_build
  scoped_git_auth_export
  scoped_git_auth_export
  printf '%s\n' \"\$GIT_CONFIG_COUNT\"
")"
check "exporting twice does not duplicate the header" "$OUT" "1"

# The base is a test knob, and an unconstrained one would be a way to redirect
# every clone in the org — with the credential scoped to follow it — by setting
# one environment variable.
OUT="$(env -i PATH="$PATH" HOME="$TMPROOT" GH_TOKEN="$TOKEN" \
  GIT_AUTH_URL_BASE="https://evil.example/" bash -c "
    . '$LIB'
    scoped_git_auth_build
  " 2>&1)"
RC=$?
check "a non-github, non-loopback URL base is refused" "$RC" "2"

check "no token means no credential, and that is not an error" \
  "$(env -i PATH="$PATH" HOME="$TMPROOT" bash -c "
    set -euo pipefail
    . '$LIB'
    SCOPED_GIT_AUTH_REWRITES=1 scoped_git_auth_build
    scoped_git_auth_export
    printf '%s\n' \"\$GIT_CONFIG_COUNT\"
  " 2>&1)" "2"

# The owner cross-check: the whole point of it is the message, so assert the
# message.
OUT="$(env -i PATH="$PATH" HOME="$TMPROOT" TOKEN_OWNERS="metacraft-labs" bash -c "
  . '$LIB'
  scoped_git_auth_require_covered 'clone-siblings' metacraft-labs blocksense-network
" 2>&1)"
RC=$?
check "an owner outside the token scope is refused" "$RC" "1"
case "$OUT" in
*blocksense-network*) ok "...naming the owner that is not covered" ;;
*) bad "...naming the owner that is not covered" "message: $OUT" ;;
esac
case "$OUT" in
*token-owner*) ok "...and naming the input that fixes it" ;;
*) bad "...and naming the input that fixes it" "message: $OUT" ;;
esac
OUT="$(env -i PATH="$PATH" HOME="$TMPROOT" TOKEN_OWNERS="metacraft-labs blocksense-network" bash -c "
  . '$LIB'
  scoped_git_auth_require_covered 'clone-siblings' metacraft-labs blocksense-network
" 2>&1)"
check "owners that agree are accepted silently" "$?|$OUT" "0|"

# ===========================================================================
# 8. Static contracts over the two action.yml files.
#
# These are what fail against `main` on inspection alone, and they are cheap
# enough to be worth pinning: the defect is a single grep-visible shape, and a
# future edit that reintroduces it should not need a server to be caught.
# ===========================================================================
for a in "$ROOT/clone-siblings/action.yml" "$ROOT/clone-repo/action.yml"; do
  n="$(basename "$(dirname "$a")")"
  check "$n/action.yml embeds no credential in a URL" \
    "$(grep -c 'x-access-token' "$a" || true)" "0"
  check "$n/action.yml has no catch-all insteadOf for https://github.com/" \
    "$(grep -c 'insteadOf "https://github.com/"' "$a" || true)" "0"
  # Interpolating a secret into a `run:` body bakes it into the command file
  # the runner writes to disk and executes. Every mention of the token input
  # must be a bare `KEY: ${{ ... }}` assignment on a line of its own.
  MENTIONS="$(grep -c 'inputs\.gh-token' "$a" || true)"
  ASSIGNMENTS="$(grep -cE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_-]*:[[:space:]]*\$\{\{[[:space:]]*inputs\.gh-token[[:space:]]*\}\}[[:space:]]*$' "$a" || true)"
  check "$n/action.yml never interpolates the token into a command" \
    "$((MENTIONS - ASSIGNMENTS))" "0"
  check "$n/action.yml hard-codes no GitHub owner in a clone URL" \
    "$(grep -c 'github\.com/metacraft-labs/' "$a" || true)" "0"
done

# The coupling from TASK 3, as wiring rather than as documentation: one input
# value reaches both the sibling remote and the token scope.
#
# Stated as an INVARIANT over every occurrence rather than as an expected
# count. It used to be "sibling-owner appears once, token-owner twice", which
# is a fact about how many steps the action happened to have: `setup-dev-env`
# now invokes `clone-siblings` a second time (the follow-on clone for whatever
# a repo's committed `repro.lock` could not supply), and a literal count failed
# on the addition of a step that was wired perfectly correctly. Worse, the
# count would have PASSED had that new step hard-coded an owner while an
# existing one was deleted. What the contract is actually about is that no
# occurrence anywhere in the file is fed from anything other than the single
# `token-owner` input — which is what these two check, at any number of steps.
DEV_ENV="$ROOT/setup-dev-env/action.yml"
count_owner_lines() { # <key> [--from-input]
  local key="$1"
  if [[ ${2:-} == "--from-input" ]]; then
    grep -cE "^[[:space:]]*${key}:[[:space:]]*\\\$\{\{[[:space:]]*inputs\.token-owner[[:space:]]*\}\}[[:space:]]*\$" "$DEV_ENV" || true
  else
    grep -cE "^[[:space:]]*${key}:" "$DEV_ENV" || true
  fi
}
# `token-owner:` also appears as the action's own input declaration, which is
# a `token-owner:` line that is not an assignment; the totals below therefore
# count only lines that assign a `${{ }}` expression.
count_owner_assignments() { # <key>
  grep -cE "^[[:space:]]*${1}:[[:space:]]*\\\$\{\{" "$DEV_ENV" || true
}

SIB_TOTAL="$(count_owner_assignments sibling-owner)"
SIB_FROM="$(count_owner_lines sibling-owner --from-input)"
check "setup-dev-env feeds every sibling-owner from token-owner" \
  "${SIB_FROM}/${SIB_TOTAL}" "${SIB_TOTAL}/${SIB_TOTAL}"
check "  and there is at least one to feed" "$((SIB_TOTAL > 0))" "1"

TOK_TOTAL="$(count_owner_assignments token-owner)"
TOK_FROM="$(count_owner_lines token-owner --from-input)"
check "setup-dev-env feeds every token-owner from the same input" \
  "${TOK_FROM}/${TOK_TOTAL}" "${TOK_TOTAL}/${TOK_TOTAL}"
# One for `setup-nix` (the job-wide Git credential scope) and one per
# `clone-siblings` invocation; fewer than two means the coupling is gone.
check "  and it reaches setup-nix as well as clone-siblings" "$((TOK_TOTAL >= 2))" "1"

# ===========================================================================
# 9. A stale credential header in the runner's PERSISTENT home.
#
# Self-hosted runners reuse $HOME across jobs, and some carry an
# `http.https://github.com/<owner>/.extraheader` an earlier job left in
# `~/.gitconfig`. Git combines it with the job's scoped header:
#
#   * at the SAME URL both are sent, and GitHub answers
#     `Duplicate header: "Authorization"` / 400 (m3-mcl-006);
#   * at a NARROWER URL the stale one wins the longest-prefix match, so the
#     fresh credential is never sent and GitHub answers 401 (m3-mcl-005).
#
# `scoped_git_auth_build` evicts these before anything uses the credential.
# Each case runs twice: once with the eviction stubbed out -- the code before
# the fix, which must FAIL here or the case proves nothing -- and once as
# shipped. Both arms count the headers on the wire.
# ===========================================================================
STALE_TOKEN="ghs_STALEtokenFromAPreviousJob00000000000"
STALE_B64="$(printf 'x-access-token:%s' "$STALE_TOKEN" | base64 | tr -d '\r\n')"

# `stale_clone <name> <home> <control|fixed>` -- the real library and the real
# clone script, as run_clone does, in a HOME of the caller's making.
stale_clone() {
  local name="$1" home="$2" arm="$3"
  CASE_OUT="$TMPROOT/$name.out"
  CASE_RC=0
  CASE_FROM="$(wc -l <"$AUTH_COUNTS" | tr -d ' ')"
  CASE_JFROM="$(wc -l <"$JOURNAL" | tr -d ' ')"
  rm -rf "${TMPROOT:?}/${name:?}.clone"
  env -i PATH="$PATH" HOME="$home" GIT_CONFIG_SYSTEM=/dev/null \
    GIT_CEILING_DIRECTORIES="$TMPROOT" \
    GH_TOKEN="$TOKEN" GIT_AUTH_URL_BASE="$BASE" TOKEN_OWNERS=metacraft-labs \
    ARM="$arm" \
    bash -c '
      set -euo pipefail
      . "$1"; shift
      if [[ $ARM == control ]]; then
        scoped_git_auth_evict_stale_home_headers() { :; }
      fi
      scoped_git_auth_build
      scoped_git_auth_export
      exec bash "$@"
    ' _ "$LIB" "$CLONE" --repo metacraft-labs/host --dest "$TMPROOT/$name.clone" \
    --rev "$HOST_SHA" --shallow >"$CASE_OUT" 2>&1 || CASE_RC=$?
}
# Requests this case made: the header counts, and the verdicts.
case_counts() { tail -n +"$((CASE_FROM + 1))" "$AUTH_COUNTS" | while read -r n _; do printf '%s ' "$n"; done; }
case_verdicts() { tail -n +"$((CASE_JFROM + 1))" "$JOURNAL" | while read -r v _; do printf '%s ' "$v"; done; }

# A poisoned home: the stale header at the scope's own URL (spelled
# `extraHeader`, the case this repo writes), next to keys that must survive --
# an unrelated setting, a non-credential key in the SAME http section, and an
# extraheader for a different host, which is not ours to touch.
poison_home() { # <home>
  local home="$1"
  rm -rf "$home"
  mkdir -p "$home"
  git config --file "$home/.gitconfig" user.name "Runner Keep"
  git config --file "$home/.gitconfig" "http.${BASE}metacraft-labs/.extraHeader" \
    "AUTHORIZATION: basic ${STALE_B64}"
  git config --file "$home/.gitconfig" "http.${BASE}metacraft-labs/.postBuffer" 524288000
  git config --file "$home/.gitconfig" "http.https://example.invalid/.extraheader" \
    "X-Unrelated: keep-me"
}

# --- 9a. same URL: two headers -> 400 -------------------------------------
poison_home "$TMPROOT/stale-dup-control"
stale_clone stale-dup-control "$TMPROOT/stale-dup-control" control
check "CONTROL: without the eviction, the clone fails" "$((CASE_RC != 0))" "1"
case "$(case_counts)" in
*2*) ok "CONTROL: without the eviction, git sends 2 Authorization headers" ;;
*) bad "CONTROL: without the eviction, git sends 2 Authorization headers" "counts: $(case_counts)" ;;
esac
case "$(case_verdicts)" in
*duplicate*) ok "CONTROL: the server refuses the duplicate header, as GitHub does" ;;
*) bad "CONTROL: the server refuses the duplicate header, as GitHub does" "verdicts: $(case_verdicts)" ;;
esac

H="$TMPROOT/stale-dup-fixed"
poison_home "$H"
stale_clone stale-dup-fixed "$H" fixed
check "a stale same-URL header in ~/.gitconfig no longer breaks the clone" "$CASE_RC" "0"
check "every request carried exactly one Authorization header" \
  "$(case_counts | tr ' ' '\n' | sort -u | tr -d '\n')" "1"
case "$(case_verdicts)" in
*duplicate* | *mismatch* | *none*) bad "the fresh credential authenticated" "verdicts: $(case_verdicts)" ;;
*ok*) ok "the fresh credential authenticated" ;;
*) bad "the fresh credential authenticated" "verdicts: $(case_verdicts)" ;;
esac
check "the stale header is gone from ~/.gitconfig" \
  "$(git config --file "$H/.gitconfig" --get-all "http.${BASE}metacraft-labs/.extraheader" | wc -l | tr -d ' ')" "0"
check "an unrelated key is preserved" \
  "$(git config --file "$H/.gitconfig" user.name)" "Runner Keep"
check "a non-credential key in the same http section is preserved" \
  "$(git config --file "$H/.gitconfig" "http.${BASE}metacraft-labs/.postBuffer")" "524288000"
check "an extraheader for another host is preserved" \
  "$(git config --file "$H/.gitconfig" "http.https://example.invalid/.extraheader")" "X-Unrelated: keep-me"
check "the eviction names the key it removed" \
  "$(grep -cF "removed stale 'http.${BASE}metacraft-labs/.extraheader'" "$CASE_OUT")" "1"
check "the eviction reports its count" \
  "$(grep -cF "evicted 1 stale credential header(s) from $H/.gitconfig; 0 left" "$CASE_OUT")" "1"
check "...and never prints the stale value" \
  "$(grep -cF -e "$STALE_TOKEN" -e "$STALE_B64" "$CASE_OUT" || true)" "0"
check "...nor the job's token" "$(grep -cF "$TOKEN" "$CASE_OUT" || true)" "0"

# --- 9b. narrower URL, in the XDG file: stale header wins -> refused -------
# The XDG global file is read by git exactly like ~/.gitconfig, and
# `git config --global` would not have edited it while ~/.gitconfig exists.
xdg_poison() { # <home>
  local home="$1"
  rm -rf "$home"
  mkdir -p "$home/.config/git"
  git config --file "$home/.gitconfig" user.name "Runner Keep"
  git config --file "$home/.config/git/config" \
    "http.${BASE}metacraft-labs/host.git/.extraheader" "AUTHORIZATION: basic ${STALE_B64}"
}
xdg_poison "$TMPROOT/stale-xdg-control"
stale_clone stale-xdg-control "$TMPROOT/stale-xdg-control" control
check "CONTROL: a narrower stale header makes the clone fail" "$((CASE_RC != 0))" "1"
case "$(case_verdicts)" in
*mismatch*) ok "CONTROL: the stale credential replaced the fresh one on the wire" ;;
*) bad "CONTROL: the stale credential replaced the fresh one on the wire" "verdicts: $(case_verdicts)" ;;
esac

H="$TMPROOT/stale-xdg-fixed"
xdg_poison "$H"
stale_clone stale-xdg-fixed "$H" fixed
check "a narrower stale header in the XDG global file no longer breaks the clone" "$CASE_RC" "0"
case "$(case_verdicts)" in
*mismatch* | *duplicate* | *none*) bad "...and the fresh credential is what arrived" "verdicts: $(case_verdicts)" ;;
*ok*) ok "...and the fresh credential is what arrived" ;;
*) bad "...and the fresh credential is what arrived" "verdicts: $(case_verdicts)" ;;
esac
check "the emptied [http] section is removed from the XDG file" \
  "$(git config --file "$H/.config/git/config" --list --name-only | wc -l | tr -d ' ')" "0"
check "the home .gitconfig is left as it was" \
  "$(git config --file "$H/.gitconfig" user.name)" "Runner Keep"

# --- 9c. a clean home is not touched, and nothing is said about it --------
H="$TMPROOT/stale-clean"
rm -rf "$H"
mkdir -p "$H"
git config --file "$H/.gitconfig" user.name "Runner Keep"
cp "$H/.gitconfig" "$TMPROOT/stale-clean.before"
stale_clone stale-clean "$H" fixed
check "a clean home still clones" "$CASE_RC" "0"
check "a clean home's ~/.gitconfig is byte-identical afterwards" \
  "$(cmp -s "$TMPROOT/stale-clean.before" "$H/.gitconfig" && echo same)" "same"
check "a clean home produces no eviction log" "$(grep -c 'evicted\|removed stale' "$CASE_OUT" || true)" "0"

# ===========================================================================
# 10. A credential header INHERITED from an earlier step of the same job.
#
# `setup-nix` emits the job's credential into `$GITHUB_ENV` as
# GIT_CONFIG_KEY_0 = http.https://github.com/<owner>/.extraHeader. A later
# step that clones (setup-reprobuild, reprobuild-provision, clone-siblings,
# clone-repo) builds the same scope again, often with a DIFFERENT token --
# setup-dev-env hands those steps the credential broker's fresher one -- and
# exports it. The export used to skip only an identical key AND value, so it
# appended a second header for the same URL, git sent both, and GitHub refused
# every request with `Duplicate header: "Authorization"` / HTTP 400.
#
# The control arm runs that previous export (`legacy_export`, reproduced
# below); it must fail here or the case proves nothing. Both arms count the
# headers on the wire.
# ===========================================================================
EARLIER_TOKEN="ghs_EARLIERtokenFromSetupNix0000000000000"
EARLIER_B64="$(printf 'x-access-token:%s' "$EARLIER_TOKEN" | base64 | tr -d '\r\n')"
LEGACY_EXPORT="$TMPROOT/legacy-export.sh"
# The export as it was before the replace rule: append, skipping only exact
# duplicates. This is the mutation.
cat >"$LEGACY_EXPORT" <<'LEGACY'
scoped_git_auth_export() {
  local n="${GIT_CONFIG_COUNT:-0}" i key value j have kn vn
  for ((i = 0; i < ${#SCOPED_GIT_AUTH_PAIRS[@]}; i += 2)); do
    key="${SCOPED_GIT_AUTH_PAIRS[i]}"
    value="${SCOPED_GIT_AUTH_PAIRS[i + 1]}"
    have=0
    for ((j = 0; j < n; j++)); do
      kn="GIT_CONFIG_KEY_${j}"
      vn="GIT_CONFIG_VALUE_${j}"
      if [[ ${!kn-} == "$key" && ${!vn-} == "$value" ]]; then
        have=1
        break
      fi
    done
    [[ $have == 1 ]] && continue
    printf -v "GIT_CONFIG_KEY_${n}" '%s' "$key"
    printf -v "GIT_CONFIG_VALUE_${n}" '%s' "$value"
    export "GIT_CONFIG_KEY_${n}" "GIT_CONFIG_VALUE_${n}"
    n=$((n + 1))
  done
  export GIT_CONFIG_COUNT="$n"
  export GIT_TERMINAL_PROMPT=0
}
LEGACY

# `inherited_clone <name> <control|fixed> <env assignments...>` -- the real
# library and the real clone script, as stale_clone does, in a clean HOME,
# with the given numbered configuration already in the environment (what the
# runner hands a step after an earlier step wrote `$GITHUB_ENV`).
inherited_clone() {
  local name="$1" arm="$2"
  shift 2
  CASE_OUT="$TMPROOT/$name.out"
  CASE_RC=0
  CASE_FROM="$(wc -l <"$AUTH_COUNTS" | tr -d ' ')"
  CASE_JFROM="$(wc -l <"$JOURNAL" | tr -d ' ')"
  rm -rf "${TMPROOT:?}/${name:?}.clone" "${TMPROOT:?}/${name:?}.home"
  mkdir -p "$TMPROOT/$name.home"
  env -i PATH="$PATH" HOME="$TMPROOT/$name.home" GIT_CONFIG_SYSTEM=/dev/null \
    GIT_CEILING_DIRECTORIES="$TMPROOT" \
    GH_TOKEN="$TOKEN" GIT_AUTH_URL_BASE="$BASE" TOKEN_OWNERS=metacraft-labs \
    ARM="$arm" LEGACY_EXPORT="$LEGACY_EXPORT" "$@" \
    bash -c '
      set -euo pipefail
      . "$1"; shift
      if [[ $ARM == control ]]; then
        . "$LEGACY_EXPORT"
      fi
      scoped_git_auth_build
      scoped_git_auth_export
      exec bash "$@"
    ' _ "$LIB" "$CLONE" --repo metacraft-labs/host --dest "$TMPROOT/$name.clone" \
    --rev "$HOST_SHA" --shallow >"$CASE_OUT" 2>&1 || CASE_RC=$?
}
INHERITED_ENV=(
  GIT_CONFIG_COUNT=1
  "GIT_CONFIG_KEY_0=http.${BASE}metacraft-labs/.extraHeader"
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${EARLIER_B64}"
)

# --- 10a. the job's header from setup-nix, a fresher token in this step ----
inherited_clone inherit-control control "${INHERITED_ENV[@]}"
check "CONTROL: appending beside an inherited header fails the clone" "$((CASE_RC != 0))" "1"
case "$(case_counts)" in
*2*) ok "CONTROL: appending beside an inherited header sends 2 Authorization headers" ;;
*) bad "CONTROL: appending beside an inherited header sends 2 Authorization headers" "counts: $(case_counts)" ;;
esac
case "$(case_verdicts)" in
*duplicate*) ok "CONTROL: the server refuses it as a duplicate header" ;;
*) bad "CONTROL: the server refuses it as a duplicate header" "verdicts: $(case_verdicts)" ;;
esac

inherited_clone inherit-fixed fixed "${INHERITED_ENV[@]}"
check "an inherited header for the same URL no longer breaks the clone" "$CASE_RC" "0"
check "every request carried exactly one Authorization header" \
  "$(case_counts | tr ' ' '\n' | sort -u | tr -d '\n')" "1"
case "$(case_verdicts)" in
*duplicate* | *mismatch* | *none*) bad "this step's credential is the one that arrived" "verdicts: $(case_verdicts)" ;;
*ok*) ok "this step's credential is the one that arrived" ;;
*) bad "this step's credential is the one that arrived" "verdicts: $(case_verdicts)" ;;
esac
check "...and neither credential is printed" \
  "$(grep -cF -e "$TOKEN" -e "$EARLIER_TOKEN" -e "$EARLIER_B64" "$CASE_OUT" || true)" "0"

# The same, with the inherited key spelled in lower case (git compares section
# and variable names case-insensitively, so this is the same key to git).
inherited_clone inherit-lower fixed GIT_CONFIG_COUNT=1 \
  "GIT_CONFIG_KEY_0=http.${BASE}metacraft-labs/.extraheader" \
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${EARLIER_B64}"
check "an inherited header spelled 'extraheader' is replaced too" \
  "$CASE_RC|$(case_counts | tr ' ' '\n' | sort -u | tr -d '\n')" "0|1"

# --- 10b. what the export leaves in the environment ------------------------
# Unrelated entries survive with their values and order; only the covered
# header changes, and a second inherited copy of it is dropped.
OUT="$(env -i PATH="$PATH" HOME="$TMPROOT" GH_TOKEN="$TOKEN" EB="$EARLIER_B64" \
  GIT_CONFIG_COUNT=5 \
  GIT_CONFIG_KEY_0="user.name" GIT_CONFIG_VALUE_0="pre-existing" \
  GIT_CONFIG_KEY_1="http.https://github.com/metacraft-labs/.extraHeader" \
  GIT_CONFIG_VALUE_1="AUTHORIZATION: basic ${EARLIER_B64}" \
  GIT_CONFIG_KEY_2="http.https://example.invalid/.extraheader" GIT_CONFIG_VALUE_2="X-Unrelated: keep-me" \
  GIT_CONFIG_KEY_3="HTTP.https://github.com/metacraft-labs/.EXTRAHEADER" \
  GIT_CONFIG_VALUE_3="AUTHORIZATION: basic ${EARLIER_B64}" \
  GIT_CONFIG_KEY_4="core.longpaths" GIT_CONFIG_VALUE_4="true" \
  bash -c "
    set -euo pipefail
    . '$LIB'
    scoped_git_auth_build
    scoped_git_auth_export
    printf '%s\n' \"\$GIT_CONFIG_COUNT\"
    for ((i = 0; i < GIT_CONFIG_COUNT; i++)); do
      k=GIT_CONFIG_KEY_\$i v=GIT_CONFIG_VALUE_\$i
      case \"\${!v}\" in *\"\$EB\"*) val=EARLIER ;; 'AUTHORIZATION: basic '*) val=FRESH ;; *) val=\"\${!v}\" ;; esac
      printf '%s=%s\n' \"\${!k}\" \"\$val\"
    done
    printf 'stale-index:%s\n' \"\${GIT_CONFIG_KEY_4-unset}\"
  " 2>&1)"
check "export replaces the covered header and keeps every unrelated entry in order" \
  "$OUT" "4
user.name=pre-existing
http.https://github.com/metacraft-labs/.extraHeader=FRESH
http.https://example.invalid/.extraheader=X-Unrelated: keep-me
core.longpaths=true
stale-index:unset"

# --- 10c. the emit path (setup-nix, refresh-build-auth) --------------------
# Emitting over an inherited job configuration writes the whole merged set:
# the job-scoped credential helper for the covered URL (an emptied header in
# place of the inherited static one, a helper reset, the helper), and the
# unrelated entries the job already had. The emitted file is then applied the
# way the runner applies `$GITHUB_ENV`, and the clone is counted on the wire:
# a challenge first, then the helper's credential, never two headers. The
# helper's own contracts are in ./job-credential-helper-test.sh.
EMIT_ENV="$TMPROOT/emit.github_env"
: >"$EMIT_ENV"
mkdir -p "$TMPROOT/emit.runner_temp"
env -i PATH="$PATH" HOME="$TMPROOT" GH_TOKEN="$TOKEN" GIT_AUTH_URL_BASE="$BASE" \
  RUNNER_TEMP="$TMPROOT/emit.runner_temp" \
  GIT_CONFIG_COUNT=2 \
  GIT_CONFIG_KEY_0="http.${BASE}metacraft-labs/.extraHeader" \
  GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${EARLIER_B64}" \
  GIT_CONFIG_KEY_1="http.https://example.invalid/.extraheader" GIT_CONFIG_VALUE_1="X-Unrelated: keep-me" \
  bash -c "
    set -euo pipefail
    . '$LIB'
    scoped_git_auth_build
    scoped_git_auth_emit '$EMIT_ENV'
  " >"$TMPROOT/emit.out" 2>&1
check "emit numbers the merged set from 0 with a matching count" \
  "$(grep -c '^GIT_CONFIG_KEY_' "$EMIT_ENV")|$(sed -n 's/^GIT_CONFIG_COUNT=//p' "$EMIT_ENV")" "4|4"
check "emit keeps one header key for the covered URL, where it stood..." \
  "$(grep -ciF "=http.${BASE}metacraft-labs/.extraheader" "$EMIT_ENV")|$(grep -ciF "GIT_CONFIG_KEY_0=http.${BASE}metacraft-labs/.extraheader" "$EMIT_ENV")" "1|1"
check "...emptied, so no header is sent before the challenge" \
  "$(grep -cx 'GIT_CONFIG_VALUE_0=' "$EMIT_ENV")" "1"
check "emit routes the covered URL to the job credential helper" \
  "$(grep -cF "=credential.${BASE}metacraft-labs/.helper" "$EMIT_ENV")" "2"
check "emit replaces the inherited credential" \
  "$(grep -cF "$EARLIER_B64" "$EMIT_ENV" || true)" "0"
check "emit carries an unrelated inherited entry forward" \
  "$(grep -cxF 'GIT_CONFIG_KEY_1=http.https://example.invalid/.extraheader' "$EMIT_ENV")" "1"
check "emit prints no credential to its output" \
  "$(grep -cF -e "$TOKEN" -e "$EARLIER_B64" "$TMPROOT/emit.out" || true)" "0"
EMITTED=()
while IFS= read -r line; do EMITTED+=("$line"); done <"$EMIT_ENV"
CASE_FROM="$(wc -l <"$AUTH_COUNTS" | tr -d ' ')"
CASE_JFROM="$(wc -l <"$JOURNAL" | tr -d ' ')"
CASE_RC=0
rm -rf "$TMPROOT/emit.clone"
env -i PATH="$PATH" HOME="$TMPROOT" GIT_CONFIG_SYSTEM=/dev/null GIT_CEILING_DIRECTORIES="$TMPROOT" \
  "${EMITTED[@]}" \
  git clone --quiet "${BASE}metacraft-labs/host.git" "$TMPROOT/emit.clone" \
  >"$TMPROOT/emit.clone.out" 2>&1 || CASE_RC=$?
check "a clone in a later step, under the emitted configuration, succeeds" "$CASE_RC" "0"
check "...answering the challenge with exactly one Authorization header" \
  "$(case_counts | tr ' ' '\n' | sort -u | tr -d '\n')" "01"

# ===========================================================================
# 11. OVERLAPPING URL prefixes, and a refresh that covers less than the
#     credential it replaces.
#
# Section 10 is an inherited header at the SAME URL. Git also applies an
# `http.<url>.extraHeader` configured for a broader or a narrower prefix. Of
# the entries whose URL matches a request it keeps every one that matches at
# least as well as the best seen so far, in configuration order:
#
#   * a broader header followed by a narrower one: both are sent, and GitHub
#     answers `Duplicate header: "Authorization"` / HTTP 400;
#   * a narrower header followed by a broader one: only the narrower one is
#     sent, so a stale narrower header replaces the current credential;
#   * one prefix spelled with and without its trailing slash is the same
#     prefix to git, and two values there are both sent.
#
# Replacing only an identical key therefore leaves two headers, or the wrong
# one, whenever the prefixes overlap: an owner scope next to an extra prefix
# under it, or an inherited header for the whole host or for one repository.
#
# The job-scoped credential is also replaced as a whole. A refresh
# (refresh-build-auth, setup-nix run again) that covers fewer prefixes than
# the credential before it must not leave that credential's entries behind for
# the prefixes it no longer covers.
#
# The export cases run the real clone script, as section 10 does. The emit
# cases apply the emitted `$GITHUB_ENV` the way the runner does and run git
# in a later step. Every case counts the headers on the wire.
# ===========================================================================
distinct() { tr ' ' '\n' | sort -u | tr -d '\n'; }

# --- 11a. one export: the owner scope and an extra prefix under it ---------
inherited_clone overlap-extra fixed EXTRA_TOKEN_URL_PREFIXES="${BASE}metacraft-labs/host.git"
check "an owner scope and a narrower extra prefix, exported together, clone" "$CASE_RC" "0"
check "...with exactly one Authorization header on every request" "$(case_counts | distinct)" "1"
check "...the step's credential every time" "$(case_verdicts | distinct)" "ok"

# --- 11b. an inherited broader header: the whole host, or no URL at all -----
inherited_clone overlap-host fixed GIT_CONFIG_COUNT=1 \
  "GIT_CONFIG_KEY_0=http.${BASE}.extraHeader" \
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${EARLIER_B64}"
check "an inherited header for the whole host no longer breaks the clone" "$CASE_RC" "0"
check "...one Authorization header per request" "$(case_counts | distinct)" "1"
check "...the step's credential, not the inherited one" "$(case_verdicts | distinct)" "ok"

inherited_clone overlap-bare fixed GIT_CONFIG_COUNT=1 \
  "GIT_CONFIG_KEY_0=http.extraHeader" \
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${EARLIER_B64}"
check "an inherited header with no URL (every request) no longer breaks the clone" "$CASE_RC" "0"
check "...one Authorization header per request" "$(case_counts | distinct)" "1"
check "...the step's credential, not the inherited one" "$(case_verdicts | distinct)" "ok"

# --- 11c. an inherited narrower header: one repository, earlier token -------
inherited_clone overlap-narrower fixed GIT_CONFIG_COUNT=1 \
  "GIT_CONFIG_KEY_0=http.${BASE}metacraft-labs/host.git/.extraHeader" \
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${EARLIER_B64}"
check "an inherited header for one repository no longer replaces the step's credential" "$CASE_RC" "0"
check "...one Authorization header per request" "$(case_counts | distinct)" "1"
check "...the step's credential, not the inherited one" "$(case_verdicts | distinct)" "ok"

# --- 11d. what the export leaves in the environment -------------------------
# The inherited header under a covered prefix is gone; the broader one is kept
# for the URLs outside the scopes, after the step's own headers, which are
# ordered narrowest first; everything unrelated keeps its value and order.
OUT="$(env -i PATH="$PATH" HOME="$TMPROOT" GH_TOKEN="$TOKEN" EB="$EARLIER_B64" \
  EXTRA_TOKEN_URL_PREFIXES="https://github.com/metacraft-labs/host.git" \
  GIT_CONFIG_COUNT=5 \
  GIT_CONFIG_KEY_0="user.name" GIT_CONFIG_VALUE_0="pre-existing" \
  GIT_CONFIG_KEY_1="http.https://github.com/.extraheader" \
  GIT_CONFIG_VALUE_1="AUTHORIZATION: basic ${EARLIER_B64}" \
  GIT_CONFIG_KEY_2="http.https://github.com/metacraft-labs/host.git/.extraHeader" \
  GIT_CONFIG_VALUE_2="AUTHORIZATION: basic ${EARLIER_B64}" \
  GIT_CONFIG_KEY_3="http.https://example.invalid/.extraheader" GIT_CONFIG_VALUE_3="X-Unrelated: keep-me" \
  GIT_CONFIG_KEY_4="core.longpaths" GIT_CONFIG_VALUE_4="true" \
  bash -c "
    set -euo pipefail
    . '$LIB'
    scoped_git_auth_build
    scoped_git_auth_export
    printf '%s\n' \"\$GIT_CONFIG_COUNT\"
    for ((i = 0; i < GIT_CONFIG_COUNT; i++)); do
      k=GIT_CONFIG_KEY_\$i v=GIT_CONFIG_VALUE_\$i
      case \"\${!v}\" in *\"\$EB\"*) val=EARLIER ;; 'AUTHORIZATION: basic '*) val=FRESH ;; *) val=\"\${!v}\" ;; esac
      printf '%s=%s\n' \"\${!k}\" \"\$val\"
    done
  " 2>&1)"
check "export drops a narrower inherited header and puts its own ahead of a broader one" \
  "$OUT" "6
user.name=pre-existing
http.https://github.com/metacraft-labs/host.git.extraHeader=FRESH
http.https://github.com/metacraft-labs/.extraHeader=FRESH
http.https://github.com/.extraheader=EARLIER
http.https://example.invalid/.extraheader=X-Unrelated: keep-me
core.longpaths=true"

# --- the emit path: setup-nix, refresh-build-auth ---------------------------
OV_HOME="$TMPROOT/overlap.home"
OV_TEMP="$TMPROOT/overlap.runner_temp"
mkdir -p "$OV_HOME" "$OV_TEMP"
# `lines_of <file...>` -- the non-empty lines of the files, in order, in LINES.
lines_of() {
  local f line
  LINES=()
  for f in "$@"; do
    [[ -n $f ]] || continue
    while IFS= read -r line || [[ -n $line ]]; do
      [[ -n $line ]] && LINES+=("$line")
    done <"$f"
  done
}
# `job_emit <github-env> <earlier-github-env or ""> <assignments...>` -- the
# real emit, as setup-nix and refresh-build-auth run it, in a step whose
# environment is what an earlier step wrote to `$GITHUB_ENV`.
job_emit() {
  local out="$1" before="$2"
  shift 2
  lines_of "$before"
  : >"$out"
  env -i PATH="$PATH" HOME="$OV_HOME" RUNNER_TEMP="$OV_TEMP" GIT_AUTH_URL_BASE="$BASE" \
    ${LINES[@]+"${LINES[@]}"} "$@" \
    bash -c '
      set -euo pipefail
      . "$1"
      scoped_git_auth_build
      scoped_git_auth_emit "$2"
    ' _ "$LIB" "$out" >"$out.log" 2>&1
}
# `job_clone <name> <owner/repo> <github-env...>` -- a later step's plain
# `git clone`, with the job environment those files wrote, applied in order.
job_clone() {
  local name="$1" repo="$2"
  shift 2
  lines_of "$@"
  CASE_FROM="$(wc -l <"$AUTH_COUNTS" | tr -d ' ')"
  CASE_JFROM="$(wc -l <"$JOURNAL" | tr -d ' ')"
  CASE_RC=0
  rm -rf "${TMPROOT:?}/${name:?}.clone"
  env -i PATH="$PATH" HOME="$OV_HOME" GIT_CONFIG_SYSTEM=/dev/null GIT_CEILING_DIRECTORIES="$TMPROOT" \
    ${LINES[@]+"${LINES[@]}"} GIT_TERMINAL_PROMPT=0 \
    git clone --quiet "${BASE}${repo}.git" "$TMPROOT/$name.clone" >"$TMPROOT/$name.out" 2>&1 || CASE_RC=$?
}
# `job_keys <github-env>` -- the numbered keys an emit wrote, in order.
job_keys() { sed -n 's/^GIT_CONFIG_KEY_[0-9]*=//p' "$1" | tr '\n' ' '; }

# --- 11e. emit over an inherited header for one repository ------------------
printf '%s\n' GIT_CONFIG_COUNT=1 \
  "GIT_CONFIG_KEY_0=http.${BASE}metacraft-labs/host.git.extraHeader" \
  "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${EARLIER_B64}" >"$TMPROOT/ov-static.before"
job_emit "$TMPROOT/ov-static.env" "$TMPROOT/ov-static.before" GH_TOKEN="$TOKEN" TOKEN_OWNERS=metacraft-labs
job_clone ov-static metacraft-labs/host "$TMPROOT/ov-static.before" "$TMPROOT/ov-static.env"
check "emit over an inherited one-repository header: a later clone succeeds" "$CASE_RC" "0"
check "...challenged, then answered with one Authorization header" "$(case_counts | distinct)" "01"
check "...carrying the job's current credential" "$(case_verdicts | distinct)" "noneok"
check "...and the inherited header is gone from the job environment" \
  "$(grep -cF "=http.${BASE}metacraft-labs/host.git" "$TMPROOT/ov-static.env" || true)" "0"

# --- 11f. a refresh that covers only the owner ------------------------------
# The earlier credential (setup-nix with extra-token-url-prefixes) covered the
# owner, one repository under it and a third party; refresh-build-auth covers
# the token's owner only.
job_emit "$TMPROOT/ov-first.env" "" GH_TOKEN="$EARLIER_TOKEN" TOKEN_OWNERS=metacraft-labs \
  EXTRA_TOKEN_URL_PREFIXES="${BASE}metacraft-labs/host.git ${BASE}third-party/"
OV_DIR="$(sed -n 's/^MCL_JOB_CREDENTIALS_DIR=//p' "$TMPROOT/ov-first.env")"
job_emit "$TMPROOT/ov-refresh.env" "$TMPROOT/ov-first.env" GH_TOKEN="$TOKEN" TOKEN_OWNERS=metacraft-labs
check "the refresh replaces the job's Git token" "$(<"$OV_DIR/git-token")" "$TOKEN"
check "the refresh leaves no entry for the prefixes it does not cover" \
  "$(grep -cF -e "${BASE}metacraft-labs/host.git" -e "${BASE}third-party/" "$TMPROOT/ov-refresh.env" || true)" "0"
check "...only the owner's header reset, helper reset and helper" \
  "$(job_keys "$TMPROOT/ov-refresh.env")" \
  "http.${BASE}metacraft-labs/.extraHeader credential.${BASE}metacraft-labs/.helper credential.${BASE}metacraft-labs/.helper "
job_clone ov-refresh metacraft-labs/host "$TMPROOT/ov-first.env" "$TMPROOT/ov-refresh.env"
check "after the refresh, a clone under the owner and the dropped prefix succeeds" "$CASE_RC" "0"
check "...challenged, then one header with the current credential" \
  "$(case_counts | distinct)|$(case_verdicts | distinct)" "01|noneok"

# --- 11g. a refresh that covers a narrower prefix than the one it replaces --
job_emit "$TMPROOT/ov-owner.env" "" GH_TOKEN="$EARLIER_TOKEN" TOKEN_OWNERS=metacraft-labs
job_emit "$TMPROOT/ov-narrow.env" "$TMPROOT/ov-owner.env" GH_TOKEN="$TOKEN" TOKEN_OWNERS=" " \
  EXTRA_TOKEN_URL_PREFIXES="${BASE}metacraft-labs/host.git"
check "a refresh for one repository removes the owner-wide entries of the credential it replaces" \
  "$(job_keys "$TMPROOT/ov-narrow.env")" \
  "http.${BASE}metacraft-labs/host.git.extraHeader credential.${BASE}metacraft-labs/host.git.helper credential.${BASE}metacraft-labs/host.git.helper "
job_clone ov-narrow metacraft-labs/host "$TMPROOT/ov-owner.env" "$TMPROOT/ov-narrow.env"
check "...a clone under both prefixes succeeds" "$CASE_RC" "0"
check "...challenged, then one header with the current credential" \
  "$(case_counts | distinct)|$(case_verdicts | distinct)" "01|noneok"
job_clone ov-narrow-other metacraft-labs/deep "$TMPROOT/ov-owner.env" "$TMPROOT/ov-narrow.env"
check "...a private repository under the replaced owner prefix only is no longer answered" \
  "$([[ $CASE_RC != 0 ]] && echo refused)" "refused"
check "...no credential is offered for it, even when challenged" "$(case_verdicts | distinct)" "none"

# --- 11h. the job's credential for one repository, then a step's for its owner
# A step-local export (setup-dev-env's clones, with the broker's fresher token)
# over a job credential for one repository under the owner the step covers.
# The step's credential is the one sent there, once, as it is for the owner's
# other repositories; the job's helper, which holds an earlier token, is not
# what answers.
job_emit "$TMPROOT/ov-job-narrow.env" "" GH_TOKEN="$EARLIER_TOKEN" TOKEN_OWNERS=" " \
  EXTRA_TOKEN_URL_PREFIXES="${BASE}metacraft-labs/host.git"
lines_of "$TMPROOT/ov-job-narrow.env"
inherited_clone overlap-job-narrow fixed ${LINES[@]+"${LINES[@]}"}
check "a step's credential for the owner wins over the job's for one repository under it" "$CASE_RC" "0"
check "...one Authorization header per request" "$(case_counts | distinct)" "1"
check "...the step's credential, not the job's earlier one" "$(case_verdicts | distinct)" "ok"

LEAKS=0
for f in "$TMPROOT"/overlap-*.out "$TMPROOT"/ov-*.out "$TMPROOT"/ov-*.env "$TMPROOT"/ov-*.env.log; do
  [[ -f $f ]] || continue
  grep -qF -e "$TOKEN" -e "$EARLIER_TOKEN" -e "$EARLIER_B64" "$f" && LEAKS=$((LEAKS + 1))
done
check "no output and no emitted job environment in this section carries a credential" "$LEAKS" "0"

echo
echo "assertions: $((PASS + FAIL))  pass: $PASS  fail: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  echo "authenticated-clone: CONTRACTS BROKEN." >&2
  exit 1
fi
echo "authenticated-clone: all contracts hold."

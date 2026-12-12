#!/usr/bin/env bash
#
# clone-siblings-step-test.sh — contract suite for the composite STEP in
# clone-siblings/action.yml, as opposed to the resolver it calls.
#
# WHY A SECOND SUITE
# ------------------
# `resolve-sibling-rev-test.sh` covers the lock reader, and covers it well: 86
# contracts over both lock layouts, the layering rules, and every exit code. It
# cannot cover the action, because the action is a `run:` block inside YAML —
# and every defect this suite was written for lives in that block, downstream of
# a resolver that behaved correctly:
#
#   * an explicit `name=ref` override was handed to `git fetch` UNVALIDATED. The
#     resolver's `check_rev_shape` exists because a revision reaching `git fetch`
#     unchecked is how `revision = "main"` becomes a silent branch-tip build and
#     how `--upload-pack=<cmd>` becomes command execution on the runner. The
#     override path bypassed it completely: it never went near the resolver.
#   * a sibling the lock does not NAME (resolver exit 4) was reported as
#     `Workspace lock ... exists but cannot be used`, which is false — the lock
#     is intact; the repo is simply not a member of the workspace project the
#     lock describes — and which points the reader at the wrong artifact.
#   * the first such sibling aborted the whole step, so a caller migrating nine
#     repos onto the lock learned about them one CI run at a time, after having
#     already cloned some of the others.
#
# HOW THE STEP IS RUN
# -------------------
# The `run:` body is EXTRACTED FROM action.yml at test time and executed. It is
# not copied here and it is not re-implemented: a copy would be the thing that
# drifts, and this suite exists because drift between "what is tested" and "what
# ships" is the failure mode. The `${{ }}` expressions are substituted from a
# table, and an expression the table does not know about is a hard error — so
# adding one to action.yml fails this suite instead of silently testing a
# different program.
#
# NO MOCKS, one shim. The real `resolve-sibling-rev.sh`, the real
# `authenticated-clone.sh`, the real `scoped-git-auth.sh`, real git, real
# repositories, real lock files. The single substitution is a `git` wrapper on
# PATH that rewrites `https://github.com/<owner>/<name>` to a local bare
# repository, because the alternative is network access to GitHub from a
# contract suite. It rewrites URLs and nothing else, so every argument the
# action passes to git — including a hostile `--upload-pack=` — reaches the real
# git exactly as the action wrote it. That is the point: the RCE contract below
# would be untestable against a git that was faked.
#
# MUTATION-VERIFIED. Each contract here was first observed to FAIL against the
# unfixed action (see the header of each section for the message it produced).
#
# Run: bash clone-siblings/clone-siblings-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ACTION="$HERE/action.yml"

[[ -f $ACTION ]] || {
  echo "clone-siblings-step-test: cannot find $ACTION" >&2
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
contains() { # <desc> <haystack> <needle>
  case "$2" in
  *"$3"*) ok "$1" ;;
  *) bad "$1" "did not contain [$3]" ;;
  esac
}
lacks() { # <desc> <haystack> <needle>
  case "$2" in
  *"$3"*) bad "$1" "unexpectedly contained [$3]" ;;
  *) ok "$1" ;;
  esac
}

TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. The step body is a script FILE now; run the shipped one.
# ---------------------------------------------------------------------------
#
# This suite used to scrape the `run: |` block out of action.yml with a bash
# YAML reader and substitute its `${{ }}` expressions from a table. That was the
# best available option while the body lived inside YAML, and it is no longer
# needed: the body moved into `clone-siblings.sh` because a composite `run:`
# body is a TEMPLATE STRING that GitHub refuses past a length limit, and the
# block had 76 characters of headroom left (see
# .github/assert-composite-run-size.sh for the outage that established the
# budget, and clone-siblings.sh's own header). So the file that ships is now the
# file this suite executes, with no extraction step in between to drift.
#
# What extraction used to buy — "action.yml cannot change out from under this
# suite without failing it" — is bought instead by the two checks below: the
# action must still INVOKE this script, and it must still declare every
# environment variable the script reads. A rename, or an `env:` entry dropped
# while refactoring, would otherwise leave a green suite exercising a script
# that nothing runs, or running it with an input the action no longer passes.
STEP="$HERE/clone-siblings.sh"
[[ -f $STEP ]] || {
  echo "clone-siblings-step-test: cannot find $STEP" >&2
  exit 2
}
bash -n "$STEP" || {
  echo "clone-siblings-step-test: $STEP is not valid bash (see above)." >&2
  exit 2
}

ACTION_TEXT="$(<"$ACTION")"
case "$ACTION_TEXT" in
*'run: bash "${GITHUB_ACTION_PATH}/clone-siblings.sh"'*) ;;
*)
  echo "clone-siblings-step-test: $ACTION no longer runs clone-siblings.sh." >&2
  echo "  This suite executes that file directly, so it would keep passing while the" >&2
  echo "  action ran something else entirely. Expected the step to be exactly:" >&2
  echo '      run: bash "${GITHUB_ACTION_PATH}/clone-siblings.sh"' >&2
  exit 2
  ;;
esac
# Line-wise, and only a line that IS the key: the prose above and in action.yml
# both mention `run: |` in passing, and a substring match on the whole file
# would fire on the comment explaining why the key must not come back.
while IFS= read -r _l || [[ -n $_l ]]; do
  _s="${_l#"${_l%%[![:space:]]*}"}"
  if [[ $_s == "run: |" || $_s == "run: |-" ]]; then
    echo "clone-siblings-step-test: $ACTION has grown an inline block 'run:' body again." >&2
    echo "  A composite run: body is a template string GitHub rejects past a length" >&2
    echo "  limit, failing every consumer's job before its first step. Put the code in" >&2
    echo "  a script file beside the action; see .github/assert-composite-run-size.sh." >&2
    exit 2
  fi
done <"$ACTION"

# Every environment variable clone-siblings.sh reads that is not a runner
# builtin must be declared in the step's `env:`.
for _v in GH_TOKEN SIBLINGS_INPUT SIBLING_OWNER JOB_TOKEN_OWNERS \
  MANIFESTS_REPO INPUT_MANIFESTS_REF PRIVATE_MANIFESTS_REPO \
  INPUT_PRIVATE_MANIFESTS_REF ON_LOCK_OVERRIDE GIT_AUTH_DIR \
  PR_BASE_SHA EVENT_BEFORE LOCK_STORE WORKSPACE_MANIFEST_REPO \
  INPUT_WORKSPACE_MANIFEST_REF; do
  case "$ACTION_TEXT" in
  *"        ${_v}: "*) ;;
  *)
    echo "clone-siblings-step-test: $ACTION does not pass '${_v}' in the step's env:." >&2
    echo "  clone-siblings.sh reads it, so the action would run with it unset while" >&2
    echo "  this suite supplies it and passes." >&2
    exit 2
    ;;
  esac
done

# ---------------------------------------------------------------------------
# 2. Fixtures: local bare repositories + a `git` shim that maps GitHub URLs.
# ---------------------------------------------------------------------------
SRV="$TMPROOT/srv"
mkdir -p "$SRV/metacraft-labs" "$TMPROOT/bin"

REAL_GIT="$(command -v git)"
cat >"$TMPROOT/bin/git" <<SHIM
#!/usr/bin/env bash
# URL-only rewrite: https://github.com/<x> -> file://$SRV/<x>. Every other
# argument, including anything that looks like an option, is passed through
# untouched so the real git parses it exactly as the action wrote it.
#
# A file:// URL sends no HTTP header, so a probe's credential cannot be seen on
# the wire here. Instead ls-remote records what the real git resolves as its
# header for the GitHub URL, under the same -c options and in the same directory.
prefix=()
for a in "\$@"; do
  if [[ \$a == ls-remote ]]; then
    for u in "\$@"; do
      case "\$u" in
        https://github.com/*)
          "$REAL_GIT" "\${prefix[@]}" config --get-urlmatch http.extraheader "\$u" \
            >>"$TMPROOT/probe-headers" 2>/dev/null
          [[ -e \$HOME/.netrc ]] && echo "netrc \$HOME" >>"$TMPROOT/probe-ambient"
          [[ -n \${GIT_ASKPASS:-} ]] && echo "askpass \$GIT_ASKPASS" >>"$TMPROOT/probe-ambient"
          echo ran >>"$TMPROOT/probe-ambient" ;;
      esac
    done
    break
  fi
  prefix+=("\$a")
done
args=()
for a in "\$@"; do
  case "\$a" in
    https://github.com/*) args+=("file://$SRV/\${a#https://github.com/}") ;;
    *) args+=("\$a") ;;
  esac
done
exec "$REAL_GIT" "\${args[@]}"
SHIM
chmod +x "$TMPROOT/bin/git"

git_q() { "$REAL_GIT" "$@" >/dev/null 2>&1; }

# `mk_repo <name> [<branch>]` — a bare repo under metacraft-labs, one commit on
# `dev`. Prints the commit SHA.
mk_repo() {
  local name="$1" branch="${2:-dev}"
  local work="$TMPROOT/build/$name"
  git_q init --bare -b "$branch" "$SRV/metacraft-labs/$name.git"
  # Sibling clones fetch an exact SHA, which a server only serves when asked.
  git_q -C "$SRV/metacraft-labs/$name.git" config uploadpack.allowAnySHA1InWant true
  git_q -C "$SRV/metacraft-labs/$name.git" config uploadpack.allowReachableSHA1InWant true
  mkdir -p "$work"
  git_q -C "$work" init -b "$branch" .
  printf 'content of %s\n' "$name" >"$work/README"
  git_q -C "$work" add README
  git_q -C "$work" -c user.name=CI -c user.email=ci@local commit --no-gpg-sign -m "init $name"
  git_q -C "$work" push "$SRV/metacraft-labs/$name.git" "$branch"
  "$REAL_GIT" -C "$work" rev-parse HEAD
}

# The nine repos `codetracer`'s `setup-isonim-siblings` clones, in its order.
# Four of them are members of the `codetracer` workspace project and are pinned
# by its lock; five belong to the `isonim` project and are not. That split is
# not invented for this suite — it is what
# metacraft-labs/metacraft-manifests@latest carries today, and it is the reason
# that action still hard-codes `ref: dev` for all nine.
IN_LOCK=(nim-everywhere nim-acp nim-agent-harbor nim-agents)
NOT_IN_LOCK=(isonim isonim-tui isonim-gpui nim-termctl nim-pty)

declare -a REPO_NAMES=() REPO_SHAS=()
for n in "${IN_LOCK[@]}" "${NOT_IN_LOCK[@]}"; do
  REPO_NAMES+=("$n")
  REPO_SHAS+=("$(mk_repo "$n")")
done
sha_of() { # <name>
  local i
  for i in "${!REPO_NAMES[@]}"; do
    [[ ${REPO_NAMES[i]} == "$1" ]] && {
      printf '%s' "${REPO_SHAS[i]}"
      return 0
    }
  done
  return 1
}

# The commit under test, and a manifests repo whose lock pins the four members.
SELF_SHA="1111111111111111111111111111111111111111"
MAN_WORK="$TMPROOT/build/manifests"
mk_manifests() { # <lock-body-file-or-empty>
  rm -rf "$SRV/metacraft-labs/metacraft-manifests.git" "$MAN_WORK"
  git_q init --bare -b latest "$SRV/metacraft-labs/metacraft-manifests.git"
  mkdir -p "$MAN_WORK"
  git_q -C "$MAN_WORK" init -b latest .
  if [[ -n ${1:-} ]]; then
    mkdir -p "$MAN_WORK/locks/codetracer/codetracer"
    cp "$1" "$MAN_WORK/locks/codetracer/codetracer/$SELF_SHA.toml"
  else
    mkdir -p "$MAN_WORK/locks/codetracer"
    printf 'placeholder\n' >"$MAN_WORK/locks/codetracer/.keep"
  fi
  git_q -C "$MAN_WORK" add -A
  git_q -C "$MAN_WORK" -c user.name=CI -c user.email=ci@local commit --no-gpg-sign -m locks
  git_q -C "$MAN_WORK" push "$SRV/metacraft-labs/metacraft-manifests.git" latest
}

LOCK_OK="$TMPROOT/lock-ok.toml"
{
  printf 'schema = "reprobuild.workspace.lock.v1"\n\n[lock]\nrepo = "codetracer"\n\n'
  for n in "${IN_LOCK[@]}"; do
    printf '[[repo]]\nname = "%s"\npath = "%s"\nrevision = "%s"\n\n' "$n" "$n" "$(sha_of "$n")"
  done
} >"$LOCK_OK"

LOCK_BROKEN="$TMPROOT/lock-broken.toml"
printf 'schema = "reprobuild.workspace.lock.v1"\n\n[[repo]]\nname = "nim-acp"\nrevision = "main"\n' >"$LOCK_BROKEN"

# A lock that answers the PROBE sibling correctly and is malformed only for a
# LATER one. Without it the per-sibling exit-5 path is unreachable in this
# suite — the probe already stops such a lock — and an unreached error path is
# an error path nobody has checked.
LOCK_LATE_BAD="$TMPROOT/lock-late-bad.toml"
{
  printf 'schema = "reprobuild.workspace.lock.v1"\n\n[lock]\nrepo = "codetracer"\n\n'
  printf '[[repo]]\nname = "nim-acp"\nrevision = "%s"\n\n' "$(sha_of nim-acp)"
  printf '[[repo]]\nname = "nim-agents"\nrevision = "main"\n'
} >"$LOCK_LATE_BAD"

# ---------------------------------------------------------------------------
# 3. The driver.
# ---------------------------------------------------------------------------
WS_PARENT="$TMPROOT/ws"
SUMMARY="$TMPROOT/step-summary.md"
OUT=""
RC=0
run_step() { # <siblings-input> [<on-lock-override>]
  rm -rf "$WS_PARENT"
  mkdir -p "$WS_PARENT/codetracer" "$TMPROOT/runner-temp"
  # The primary checkout, as `actions/checkout` leaves it: a populated
  # `$GITHUB_WORKSPACE`. One file is enough to tell "still here" from
  # "`rm -rf`'d by a sibling clone aimed at this very directory" (section 11).
  printf 'the commit under test\n' >"$WS_PARENT/codetracer/PRIMARY-CHECKOUT"
  # The commit under test's own committed lock, when a section supplies one
  # (section 12). Sections 4-11 exercise the record-store opt-in and leave it
  # unset, so their checkout carries no repro.lock — as before.
  if [[ -n ${COMMITTED_LOCK:-} ]]; then
    cp "$COMMITTED_LOCK" "$WS_PARENT/codetracer/repro.lock"
  fi
  rm -rf "$TMPROOT/runner-temp"
  mkdir -p "$TMPROOT/runner-temp"
  : >"$TMPROOT/github-env"
  : >"$TMPROOT/github-output"
  : >"$SUMMARY"
  OUT="$(
    cd "${STEP_CWD:-.}" || exit 1
    PATH="$TMPROOT/bin:$PATH" \
      GH_TOKEN="" \
      SIBLINGS_INPUT="$1" \
      SIBLING_OWNER="metacraft-labs" \
      JOB_TOKEN_OWNERS="metacraft-labs" \
      MANIFESTS_REPO="metacraft-labs/metacraft-manifests" \
      INPUT_MANIFESTS_REF="latest" \
      PRIVATE_MANIFESTS_REPO="" \
      INPUT_PRIVATE_MANIFESTS_REF="" \
      ON_LOCK_OVERRIDE="${2:-warn}" \
      LOCK_STORE="${LOCK_STORE_UNDER_TEST-record-store}" \
      WORKSPACE_MANIFEST_REPO="${WSM_UNDER_TEST-}" \
      INPUT_WORKSPACE_MANIFEST_REF="${WSM_REF_UNDER_TEST-}" \
      GIT_AUTH_DIR="$ROOT/git-auth" \
      GITHUB_ACTION_PATH="$HERE" \
      GITHUB_WORKSPACE="$WS_PARENT/codetracer" \
      GITHUB_REPOSITORY="metacraft-labs/codetracer" \
      GITHUB_SHA="$SELF_SHA" \
      GITHUB_EVENT_NAME="push" \
      EVENT_BEFORE="" \
      PR_BASE_SHA="" \
      RUNNER_TEMP="$TMPROOT/runner-temp" \
      GITHUB_ENV="$TMPROOT/github-env" \
      GITHUB_OUTPUT="$TMPROOT/github-output" \
      GITHUB_STEP_SUMMARY="$SUMMARY" \
      bash "$STEP" 2>&1
  )"
  RC=$?
  # `SHOW_STEP_OUTPUT=1 bash clone-siblings/clone-siblings-step-test.sh` prints
  # what the step actually said. Every contract below is a claim about this
  # text, and a claim about text is only as good as the ability to read it.
  if [[ -n ${SHOW_STEP_OUTPUT:-} ]]; then
    echo "--- step: siblings=[${1//$'\n'/ }] rc=$RC ---"
    echo "$OUT"
    echo "--- end ---"
  fi
}

# The step's `lock-overrides` output as written, or `<unset>` when the step
# wrote none (section 9b).
lock_overrides_output() {
  local line value="<unset>"
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == lock-overrides=* ]] && value="${line#lock-overrides=}"
  done <"$TMPROOT/github-output"
  printf '%s' "$value"
}

NINE=""
for n in "${IN_LOCK[@]}" "${NOT_IN_LOCK[@]}"; do NINE="${NINE}${n}"$'\n'; done

# ===========================================================================
# 4. The happy path still works.
#
# Everything below changes only failure and validation paths, so the first
# contract is that the path every consumer is on is untouched.
# ===========================================================================
mk_manifests "$LOCK_OK"

FOUR=""
for n in "${IN_LOCK[@]}"; do FOUR="${FOUR}${n}"$'\n'; done
run_step "$FOUR"
check "four lock-pinned siblings clone cleanly" "$RC" "0"
for n in "${IN_LOCK[@]}"; do
  check "  $n is checked out at the locked revision" \
    "$("$REAL_GIT" -C "$WS_PARENT/$n" rev-parse HEAD 2>/dev/null)" "$(sha_of "$n")"
done
contains "CT_SIBLING_PATHS is exported for later steps" "$(<"$TMPROOT/github-env")" "CT_SIBLING_PATHS="

# ===========================================================================
# 5. Explicit `name=ref` overrides are revisions too.
#
# RED against the unfixed action:
#   - `nim-acp=dev` cloned the branch tip and printed only
#       nim-acp -> dev (override)
#     with no warning anywhere in the log.
#   - `nim-acp=--upload-pack=...` ran the payload: git parses options after the
#     remote, so `git fetch --depth 1 origin --upload-pack=<cmd>` executes <cmd>
#     on the runner. The marker file below was created and the step exited 0 on
#     `main`.
# ===========================================================================

# 5a. A branch-name override still works — five workflows in this org pass one
#     today (`codetracer-native-recorder=main`, `codetracer-trace-format=main`,
#     ...) and this action reaches them immediately at `@main`. It must not
#     start failing. It must, however, stop being silent.
run_step "nim-acp=dev"
check "a branch-name override is still accepted" "$RC" "0"
contains "...and is announced as an override" "$OUT" "(override)"
contains "...and warns that it is not lock-pinned" "$OUT" "::warning::"
contains "...naming the sibling it applies to" "$OUT" "nim-acp"

# 5b. A 40-hex override is a real pin, so it must NOT be warned about — a
#     warning on the correct spelling trains people to ignore warnings.
run_step "nim-acp=$(sha_of nim-acp)"
check "a 40-hex override is accepted" "$RC" "0"
lacks "...and is not warned about" "$OUT" "::warning::"

# `refused_by_shape <desc> <siblings-input>` — the assertion that has teeth.
#
# "The step exited 1" is NOT enough and was actively misleading while this suite
# was being written: a bad ref that reaches `git fetch` also exits 1, from git,
# after a clone and a network round trip. Mutating the guard away therefore left
# an exit-1 test passing for the wrong reason. So the contract is the specific
# one: refused BY THE SHAPE CHECK, which means the error text is the shape
# error, the clone loop was never entered (no `-> ... (override)` line), and
# nothing landed in the workspace parent.
refused_by_shape() { # <desc> <siblings-input>
  run_step "$2"
  check "$1" "$RC" "1"
  contains "  ...by the shape check, before any clone" "$OUT" "not a usable ref"
  lacks "  ...so no revision was ever handed to git" "$OUT" "(override)"
  check "  ...and nothing was cloned" \
    "$([[ -e "$WS_PARENT/nim-acp" ]] && echo yes || echo no)" "no"
}

# 5c. Option injection — the live one. `git fetch <remote> --upload-pack=<cmd>`
#     hands <cmd> to `sh -c`, so this is command execution on the runner, and
#     the fetch then SUCCEEDS, so the step goes green while it happens. The
#     payload carries no literal whitespace because the `siblings` input is
#     whitespace-separated; `$IFS` is expanded by the shell git spawns, not by
#     the action. Verified against git directly before being asserted here.
MARKER="$TMPROOT/pwned"
rm -f "$MARKER"
refused_by_shape "an override that git would parse as an option is refused" \
  "nim-acp=--upload-pack=touch\$IFS$MARKER;git-upload-pack"
check "  ...and the payload never ran" "$([[ -e $MARKER ]] && echo yes || echo no)" "no"
contains "  ...with an error that names the sibling" "$OUT" "nim-acp"

# 5d. The leading-dash rule ON ITS OWN. `-uecho` is composed entirely of
#     characters the whitelist allows, so this is the only contract that fails
#     if that rule is removed — which is exactly what makes it worth having
#     separately from 5c, where two independent rules both reject the payload.
refused_by_shape "a leading-dash override is refused" "nim-acp=-uecho"

# 5e. The character whitelist ON ITS OWN. `dev;touch` has no leading dash, so
#     only the whitelist rejects it. (A ref cannot contain whitespace here at
#     all: the `siblings` input is whitespace-separated, so a space ends the
#     entry rather than entering the ref. There is nothing to test there.)
refused_by_shape "an override containing a shell metacharacter is refused" \
  "nim-acp=dev;touch"
refused_by_shape "an override containing '=' is refused" "nim-acp=dev=x"
refused_by_shape "an override containing '..' is refused" "nim-acp=dev..main"

# 5f. Spellings that ARE legitimate refs keep working.
run_step "nim-acp=refs/heads/dev"
check "a fully-qualified ref override is accepted" "$RC" "0"

# 5g. A trailing `=` has always meant "fall back to the lock", and the
#     validation must not turn an empty override into a refusal.
run_step "nim-acp="
check "a trailing '=' still falls back to the lock" "$RC" "0"
contains "...resolving from the lock, not as an override" "$OUT" "(lock)"

# ===========================================================================
# 6. A sibling the lock does not NAME is a membership fact, not a broken lock.
#
# RED against the unfixed action, for the nine-repo `setup-isonim-siblings` set:
#
#   ::error::Workspace lock for codetracer@1111... exists but cannot be used
#   (resolve-sibling-rev exit 4); see its diagnostic above.
#
# Three things wrong with that, all of which these contracts pin:
#   1. the lock CAN be used — it pins the other four correctly;
#   2. it names none of the five siblings actually missing;
#   3. it stops at the first one, so the remaining four are never reported.
# ===========================================================================
run_step "$NINE"
check "nine siblings, five unpinned: the step fails" "$RC" "1"
lacks "...without blaming the lock" "$OUT" "cannot be used"
for n in "${NOT_IN_LOCK[@]}"; do
  contains "...naming the unpinned sibling $n" "$OUT" "$n"
done
contains "...pointing at the manifest repo that would fix it" "$OUT" "metacraft-labs/metacraft-manifests"
contains "...and at the override escape hatch" "$OUT" "=<40-hex"

# Nothing is cloned when the set cannot be resolved: a half-populated workspace
# parent is worse than none, because the next step builds against it.
check "...and no sibling was cloned" \
  "$([[ -e "$WS_PARENT/nim-everywhere" ]] && echo yes || echo no)" "no"

# The commit selection must not be hostage to which sibling happens to be first
# in the list. `isonim` first is exactly the `setup-isonim-siblings` order.
run_step "isonim
nim-acp"
check "an unpinned FIRST sibling does not abort commit selection" "$RC" "1"
contains "...the lock commit is still resolved" "$OUT" "Resolved workspace-lock commit"

# ===========================================================================
# 7. A lock that is genuinely broken must still be refused, loudly and early.
#
# This is the contract that keeps section 6 from being a weakening: exit 5
# (malformed) and exit 6 (contradictory) still stop everything.
# ===========================================================================
mk_manifests "$LOCK_BROKEN"
run_step "nim-acp"
check "a malformed lock still fails the step" "$RC" "1"
contains "...still reported as an unusable lock" "$OUT" "cannot be used"

# The same, but malformed only for a sibling AFTER the probe — the path that
# section 6 deliberately routes around for exit 4 and must not route around for
# exit 5. It is a hard stop, it names the sibling, and it is not filed as a
# membership gap.
mk_manifests "$LOCK_LATE_BAD"
run_step "nim-acp
nim-agents"
check "a lock malformed for a LATER sibling still fails the step" "$RC" "1"
contains "...reported as an unusable lock" "$OUT" "cannot be used"
contains "...naming the sibling it could not answer for" "$OUT" "sibling 'nim-agents'"
lacks "...and not filed as a workspace-membership gap" "$OUT" "pins no revision for these sibling(s)"
check "...and nothing was cloned" \
  "$([[ -e "$WS_PARENT/nim-acp" ]] && echo yes || echo no)" "no"

# ===========================================================================
# 8. No lock at all is still the loud failure it has always been.
# ===========================================================================
mk_manifests ""
run_step "nim-acp"
check "a commit with no lock still fails" "$RC" "1"
contains "...with the no-lock diagnostic" "$OUT" "No workspace lock for codetracer"
lacks "...and never falls back to a branch tip" "$OUT" "(override)"

# ===========================================================================
# 9. An explicit ref that REPLACES a revision the lock pins.
#
# The other direction of the same loss, and the one that used to be completely
# silent. `nim-acp` IS pinned by the lock in this fixture, so `nim-acp=dev`
# un-pins a repo the workspace had pinned: CI keeps passing while it tracks a
# branch tip, and the drift surfaces days later somewhere unrelated.
#
# RED against the unfixed action: `nim-acp=dev` printed
#     nim-acp -> dev (override)
# and a warning that `dev` is not a 40-hex SHA — but nothing anywhere said the
# lock had an answer for `nim-acp`, because with no bare entry in the list the
# manifests repo was never cloned and the lock was never read at all.
# ===========================================================================
mk_manifests "$LOCK_OK"

run_step "nim-acp=dev"
check "an override of a lock pin still succeeds by default (warn)" "$RC" "0"
contains "...raising a warning that says it overrides the lock" "$OUT" \
  "::warning::clone-siblings: 1 sibling entry/entries override a revision the workspace lock already pins"
contains "...naming BOTH revisions" "$OUT" \
  "nim-acp: the lock pins $(sha_of nim-acp) -> this entry requests 'dev'"
contains "...marked UNACKNOWLEDGED in the resolution table" "$OUT" \
  "nim-acp -> dev (override)  <- UNACKNOWLEDGED; the lock pins $(sha_of nim-acp)"
contains "...teaching the pin-preserving fix first" "$OUT" \
  "IF THE PIN IS WHAT YOU WANT (it usually is): delete the '=<ref>'"
contains "...and showing the exact acknowledged spelling" "$OUT" "      nim-acp!=dev"
contains "...with a row on the run's job summary, not only in the raw log" \
  "$(<"$SUMMARY")" "| \`nim-acp\` | \`$(sha_of nim-acp)\` | \`dev\` |"
check "...and the sibling is cloned at the ref the caller asked for" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-acp" rev-parse HEAD 2>/dev/null)" "$(sha_of nim-acp)"

# A 40-hex override is a real pin, so section 5b asserts it is not warned about
# as "unpinned". It is still an OVERRIDE when it names a different commit than
# the lock — which is the state a real `.github/sibling-repos` in this org is in
# right now, its hand-written SHA having drifted from the lock's. The shape of
# the ref is not what makes an override dangerous; disagreeing with the lock is.
#
# Asserted under `error` so the contract is about the CLASSIFICATION and not
# about what git then does: a SHA from another repository is not fetchable, so
# under `warn` this case would exit 1 from the clone and prove nothing.
run_step "nim-acp=$(sha_of nim-agents)" "error"
check "a 40-hex override that DISAGREES with the lock is still an override" "$RC" "1"
contains "...and is reported as one" "$OUT" \
  "nim-acp: the lock pins $(sha_of nim-acp) -> this entry requests '$(sha_of nim-agents)'"
lacks "...and is not mistaken for the unpinned-ref case" "$OUT" "is not a 40-hex commit SHA"

# The same entry under `on-lock-override: error`.
run_step "nim-acp=dev" "error"
check "on-lock-override=error turns it into a failure" "$RC" "1"
contains "...as an ::error:: annotation" "$OUT" \
  "::error::clone-siblings: 1 sibling entry/entries override a revision the workspace lock already pins"
check "...and nothing is cloned" \
  "$([[ -e "$WS_PARENT/nim-acp" ]] && echo yes || echo no)" "no"

# `name!=ref` acknowledges the override: allowed, labelled, and not warned
# about — under BOTH modes, since the caller has said they mean it.
run_step "nim-acp!=dev" "error"
check "'name!=ref' acknowledges the override even under error mode" "$RC" "0"
lacks "...so no annotation is raised" "$OUT" "::warning::"
contains "...but the table still records that it overrides the lock" "$OUT" \
  "nim-acp -> dev (override)  <- acknowledged with '!='; the lock pins $(sha_of nim-acp)"

# THE NEAR-MISS SHAPE. A list in which EVERY entry carries an explicit ref used
# to skip the manifests clone entirely, so it was the one list this action never
# checked against anything — while being the list most likely to have un-pinned
# something. All four of these are lock-pinned.
FOUR_PINNED=""
for n in "${IN_LOCK[@]}"; do FOUR_PINNED="${FOUR_PINNED}${n}=dev"$'\n'; done
run_step "$FOUR_PINNED" "error"
check "an all-explicit list is checked against the lock too" "$RC" "1"
contains "...reporting all four at once" "$OUT" \
  "clone-siblings: 4 sibling entry/entries override"
for n in "${IN_LOCK[@]}"; do
  contains "...naming $n and the revision it un-pins" "$OUT" \
    "$n: the lock pins $(sha_of "$n")"
done

# Acknowledging one entry must not exempt the others. This is the whole reason
# the acknowledgement is per-entry rather than one action-level switch: the
# near-miss was a single blunt decision applied to a whole list.
run_step "nim-acp!=dev
nim-agents=dev" "error"
check "acknowledging one entry does not exempt another" "$RC" "1"
contains "...only the unacknowledged one is reported" "$OUT" \
  "clone-siblings: 1 sibling entry/entries override"
contains "...and it is the right one" "$OUT" "nim-agents: the lock pins $(sha_of nim-agents)"

# An explicit ref for a repo the lock does NOT pin is the legitimate escape
# hatch. It must not be caught by the override check — a false positive here
# would push callers straight back to `!=` on everything.
run_step "isonim=dev" "error"
check "an explicit ref the lock has no opinion on is not an override" "$RC" "0"
lacks "...so no override is reported" "$OUT" "override a revision the workspace lock"
contains "...it is labelled 'explicit' with the reason" "$OUT" \
  "isonim -> dev (explicit)  <- the lock does not pin this repo"

# An explicit ref equal to the lock's revision overrides nothing.
run_step "nim-acp=$(sha_of nim-acp)" "error"
check "an explicit ref equal to the lock's revision is not an override" "$RC" "0"
contains "...and is labelled as agreeing with the lock" "$OUT" \
  "(explicit-agrees)  <- the same revision the lock pins"

# ===========================================================================
# 9b. The `lock-overrides` output names every override, acknowledged or not.
#
# setup-dev-env reads it to decide whether `dev-exec` appends `--locked`: a
# job that cloned a sibling at a revision other than the lock's asked for a
# develop build (CI-Dev-Env-Actions-And-Workspace-Alignment.md §1). So it must
# list an acknowledged `!=` override as well as an unacknowledged one, and must
# NOT list an entry that overrides nothing -- a false entry there would turn a
# locked CI build into a develop one.
#
# RED against the action without the output: the step wrote no
# `lock-overrides=` line, so every case below read `<unset>`.
# ===========================================================================
run_step "nim-acp=dev"
check "9b: an unacknowledged override is in lock-overrides" "$(lock_overrides_output)" "nim-acp=dev"
run_step "nim-acp!=dev
nim-agents" "error"
check "9b: an acknowledged override is in lock-overrides too, a bare entry is not" \
  "$(lock_overrides_output)" "nim-acp=dev"
run_step "isonim=dev
nim-acp=$(sha_of nim-acp)
nim-agents" "error"
check "9b: an unpinned explicit ref, an agreeing ref and a bare entry are no override" \
  "$(lock_overrides_output)" ""
run_step "nim-acp!=dev
nim-agents!=dev" "error"
check "9b: several overrides are listed in input order" \
  "$(lock_overrides_output)" "nim-acp=dev nim-agents=dev"

# A trailing `!` on a bare entry is a typo, not a spelling. Left alone it would
# become a clone of a repository named `nim-acp!`.
run_step "nim-acp!"
check "a bare trailing '!' is refused as a typo" "$RC" "1"
contains "...pointing at the spelling that was meant" "$OUT" "'name!=ref' means"

# ===========================================================================
# 10. Losing the lock must not fail a job that never asked it for a revision.
#
# The lock is now read for every list, so a list of purely explicit entries
# reaches the manifests clone where it previously did not. That must not turn a
# missing lock into a new failure for callers who were never resolving from it.
# ===========================================================================
mk_manifests ""
run_step "nim-acp=dev"
check "no lock + an all-explicit list still succeeds" "$RC" "0"
contains "...saying the override check could not run" "$OUT" \
  "this run cannot tell you whether any of those refs is replacing a revision the lock pins"
contains "...and the table says no lock was consulted" "$OUT" \
  "no workspace lock was consulted"
check "...and the sibling is still cloned" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-acp" rev-parse HEAD 2>/dev/null)" "$(sha_of nim-acp)"

# ===========================================================================
# N. THE AGE OF THE PINS IS PRINTED BESIDE THE PINS.
#
# The resolution table says WHICH revision each sibling is at and said nothing
# about WHEN that set of revisions was a fact about a real workspace. A lock
# generated this morning and one generated four months ago produce byte-
# identical tables, so "the fix I landed yesterday is not in this build" reads
# as a wiring defect until somebody looks the record up by hand in the manifests
# repo. That is what happened, across six runs.
#
# THE CONTRACT IS TWO-SIDED, and the second side is the one that matters. It is
# not enough that a date is printed when the record has one: NO date may be
# printed when the record has none. A fabricated or derived timestamp -- from
# the file's mtime, from the clock, from anywhere -- would be worse than the
# silence it replaces, because a reader acts on a date and cannot see where it
# came from.
#
# AND IT IS REPORTING, NEVER ENFORCEMENT. Age is not a defect; a lock is a true
# statement about a workspace that existed, and an old one is still true. Every
# arm below also asserts the step still SUCCEEDS.
# ===========================================================================

# This section contracts the day count, so the platform has to be able to
# compute one. Both flavours the helper tries are probed here, and neither
# working is a loud failure rather than a quietly skipped section.
if date -u -d "2026-09-09T12:55:52Z" +%s >/dev/null 2>&1 ||
  date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "2026-09-09T12:55:52Z" +%s >/dev/null 2>&1; then
  ok "this platform's date can parse an ISO-8601 instant"
else
  bad "this platform's date can parse an ISO-8601 instant" \
    "neither 'date -d' nor 'date -j -f' works here, so the age contracts below cannot run"
fi

# A lock identical to LOCK_OK but carrying the generation time reprobuild
# writes. The date is the real one from
# locks/codetracer/codetracer-launcher/3afaaa47....toml.
LOCK_DATED="$TMPROOT/lock-dated.toml"
{
  printf 'schema = "reprobuild.workspace.lock.v1"\n\n[lock]\nrepo = "codetracer"\n'
  printf 'created_at = "2026-09-09T12:55:52Z"\ncreated_by = "repro workspace lock"\n\n'
  for n in "${IN_LOCK[@]}"; do
    printf '[[repo]]\nname = "%s"\npath = "%s"\nrevision = "%s"\n\n' "$n" "$n" "$(sha_of "$n")"
  done
} >"$LOCK_DATED"

mk_manifests "$LOCK_DATED"
run_step "$FOUR"
check "a dated lock still clones cleanly" "$RC" "0"
contains "...and the log says when the pins were generated" "$OUT" \
  "generated 2026-09-09T12:55:52Z"
contains "...naming the lock the pins came from" "$OUT" \
  "Workspace lock codetracer@$SELF_SHA:"
contains "...with an age in days beside it" "$OUT" "day(s) ago"
# The line is useless if it is not next to the thing it describes. It must
# precede the resolution table, which is where a reader is looking.
AGE_LINE_NO="$(printf '%s\n' "$OUT" | grep -n "generated 2026-09-09T12:55:52Z" | head -n1 | cut -d: -f1)"
TABLE_LINE_NO="$(printf '%s\n' "$OUT" | grep -n "^Sibling resolution for " | head -n1 | cut -d: -f1)"
if [[ -n $AGE_LINE_NO && -n $TABLE_LINE_NO && $AGE_LINE_NO -lt $TABLE_LINE_NO ]]; then
  ok "...printed above the resolution table it describes"
else
  bad "...printed above the resolution table it describes" \
    "age line at [${AGE_LINE_NO:-<absent>}], table at [${TABLE_LINE_NO:-<absent>}]"
fi

# A lock with no created_at: the absence is STATED, and no date is invented.
# LOCK_OK's [lock] table carries no created_at, which is what the fixtures above
# have always written -- so this arm is also the one that would catch a helper
# that fell back to the clock.
mk_manifests "$LOCK_OK"
run_step "$FOUR"
check "an undated lock still clones cleanly" "$RC" "0"
contains "...and the absence of a generation time is stated" "$OUT" \
  "generation time not recorded in the lock"
lacks "...and no date is invented for it" "$OUT" "generated 20"
lacks "...and no age in days is invented either" "$OUT" "day(s) ago"

# A generation time in the FUTURE is a clock or a parse gone wrong. The
# timestamp is still reported verbatim -- it is what the record says -- but no
# day count is derived from it, because a confident wrong number beside a
# correct timestamp is the part a reader would act on.
LOCK_FUTURE="$TMPROOT/lock-future.toml"
{
  printf 'schema = "reprobuild.workspace.lock.v1"\n\n[lock]\nrepo = "codetracer"\n'
  printf 'created_at = "2099-01-01T00:00:00Z"\n\n'
  for n in "${IN_LOCK[@]}"; do
    printf '[[repo]]\nname = "%s"\npath = "%s"\nrevision = "%s"\n\n' "$n" "$n" "$(sha_of "$n")"
  done
} >"$LOCK_FUTURE"
mk_manifests "$LOCK_FUTURE"
run_step "$FOUR"
check "a lock dated in the future still clones cleanly" "$RC" "0"
contains "...and its recorded time is still reported verbatim" "$OUT" \
  "generated 2099-01-01T00:00:00Z"
lacks "...but no age in days is derived from it" "$OUT" "day(s) ago"

# No lock at all: nothing is said about a generation time, because there is no
# record to have one. "unknown" here would describe a lock that does not exist.
mk_manifests ""
run_step "nim-acp=dev"
check "no lock at all still succeeds" "$RC" "0"
lacks "...and nothing is claimed about a generation time" "$OUT" "Workspace lock codetracer@"
lacks "...and no date is printed" "$OUT" "generated 20"

# ===========================================================================
# 11. AN ENTRY THAT NAMES THE TRIGGERING REPOSITORY IS SKIPPED, NOT CLONED.
#
# Every sibling lands at `$GITHUB_WORKSPACE/../<name>`, and the runner's layout
# is `.../_work/<repo>/<repo>`, so for `<name>` equal to the triggering repo the
# destination IS `$GITHUB_WORKSPACE` -- already populated by `actions/checkout`.
# `authenticated-clone.sh` starts with `rm -rf <dest>`.
#
# RED against the unfixed action, and against run 35442038380 in
# codetracer-native-recorder (2026-09-19), whose `siblings:` list -- a reusable
# workflow's literal "what the codetracer core build needs" block, correct for
# five callers and self-naming for the sixth -- carried a bare
# `codetracer-native-recorder`:
#
#     metacraft-labs/codetracer-native-recorder -> 9652957... (lock)
#     ::error::clone failed for metacraft-labs/codetracer-native-recorder (git exit 128).
#     fatal: could not create work tree dir '.../codetracer-native-recorder/../
#     codetracer-native-recorder': File exists
#
# by which point the primary checkout had already been `rm -rf`'d. The entry is
# NOT a typo -- a static list cannot say "everyone but me" -- and the repo it
# asks for is already at exactly the path it would be put, at the commit under
# test. So the contract is a SKIP: the self entry is dropped, loudly, and every
# other entry is cloned exactly as it would have been without it.
#
# THE PROPERTY ASSERTED IS WHICH REPOS WERE CLONED AND WHICH SURVIVED, not the
# absence of exit 128. "Exited 0" alone would also be satisfied by a skip that
# drops everything, which is the over-broad mutant; the per-sibling revision
# checks are what refuse it.
#
# The fixture lock pins the TRIGGER ITSELF, as every real workspace lock does
# (the run above resolved `codetracer-native-recorder` from the lock at its own
# `$GITHUB_SHA`). That is what makes the unfixed action reach the clone: with
# a lock that does not name self it would stop earlier, at the membership
# error, and the case would be red for the wrong reason.
# ===========================================================================
LOCK_WITH_SELF="$TMPROOT/lock-with-self.toml"
{
  printf 'schema = "reprobuild.workspace.lock.v1"\n\n[lock]\nrepo = "codetracer"\n\n'
  printf '[[repo]]\nname = "codetracer"\npath = "codetracer"\nrevision = "%s"\n\n' "$SELF_SHA"
  for n in "${IN_LOCK[@]}"; do
    printf '[[repo]]\nname = "%s"\npath = "%s"\nrevision = "%s"\n\n' "$n" "$n" "$(sha_of "$n")"
  done
} >"$LOCK_WITH_SELF"
mk_manifests "$LOCK_WITH_SELF"

# `others_cloned <desc>` -- the four lock-pinned siblings are on disk at their
# locked revisions. This is the half of the contract that refuses an over-broad
# skip; it is asserted on every arm below.
others_cloned() { # <desc>
  local n
  for n in "${IN_LOCK[@]}"; do
    check "$1: $n is checked out at the locked revision" \
      "$("$REAL_GIT" -C "$WS_PARENT/$n" rev-parse HEAD 2>/dev/null)" "$(sha_of "$n")"
  done
}
# `primary_intact <desc>` -- `$GITHUB_WORKSPACE` was not `rm -rf`'d and no
# clone was written over it.
primary_intact() { # <desc>
  check "$1: the primary checkout is still in place" \
    "$([[ -f "$WS_PARENT/codetracer/PRIMARY-CHECKOUT" ]] && echo yes || echo no)" "yes"
  check "$1: and no clone was written over it" \
    "$([[ -e "$WS_PARENT/codetracer/.git" ]] && echo yes || echo no)" "no"
}
SELF_SKIP_LINE="skipping sibling entry"

# 11a. The live shape: the trigger FIRST, bare, in a list of otherwise-pinned
#      siblings. First matters twice over -- it is the probe sibling for
#      commit selection, and it was the first thing the clone loop reached.
run_step "codetracer
$FOUR"
check "a bare self entry first in the list: the step succeeds" "$RC" "0"
others_cloned "  ..."
primary_intact "  ..."
contains "  ...the skip is announced, naming the entry" "$OUT" \
  "${SELF_SKIP_LINE} 'codetracer'"
contains "  ...and the reason: it is the triggering repository" "$OUT" \
  "it names the triggering repository (metacraft-labs/codetracer)"
contains "  ...and where that repository already is" "$OUT" \
  "already checked out at \$GITHUB_WORKSPACE at $SELF_SHA"
lacks "  ...it is not in the resolution table" "$OUT" "metacraft-labs/codetracer -> "
lacks "  ...it is never handed to the clone helper" "$OUT" "clone failed for metacraft-labs/codetracer "
lacks "  ...and it raises no warning: the list is not wrong, it is shared" "$OUT" "::warning::"
contains "  ...the closing line counts what was cloned and what was skipped" "$OUT" \
  "Cloned 4 sibling(s) adjacent to the host checkout; 1 entry/entries naming the triggering repository (codetracer) were skipped"
contains "  ...and CT_SIBLING_PATHS is still exported" "$(<"$TMPROOT/github-env")" "CT_SIBLING_PATHS="
lacks "  ...without the trigger in it" "$(<"$TMPROOT/github-env")" "codetracer="

# 11b. Self in the MIDDLE, spelled with its own owner. The destination is
#      derived from the name, so `owner/name` collides exactly as `name` does;
#      an owner equal to $GITHUB_REPOSITORY's is nothing to warn about.
run_step "nim-everywhere
metacraft-labs/codetracer
nim-acp
nim-agent-harbor
nim-agents"
check "an owner-qualified self entry mid-list: the step succeeds" "$RC" "0"
others_cloned "  ..."
primary_intact "  ..."
contains "  ...and is skipped by name" "$OUT" "${SELF_SKIP_LINE} 'metacraft-labs/codetracer'"
lacks "  ...with no warning, since the owner is the trigger's own" "$OUT" "::warning::"

# 11c. Self under a DIFFERENT owner. Still a collision on `../codetracer` --
#      the primary checkout -- so still skipped; but the checkout standing in
#      for it is not the owner's copy that was asked for, and that is said.
run_step "other-org/codetracer
$FOUR"
check "a self entry under another owner: the step still succeeds" "$RC" "0"
others_cloned "  ..."
primary_intact "  ..."
contains "  ...the entry is skipped" "$OUT" "${SELF_SKIP_LINE} 'other-org/codetracer'"
contains "  ...with a warning that names the owner asked for and the one present" "$OUT" \
  "::warning::clone-siblings: the skipped entry 'other-org/codetracer' asks for owner 'other-org', but the checkout standing in for it at \$GITHUB_WORKSPACE is metacraft-labs/codetracer"

# 11d. Self with an explicit ref EQUAL to the commit under test. Redundant, not
#      contradictory: skipped without a warning.
run_step "codetracer=$SELF_SHA
$FOUR"
check "self pinned to \$GITHUB_SHA: the step succeeds" "$RC" "0"
others_cloned "  ..."
primary_intact "  ..."
contains "  ...the entry is skipped" "$OUT" "${SELF_SKIP_LINE} 'codetracer=$SELF_SHA'"
lacks "  ...and not warned about: it asks for the revision that is there" "$OUT" "::warning::"

# 11e. Self with an explicit ref that is NOT the checkout. The primary checkout
#      is not replaced, so the caller is not getting the revision they named,
#      and a skip that said nothing about that would be a silent override of
#      the caller -- the mirror image of the silent override this action
#      already refuses in section 9. `!=` changes nothing here: there is no
#      lock pin being overridden, there is a checkout being ignored.
run_step "codetracer!=dev
$FOUR"
check "self with a differing explicit ref: the step still succeeds" "$RC" "0"
others_cloned "  ..."
primary_intact "  ..."
contains "  ...the entry is skipped" "$OUT" "${SELF_SKIP_LINE} 'codetracer!=dev'"
contains "  ...with a warning naming the ref asked for and the revision present" "$OUT" \
  "::warning::clone-siblings: the skipped entry 'codetracer!=dev' asks for revision 'dev', but the triggering repository is checked out at $SELF_SHA"
lacks "  ...and it is not reported as a lock override: nothing was resolved from the lock for it" "$OUT" \
  "override a revision the workspace lock"

# 11f. The self entry is dropped BEFORE the lock is consulted. With a lock that
#      does not pin the trigger, an entry that reached PASS 1 would be filed as
#      a workspace-membership gap and fail the step -- so this arm is what pins
#      "skipped at parse time" rather than "skipped somewhere".
mk_manifests "$LOCK_OK"
run_step "codetracer
$FOUR"
check "self is skipped even when the lock does not pin the trigger" "$RC" "0"
others_cloned "  ..."
primary_intact "  ..."
lacks "  ...so it is never reported as unpinned" "$OUT" "pins no revision for these sibling(s)"

# 11g. A list that is NOTHING BUT the trigger. Nothing to clone, said as such,
#      exit 0 -- and the manifests repo is never fetched for a list that has
#      no sibling left to resolve.
run_step "codetracer"
check "a list consisting only of the trigger exits 0" "$RC" "0"
primary_intact "  ..."
contains "  ...saying that every entry named the triggering repository" "$OUT" \
  "No cross-repo siblings to clone: every entry (1) named the triggering repository metacraft-labs/codetracer"
lacks "  ...and never clones the manifests repo" "$OUT" "Cloning manifests repo"

# 11h. A GENUINE sibling whose name merely CONTAINS the trigger's is not self.
#      The comparison is whole-name equality, not a substring or prefix match:
#      `codetracer-launcher` beside `codetracer` is the fleet's own layout.
mk_repo codetracer-launcher >/dev/null
run_step "codetracer-launcher=dev
$FOUR"
check "a sibling whose name has the trigger's as a prefix is cloned" "$RC" "0"
others_cloned "  ..."
check "  ...codetracer-launcher is on disk" \
  "$([[ -d "$WS_PARENT/codetracer-launcher/.git" ]] && echo yes || echo no)" "yes"
lacks "  ...and was not mistaken for the trigger" "$OUT" "${SELF_SKIP_LINE} 'codetracer-launcher"

# ===========================================================================
# 12. THE DEFAULT IS THE TRIGGERING COMMIT'S OWN COMMITTED `repro.lock`.
#
# reprobuild-specs/Unified-Locking-And-Hooks.md §14.5: a repo's committed
# `repro.lock` records the commit (and integrity) of every develop-set sibling
# it was built against, and CI resolves siblings FROM IT unless the project
# opted into a record store. Before this, a bare entry resolved only from
# `metacraft-manifests`, so a repo with no record there could not run CI at all
# ("No workspace lock for ... in metacraft-labs/metacraft-manifests@latest"),
# however complete its own committed lock was.
#
# To prove "without contacting the record store", the manifests repo is DELETED
# from the fake GitHub for this whole section: any attempt to clone it fails,
# and the step must not even try.
#
# The pinned revision is deliberately NOT the branch tip (each repo gets a
# second commit after the pin is taken), so a clone that silently took the tip
# fails the revision check rather than passing by coincidence.
# ===========================================================================
rm -rf "$SRV/metacraft-labs/metacraft-manifests.git"

advance_repo() { # <name> -> new tip SHA; the old SHA stays reachable
  local name="$1" work="$TMPROOT/build/$1"
  printf 'advanced %s\n' "$name" >>"$work/README"
  git_q -C "$work" add README
  git_q -C "$work" -c user.name=CI -c user.email=ci@local commit --no-gpg-sign -m "advance $name"
  git_q -C "$work" push "$SRV/metacraft-labs/$name.git" dev
  "$REAL_GIT" -C "$work" rev-parse HEAD
}
ACP_PIN="$(sha_of nim-acp)"
AGENTS_PIN="$(sha_of nim-agents)"
ACP_TIP="$(advance_repo nim-acp)"
AGENTS_TIP="$(advance_repo nim-agents)"
check "fixture: the nim-acp tip moved past its pin" "$([[ $ACP_TIP != "$ACP_PIN" ]] && echo moved)" "moved"
check "fixture: the nim-agents tip moved past its pin" "$([[ $AGENTS_TIP != "$AGENTS_PIN" ]] && echo moved)" "moved"

# `mk_committed_lock <file> <dep-entry>...` — a committed lock as
# `repro lock refresh` writes it: the root entry plus one inline table per dep.
dep_entry() { # <name> <path> <revision> [<integrity>]
  local integ="${4-git-sha1:$3}"
  printf '{ name = "%s", path = "%s", coord_kind = "vcs", url = "https://github.com/metacraft-labs/%s", ref = "dev", revision = "%s", integrity = "%s", version = "", visibility = "public", participation = "", depends = "", groups = "" }' \
    "$1" "$2" "$1" "$3" "$integ"
}
mk_committed_lock() { # <file> <entry>...
  local f="$1" e
  shift
  {
    printf 'schema = "reprobuild.solved-graph-lock.v2"\n\n[lock]\nplatform = "amd64-linux"\noptimal = false\ninputs_digest = "fnv1a64:0"\nvariants = []\npackages = []\n'
    printf 'deps = [%s' "$(dep_entry codetracer . "$SELF_SHA")"
    for e in "$@"; do printf ', %s' "$e"; done
    printf ']\n'
  } >"$f"
}
CL_OK="$TMPROOT/committed-ok.lock"
mk_committed_lock "$CL_OK" \
  "$(dep_entry nim-acp ../nim-acp "$ACP_PIN")" \
  "$(dep_entry nim-agents ../nim-agents "$AGENTS_PIN")"

# 12a. Default (lock-store unset): bare entries resolve from the committed lock.
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="" run_step "nim-acp
nim-agents"
check "12a: bare siblings resolve from the committed repro.lock" "$RC" "0"
check "12a: nim-acp is at the committed pin, not the tip" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-acp" rev-parse HEAD 2>/dev/null)" "$ACP_PIN"
check "12a: nim-agents is at the committed pin, not the tip" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-agents" rev-parse HEAD 2>/dev/null)" "$AGENTS_PIN"
lacks "12a: the record store was not contacted" "$OUT" "Cloning manifests repo"
lacks "12a: and no record-store diagnostic appears" "$OUT" "metacraft-manifests"
contains "12a: the resolution table names the committed lock" "$OUT" "committed repro.lock"

# Path-free v3 locks resolve by dependency identity and exclude the self entry.
CL_V3="$TMPROOT/committed-v3.lock"
{
  printf 'schema = "reprobuild.solved-graph-lock.v3"\n[lock]\n'
  printf 'deps = [{ name = "nim-acp", self = "true", revision = "%s", integrity = "git-sha1:%s" }, { name = "nim-acp", revision = "%s", integrity = "git-sha1:%s" }]\n' "$SELF_SHA" "$SELF_SHA" "$ACP_PIN" "$ACP_PIN"
} >"$CL_V3"
COMMITTED_LOCK="$CL_V3" LOCK_STORE_UNDER_TEST="" run_step "nim-acp"
check "v3: a path-free committed lock resolves siblings" "$RC" "0"
check "v3: self is excluded and the named sibling pin is cloned" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-acp" rev-parse HEAD 2>/dev/null)" "$ACP_PIN"
lacks "v3: the record store is not contacted" "$OUT" "Cloning manifests repo"

# The multi-line layout reprobuild writes (codetracer's repro.lock since
# 2dc82b868): `deps = [` alone, one inline table per line, a `#` comment after
# the self entry, `]` alone. A reader that takes only the `deps = [` line sees
# no entries and refuses every sibling as unpinned.
CL_MULTI="$TMPROOT/committed-multiline.lock"
{
  printf 'schema = "reprobuild.solved-graph-lock.v3"\n[lock]\n'
  printf 'deps = [\n'
  printf '  { name = "codetracer", self = "true", revision = "%s", integrity = "git-sha1:%s" },\n' "$SELF_SHA" "$SELF_SHA"
  printf '  # The entry above is this repository itself.\n'
  printf '  { name = "nim-acp", revision = "%s", integrity = "git-sha1:%s" },\n' "$ACP_PIN" "$ACP_PIN"
  printf '  { name = "nim-agents", revision = "%s", integrity = "git-sha1:%s" }\n' "$AGENTS_PIN" "$AGENTS_PIN"
  printf ']\n'
} >"$CL_MULTI"
COMMITTED_LOCK="$CL_MULTI" LOCK_STORE_UNDER_TEST="" run_step "nim-acp
nim-agents"
check "multi-line: a multi-line committed lock resolves its siblings" "$RC" "0"
check "multi-line: nim-acp is at the committed pin" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-acp" rev-parse HEAD 2>/dev/null)" "$ACP_PIN"
check "multi-line: nim-agents, the entry after the comment and the last line, is at its pin" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-agents" rev-parse HEAD 2>/dev/null)" "$AGENTS_PIN"

# Legacy sibling paths are machine-local hints, never an alternate identity.
CL_STALE_PATH="$TMPROOT/committed-stale-path.lock"
mk_committed_lock "$CL_STALE_PATH" "$(dep_entry unrelated ../nim-acp "$ACP_PIN")"
COMMITTED_LOCK="$CL_STALE_PATH" LOCK_STORE_UNDER_TEST="" run_step "nim-acp"
check "v2: a stale path cannot impersonate a different dependency name" "$RC" "1"
contains "v2: the missing dependency is diagnosed" "$OUT" "nim-acp"

# 12b. A sibling the committed lock does not pin is a NAMED refusal, raised
#      before anything is cloned, naming the remedy — never a tip, never a
#      silent detour through a record store the project did not opt into.
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="" run_step "nim-acp
isonim"
check "12b: an unpinned sibling is refused" "$RC" "1"
contains "12b: the refusal names the sibling" "$OUT" "isonim"
contains "12b: and the remedy" "$OUT" "repro lock refresh"
check "12b: nothing was cloned" "$([[ -d $WS_PARENT/nim-acp ]] && echo cloned || echo none)" "none"
lacks "12b: the record store was not contacted" "$OUT" "Cloning manifests repo"

# 12c. No committed lock at all, with a bare entry: refused, naming the file.
COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" run_step "nim-acp"
check "12c: no committed lock + a bare entry is refused" "$RC" "1"
contains "12c: the refusal names repro.lock" "$OUT" "repro.lock"
lacks "12c: and does not fall back to the record store" "$OUT" "Cloning manifests repo"

# 12d. A committed pin that is a BRANCH NAME is not a pin.
CL_BRANCH="$TMPROOT/committed-branch.lock"
mk_committed_lock "$CL_BRANCH" "$(dep_entry nim-acp ../nim-acp main "")"
COMMITTED_LOCK="$CL_BRANCH" LOCK_STORE_UNDER_TEST="" run_step "nim-acp"
check "12d: a branch-name revision in the committed lock is refused" "$RC" "1"
contains "12d: ...naming the sibling" "$OUT" "nim-acp"
check "12d: nothing was cloned" "$([[ -d $WS_PARENT/nim-acp ]] && echo cloned || echo none)" "none"

# 12e. An integrity that names a DIFFERENT commit than the revision is a
#      self-contradictory record, and a contradiction is not resolved by
#      picking one side.
CL_CONTRA="$TMPROOT/committed-contra.lock"
mk_committed_lock "$CL_CONTRA" "$(dep_entry nim-acp ../nim-acp "$ACP_PIN" "git-sha1:$ACP_TIP")"
COMMITTED_LOCK="$CL_CONTRA" LOCK_STORE_UNDER_TEST="" run_step "nim-acp"
check "12e: revision/integrity disagreement is refused" "$RC" "1"
contains "12e: ...saying so" "$OUT" "integrity"

# 12f. The override protection survives the move: `=ref` replacing a committed
#      pin is reported, and refused under `on-lock-override: error`.
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="" run_step "nim-acp=dev"
check "12f: an override of a committed pin still clones under warn" "$RC" "0"
contains "12f: ...and is reported as an override" "$OUT" "override a revision the workspace lock already pins"
contains "12f: ...naming the committed pin" "$OUT" "$ACP_PIN"
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="" run_step "nim-acp=dev" "error"
check "12f: ...and is refused under on-lock-override: error" "$RC" "1"
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="" run_step "nim-acp=$ACP_PIN" "error"
check "12f: an explicit ref equal to the committed pin is not an override" "$RC" "0"

# 12g. All-explicit list with no committed lock: the lock is advisory, as it
#      is for the record store — warned, not failed.
COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" run_step "nim-acp=$ACP_PIN"
check "12g: an all-explicit list proceeds without a committed lock" "$RC" "0"
contains "12g: ...with a warning that overrides could not be checked" "$OUT" "::warning::"

# 12h. The opt-in still means the record store. With the store gone, the
#      record-store path must try it and fail loudly — it must not quietly
#      read the committed lock the project opted out of.
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="record-store" run_step "nim-acp"
check "12h: lock-store: record-store consults the record store" "$RC" "1"
contains "12h: ...and says it could not reach it" "$OUT" "Failed to clone manifests repo"

# 12i. An unknown lock-store is a configuration error, not a default.
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="records" run_step "nim-acp"
check "12i: an unknown lock-store value is refused" "$RC" "1"
contains "12i: ...naming the accepted values" "$OUT" "record-store"

# ---------------------------------------------------------------------------
# 13. An owner outside the token's scope: public is cloned with no credential,
#     anything else is still refused before a clone. The fixture server plays
#     GitHub, so a repository it serves is one an anonymous probe can read, and
#     one it does not serve answers the probe the way a private repository
#     answers an anonymous client.
# ---------------------------------------------------------------------------
mkdir -p "$SRV/aiken-lang"
"$REAL_GIT" clone -q --bare "$SRV/metacraft-labs/nim-pty.git" "$SRV/aiken-lang/stdlib.git"
git_q -C "$SRV/aiken-lang/stdlib.git" config uploadpack.allowAnySHA1InWant true
STDLIB_SHA="$(sha_of nim-pty)"
CL_FOREIGN="$TMPROOT/committed-foreign.lock"
FOREIGN_ENTRY="$(dep_entry stdlib ../stdlib "$STDLIB_SHA")"
mk_committed_lock "$CL_FOREIGN" "${FOREIGN_ENTRY//metacraft-labs\/stdlib/aiken-lang\/stdlib}"

# 13a. A public repository under a foreign owner is cloned at its lock pin.
COMMITTED_LOCK="$CL_FOREIGN" LOCK_STORE_UNDER_TEST="" run_step "aiken-lang/stdlib"
check "13a: a public foreign-owner sibling is cloned" "$RC" "0"
check "13a: ...at the revision the lock pins" \
  "$("$REAL_GIT" -C "$WS_PARENT/stdlib" rev-parse HEAD 2>/dev/null)" "$STDLIB_SHA"
contains "13a: ...and the step says no credential was used" "$OUT" "cloning it with no credential"
lacks "13a: ...and the coverage check did not refuse it" "$OUT" "the CI token for this job is scoped to"

# 13b. The same owner with a repository nothing can read anonymously is the
#      private case the coverage check exists for: refused by name, no clone.
COMMITTED_LOCK="$CL_FOREIGN" LOCK_STORE_UNDER_TEST="" run_step "aiken-lang/not-public"
check "13b: an unreadable foreign-owner sibling is refused" "$RC" "1"
contains "13b: ...by the coverage check, naming the owner" "$OUT" "owner(s) [aiken-lang]"
contains "13b: ...after saying what the anonymous read answered" "$OUT" \
  "an anonymous read of aiken-lang/not-public failed, so it is treated as private:"
check "13b: nothing was cloned" "$([[ -d $WS_PARENT/not-public ]] && echo cloned || echo none)" "none"

# 13c. One public entry must not vouch for a private entry of the same owner.
COMMITTED_LOCK="$CL_FOREIGN" LOCK_STORE_UNDER_TEST="" run_step "aiken-lang/stdlib
aiken-lang/not-public"
check "13c: a private entry beside a public one is still refused" "$RC" "1"
check "13c: ...before anything is cloned" "$([[ -d $WS_PARENT/stdlib ]] && echo cloned || echo none)" "none"

# 13d. An owner the token covers is not probed, so a private repository there
#      keeps its credential.
COMMITTED_LOCK="$CL_OK" LOCK_STORE_UNDER_TEST="" run_step "nim-acp"
check "13d: an in-scope sibling is unaffected" "$RC" "0"
lacks "13d: ...and is not treated as anonymous" "$OUT" "cloning it with no credential"

# 13e. The probe sends nothing, even from a checkout holding the job's token.
#      `actions/checkout` leaves that header in the repository's own config and
#      the step runs in that repository, so `ls-remote` would pick it up.
CHECKOUT_WITH_TOKEN="$TMPROOT/checkout-with-token"
"$REAL_GIT" init -q "$CHECKOUT_WITH_TOKEN"
"$REAL_GIT" -C "$CHECKOUT_WITH_TOKEN" config --local \
  http.https://github.com/.extraheader "AUTHORIZATION: basic JOBTOKEN"
check "13e: the fixture would hand a plain probe the token" \
  "$("$REAL_GIT" -C "$CHECKOUT_WITH_TOKEN" config --get-urlmatch http.extraheader \
    https://github.com/aiken-lang/stdlib)" "AUTHORIZATION: basic JOBTOKEN"
: >"$TMPROOT/probe-headers"
STEP_CWD="$CHECKOUT_WITH_TOKEN" COMMITTED_LOCK="$CL_FOREIGN" LOCK_STORE_UNDER_TEST="" \
  run_step "aiken-lang/stdlib"
check "13e: the sibling is cloned from that checkout" "$RC" "0"
check "13e: ...and the probe ran" "$([[ -s $TMPROOT/probe-headers ]] && echo ran || echo none)" "ran"
lacks "13e: ...with no credential" "$(<"$TMPROOT/probe-headers")" "JOBTOKEN"

# 13f. Nor can an ambient ~/.netrc or askpass helper answer for it: curl reads
#      the first through git, and either would turn a private repository into
#      one that looks public, and send a credential to another owner.
AMBIENT_HOME="$TMPROOT/ambient-home"
mkdir -p "$AMBIENT_HOME"
printf 'machine github.com login x password AMBIENT\n' >"$AMBIENT_HOME/.netrc"
: >"$TMPROOT/probe-ambient"
HOME="$AMBIENT_HOME" GIT_ASKPASS="$TMPROOT/askpass" COMMITTED_LOCK="$CL_FOREIGN" \
  LOCK_STORE_UNDER_TEST="" run_step "aiken-lang/stdlib"
check "13f: the sibling is cloned with ambient credentials present" "$RC" "0"
contains "13f: ...and the probe ran" "$(<"$TMPROOT/probe-ambient")" "ran"
lacks "13f: ...with no ~/.netrc in reach" "$(<"$TMPROOT/probe-ambient")" "netrc"
lacks "13f: ...and no askpass helper" "$(<"$TMPROOT/probe-ambient")" "askpass"

# ---------------------------------------------------------------------------
# 14. Placement at the WORKSPACE PATH the workspace manifest declares.
#
#     Before `workspace-manifest-repo` every sibling landed at `../<name>`. The
#     workspace declares `nim` at `codetracer-nim`, so a consumer whose tests
#     build `../codetracer-nim` found `../nim` and failed with the sibling
#     cloned (codetracer-native-backend's nim_sourcemap_test). Observed against
#     the unfixed step: section 14a's entry cloned to `$WS_PARENT/nim`, and
#     `$WS_PARENT/codetracer-nim` did not exist.
#
#     The fixture manifest is shaped like the real one: v2 fragments with a
#     `[repo]` table, a fragment whose FILE name is not its repo name
#     (`codemirror-state.toml` declaring `state`), a nested path, and other
#     tables after `[repo]` whose keys must not be read as the repo's.
# ---------------------------------------------------------------------------
NIM_SHA="$(mk_repo nim)"
STATE_SHA="$(mk_repo state)"
WSM_WORK="$TMPROOT/build/repro-workspace"
mk_workspace_manifest() { # <fragment-file>=<content>...
  local spec
  rm -rf "$SRV/metacraft-labs/repro-workspace.git" "$WSM_WORK"
  git_q init --bare -b latest "$SRV/metacraft-labs/repro-workspace.git"
  mkdir -p "$WSM_WORK/repos"
  git_q -C "$WSM_WORK" init -b latest .
  printf 'workspace root\n' >"$WSM_WORK/README.md"
  for spec in "$@"; do
    printf '%s' "${spec#*=}" >"$WSM_WORK/repos/${spec%%=*}"
  done
  git_q -C "$WSM_WORK" add -A
  git_q -C "$WSM_WORK" -c user.name=CI -c user.email=ci@local commit --no-gpg-sign -m manifest
  git_q -C "$WSM_WORK" push "$SRV/metacraft-labs/repro-workspace.git" latest
}
frag() { # <name> <path> -> a v2 fragment, CRLF-free, with a trailing table
  printf 'schema = "reprobuild.workspace.repo.v2"\n\n[repo]\nname = "%s"\npath = "%s"  # the workspace path\nurl_prefix = "metacraft-labs"\n\nremotes = [\n  { name = "upstream", url_prefix = "x", url_suffix = "y" },\n]\n\n[other]\nname = "not-the-repo"\npath = "not-the-path"\n' "$1" "$2"
}
mk_workspace_manifest \
  "nim.toml=$(frag nim codetracer-nim)" \
  "codemirror-state.toml=$(frag state codetracer/refs/codemirror-state)" \
  "nim-acp.toml=$(frag nim-acp nim-acp)"

# 14a. The manifest's path wins over the name, for a bare and an explicit entry
#      alike, and the table says where each sibling went.
WSM_UNDER_TEST="metacraft-labs/repro-workspace" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" \
  run_step "nim=$NIM_SHA
state=$STATE_SHA
nim-acp=$ACP_PIN"
check "14a: siblings placed from the workspace manifest clone" "$RC" "0"
check "14a: nim is at its workspace path codetracer-nim" \
  "$("$REAL_GIT" -C "$WS_PARENT/codetracer-nim" rev-parse HEAD 2>/dev/null)" "$NIM_SHA"
check "14a: ...and not at ../nim" "$([[ -e $WS_PARENT/nim ]] && echo present || echo absent)" "absent"
check "14a: a fragment whose file name is not the repo name is matched on [repo] name" \
  "$("$REAL_GIT" -C "$WS_PARENT/codetracer/refs/codemirror-state" rev-parse HEAD 2>/dev/null)" "$STATE_SHA"
check "14a: ...a key of a later table is not read as the repo's" \
  "$([[ -e $WS_PARENT/not-the-path ]] && echo present || echo absent)" "absent"
check "14a: a repo whose path is its name stays at ../<name>" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim-acp" rev-parse HEAD 2>/dev/null)" "$ACP_PIN"
contains "14a: the table names the workspace path" "$OUT" "at ../codetracer-nim (workspace path)"
contains "14a: CT_SIBLING_PATHS maps the name to the workspace path" \
  "$(<"$TMPROOT/github-env")" "nim=$WS_PARENT/codetracer-nim"
primary_intact "14a"

# 14b. Not opted in: `../<name>`, exactly as before, and the manifest is not
#      contacted.
WSM_UNDER_TEST="" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" run_step "nim=$NIM_SHA"
check "14b: without the opt-in the step still succeeds" "$RC" "0"
check "14b: ...and places nim at ../nim" \
  "$("$REAL_GIT" -C "$WS_PARENT/nim" rev-parse HEAD 2>/dev/null)" "$NIM_SHA"
lacks "14b: ...without reading a workspace manifest" "$OUT" "workspace manifest"

# 14c. A sibling the manifest does not declare has no workspace path: refused,
#      every such sibling named at once, before anything is cloned.
WSM_UNDER_TEST="metacraft-labs/repro-workspace" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" \
  run_step "nim=$NIM_SHA
nim-agents=$AGENTS_PIN
isonim=$(sha_of isonim)"
check "14c: an undeclared sibling is refused" "$RC" "1"
contains "14c: ...naming every undeclared sibling" "$OUT" "declares no repository named: nim-agents isonim"
check "14c: nothing was cloned" "$([[ -d $WS_PARENT/codetracer-nim ]] && echo cloned || echo none)" "none"

# 14d. An unreadable manifest is a refusal, never a silent `../<name>`.
WSM_UNDER_TEST="metacraft-labs/no-such-workspace" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" \
  run_step "nim=$NIM_SHA"
check "14d: an unreadable workspace manifest is refused" "$RC" "1"
contains "14d: ...saying which manifest" "$OUT" "could not read the workspace manifest metacraft-labs/no-such-workspace"
check "14d: ...and nothing was cloned at ../nim instead" "$([[ -d $WS_PARENT/nim ]] && echo cloned || echo none)" "none"

# 14e. A path that escapes the workspace, and a name declared twice, are
#      manifest defects; neither is cloned anywhere.
mk_workspace_manifest \
  "nim.toml=$(frag nim ../outside)" \
  "state-a.toml=$(frag state state)" \
  "state-b.toml=$(frag state other-state)"
WSM_UNDER_TEST="metacraft-labs/repro-workspace" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" \
  run_step "nim=$NIM_SHA
state=$STATE_SHA"
check "14e: an escaping path and a duplicate name are refused" "$RC" "1"
contains "14e: ...naming the escaping path" "$OUT" "nim=../outside(repos/nim.toml)"
contains "14e: ...and the duplicate's two fragments" "$OUT" "state(repos/state-a.toml,repos/state-b.toml)"
check "14e: nothing escaped the workspace" "$([[ -e $TMPROOT/outside ]] && echo escaped || echo contained)" "contained"

# 14f. A manifest that places some other name ON the primary checkout must not
#      be allowed to `rm -rf` the commit under test.
mk_workspace_manifest "nim.toml=$(frag nim codetracer)"
WSM_UNDER_TEST="metacraft-labs/repro-workspace" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" \
  run_step "nim=$NIM_SHA"
check "14f: a placement on the primary checkout is refused" "$RC" "1"
contains "14f: ...saying why" "$OUT" "which is the primary checkout"
primary_intact "14f"

# 14g. A malformed opt-in value costs no network.
WSM_UNDER_TEST="--upload-pack=touch $TMPROOT/pwned" COMMITTED_LOCK="" LOCK_STORE_UNDER_TEST="" \
  run_step "nim=$NIM_SHA"
check "14g: a malformed workspace-manifest-repo is refused" "$RC" "1"
check "14g: ...and nothing ran" "$([[ -e $TMPROOT/pwned ]] && echo ran || echo none)" "none"
WSM_UNDER_TEST="metacraft-labs/repro-workspace" WSM_REF_UNDER_TEST="-x" COMMITTED_LOCK="" \
  LOCK_STORE_UNDER_TEST="" run_step "nim=$NIM_SHA"
check "14g: a malformed workspace-manifest-ref is refused" "$RC" "1"

# 14h. Two names the manifest places at ONE path: the second clone would
#      replace the first, so it is refused before either is cloned.
mk_workspace_manifest \
  "nim.toml=$(frag nim shared-dir)" \
  "codemirror-state.toml=$(frag state shared-dir)"
WSM_UNDER_TEST="metacraft-labs/repro-workspace" WSM_REF_UNDER_TEST="" COMMITTED_LOCK="" \
  LOCK_STORE_UNDER_TEST="" run_step "nim=$NIM_SHA
state=$STATE_SHA"
check "14h: two siblings at one path are refused" "$RC" "1"
contains "14h: ...naming the path and both siblings" "$OUT" "shared-dir(nim,state)"
check "14h: ...and nothing was cloned" "$([[ -e $WS_PARENT/shared-dir ]] && echo cloned || echo none)" "none"

# 14i. A sibling nested inside another sibling's path survives when it is
#      listed FIRST: the outer repository is cloned before it, not over it.
#      Observed against the order-preserving clone loop: the outer clone
#      replaced its directory and `outer/refs/codemirror-state` was gone.
OUTER_SHA="$(mk_repo outer)"
mk_workspace_manifest \
  "outer.toml=$(frag outer outer)" \
  "codemirror-state.toml=$(frag state outer/refs/codemirror-state)"
WSM_UNDER_TEST="metacraft-labs/repro-workspace" WSM_REF_UNDER_TEST="" COMMITTED_LOCK="" \
  LOCK_STORE_UNDER_TEST="" run_step "state=$STATE_SHA
outer=$OUTER_SHA"
check "14i: nested placements clone" "$RC" "0"
check "14i: the outer sibling is at its path" \
  "$("$REAL_GIT" -C "$WS_PARENT/outer" rev-parse HEAD 2>/dev/null)" "$OUTER_SHA"
check "14i: ...and the inner one listed before it survived" \
  "$("$REAL_GIT" -C "$WS_PARENT/outer/refs/codemirror-state" rev-parse HEAD 2>/dev/null)" "$STATE_SHA"

echo
echo "assertions: $((PASS + FAIL))  pass: $PASS  fail: $FAIL"
if [[ $FAIL -gt 0 ]]; then
  echo "clone-siblings step: CONTRACTS BROKEN." >&2
  exit 1
fi
echo "clone-siblings step: all contracts hold."

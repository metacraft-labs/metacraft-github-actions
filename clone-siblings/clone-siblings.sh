#!/usr/bin/env bash
#
# clone-siblings.sh — the body of the `clone-siblings` composite action.
#
# WHY THIS IS A FILE AND NOT A `run:` BLOCK
# -----------------------------------------
# It used to be the `run:` block in ../clone-siblings/action.yml. A composite
# action's `run:` body is a TEMPLATE STRING, and GitHub's parser refuses one
# past a length limit — at which point the consumer's job never starts and the
# diagnostic names a file in THIS repo from inside somebody else's run. That
# happened on 2026-08-26 and took the mainline CI of every repo in the org down
# at once; `.github/assert-composite-run-size.sh` is the guard written after it,
# and its header prescribes exactly this remedy:
#
#     run: bash "${GITHUB_ACTION_PATH}/clone-siblings.sh"
#
# The body had 76 characters of headroom left against that budget, which is not
# enough to add a line of code, let alone the rationale for one. A script file
# has no template limit, is shellcheckable, and can be executed directly by
# ./clone-siblings-step-test.sh instead of being scraped out of YAML.
#
# INPUTS arrive as environment variables set by the action's `env:` block; see
# action.yml for what each one is and what its input is called. The five values
# that were `${{ }}` expressions are now: $GITHUB_ACTION_PATH, $GITHUB_SHA and
# $GITHUB_EVENT_NAME (runner builtins) plus $PR_BASE_SHA and $EVENT_BEFORE
# (passed through `env:`, because the runner exposes no builtin for either).
#
# PORTABILITY. Pure bash builtins plus `git`. No awk/sed/grep/coreutils: this
# step executes in the consumer's dev-env shell, which may be a minimal Nix bash
# with nothing else on PATH. Bash 3.2-clean — GitHub's macOS runner images ship
# 3.2, so no associative arrays and no `declare -n`.
set -euo pipefail

# shellcheck source=../ci-roots/route.sh
. "${GITHUB_ACTION_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}/../ci-roots/route.sh"

RESOLVER="${GITHUB_ACTION_PATH}/resolve-sibling-rev.sh"

# ---------------------------------------------------------------------------
# lock_age_days <iso-8601-instant> -> whole days between then and now, on stdout
#
# Returns non-zero and prints nothing when it cannot compute one. That is the
# whole contract: the timestamp itself is always printed by the caller, and the
# age is a convenience on top of it. There is no portable `date` that parses an
# arbitrary instant -- GNU takes `-d`, BSD/macOS takes `-j -f <format>` -- and
# this action runs on both, so both are tried and neither is assumed.
#
# A NEGATIVE OR ABSURD RESULT IS REFUSED RATHER THAN PRINTED. A runner with a
# skewed clock, or a `date` that parsed the string as something else entirely,
# would otherwise put a confident wrong number next to a correct timestamp --
# which is worse than printing no number at all, because the number is the part
# a reader will act on.
# ---------------------------------------------------------------------------
lock_age_days() { # <iso-8601>
  local ts="$1" then_s="" now_s days
  # GNU date.
  then_s=$(date -u -d "${ts}" +%s 2>/dev/null) || then_s=""
  if [ -z "${then_s}" ]; then
    # BSD/macOS date. `repro workspace lock` writes `%Y-%m-%dT%H:%M:%SZ`.
    then_s=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "${ts}" +%s 2>/dev/null) || then_s=""
  fi
  [ -n "${then_s}" ] || return 1
  case "${then_s}" in
  '' | *[!0-9-]*) return 1 ;;
  esac
  now_s=$(date -u +%s 2>/dev/null) || return 1
  days=$(( (now_s - then_s) / 86400 ))
  # Before the epoch of this project, or in the future: do not guess.
  [ "${days}" -ge 0 ] 2>/dev/null || return 1
  [ "${days}" -le 36500 ] 2>/dev/null || return 1
  printf '%s\n' "${days}"
}
MANIFESTS_REF="${INPUT_MANIFESTS_REF:-${MANIFESTS_REF:-latest}}"
PRIVATE_MANIFESTS_REF="${INPUT_PRIVATE_MANIFESTS_REF:-${MANIFESTS_REF}}"

case "${ON_LOCK_OVERRIDE:=warn}" in
warn | error) ;;
*)
  echo "::error::clone-siblings: 'on-lock-override' must be 'warn' or 'error' (got '${ON_LOCK_OVERRIDE}')."
  exit 1
  ;;
esac

# WHERE REVISIONS COME FROM (reprobuild-specs/Unified-Locking-And-Hooks.md
# §14.5). `committed` — the default — is the triggering commit's own committed
# `repro.lock`; `record-store` is the per-project opt-in to a team record store
# (`locks/<project>/<repo>/<sha>.toml` in the manifests repo). Exactly one of
# them is consulted, and neither ever falls back to the other: a project that
# did not opt into a record store must not have its siblings resolved from one
# it knows nothing about, and a project that did must not quietly lose it.
case "${LOCK_STORE:=committed}" in
committed | record-store) ;;
*)
  echo "::error::clone-siblings: 'lock-store' must be 'committed' (the default: the triggering commit's own repro.lock) or 'record-store' (the opt-in team record store in 'manifests-repo'); got '${LOCK_STORE}'."
  exit 1
  ;;
esac

# The explicit `siblings` input (if provided) overrides the repo-level
# `.github/sibling-repos` declaration; otherwise read the file. Both accept
# '#' comments and whitespace/newline separation.
if [ -n "${SIBLINGS_INPUT//[[:space:]]/}" ]; then
  RAW="${SIBLINGS_INPUT}"
else
  SIBS_FILE="${MCL_CONSUMER_ROOT}/.github/sibling-repos"
  if [ ! -f "${SIBS_FILE}" ]; then
    echo "No 'siblings' input and no .github/sibling-repos; no cross-repo siblings to clone."
    exit 0
  fi
  RAW="$(<"${SIBS_FILE}")"
fi
SIBLINGS=()
# On Windows, `actions/checkout@v4` respects git's `core.autocrlf=true` default
# and converts LF-in-repo to CRLF-in-worktree. With `IFS= read -r`, that
# trailing `\r` sticks to the last token on each line, and downstream
# comparisons (lock lookups, path lookups) then miss because the CR is a literal
# part of the value. Strip any `\r` per line before tokenising.
while IFS= read -r _line || [ -n "${_line}" ]; do
  _line="${_line%$'\r'}"
  _line="${_line%%#*}"
  for _tok in ${_line}; do
    # `_tok` inherits the CRLF too when the trailing CR was before a `#`
    # comment marker (rare); belt-and-braces trim.
    _tok="${_tok%$'\r'}"
    SIBLINGS+=("${_tok}")
  done
done <<<"${RAW}"
if [ "${#SIBLINGS[@]}" -eq 0 ]; then
  echo "No cross-repo siblings to clone."
  exit 0
fi

SELF="${GITHUB_REPOSITORY##*/}"

# ---------------------------------------------------------------------------
# Split entries into owner + name + optional explicit ref.
#
# An entry is `[owner/]name[!]=[ref]`. The owner half is optional and defaults
# to `sibling-owner`; the NAME half is the workspace-lock key and the directory
# the clone lands in, so `owner/` is stripped before either is used. The `=ref`
# split happens FIRST because a ref may itself contain `/` (a branch name),
# which would otherwise be mistaken for an owner separator.
#
# The `!` in `name!=ref` marks an override of a workspace-lock pin as
# DELIBERATE; see the override section below for why that acknowledgement is
# per-entry and not a single action-level switch. It is stripped only when there
# actually is an `=`: a trailing `!` on a bare entry is a typo, and left alone it
# would become a clone of a repository named `name!` — a 404 on a private repo,
# diagnosed several steps later as a wrong name.
# First word only; see the `sibling-owner` input description.
for _w in ${SIBLING_OWNER}; do
  DEFAULT_OWNER="${_w}"
  break
done
DEFAULT_OWNER="${DEFAULT_OWNER:-}"

NAMES=()
REFS=()
OWNERS=()
ACKED=()
NEED_LOCK=0
SELF_SKIPPED=0
for entry in "${SIBLINGS[@]}"; do
  rf=""
  ack=0
  case "${entry}" in
  *=*)
    spec="${entry%%=*}"
    rf="${entry#*=}"
    case "${spec}" in
    *'!')
      ack=1
      spec="${spec%'!'}"
      ;;
    esac
    ;;
  *) spec="${entry}" ;;
  esac
  case "${spec}" in
  */*)
    ow="${spec%%/*}"
    nm="${spec#*/}"
    ;;
  *)
    ow="${DEFAULT_OWNER}"
    nm="${spec}"
    ;;
  esac
  case "${nm}" in
  */*)
    echo "::error::sibling entry '${entry}' has more than one '/'; the form is [owner/]name[!]=[ref]."
    exit 1
    ;;
  esac
  case "${nm}" in
  *'!'*)
    echo "::error::sibling entry '${entry}' has a '!' in the repository name. The only place '!' is meaningful is immediately before the '=' of an explicit ref: 'name!=ref' means 'yes, I mean this override of the workspace-lock pin'."
    exit 1
    ;;
  esac
  if [ -z "${nm}" ]; then
    echo "::error::sibling entry '${entry}' has an empty repository name; the form is [owner/]name[!]=[ref]."
    exit 1
  fi
  # ---------------------------------------------------------------------------
  # AN ENTRY THAT NAMES THE TRIGGERING REPOSITORY IS NOT A SIBLING. It is skipped
  # here, by name, before it can reach the lock or the clone loop.
  #
  # Every sibling is cloned to `$GITHUB_WORKSPACE/../<name>`, and the runner
  # lays the primary checkout out as `.../_work/<repo>/<repo>` — so for
  # `<name>` equal to the triggering repo that destination IS
  # `$GITHUB_WORKSPACE`, which `actions/checkout` has already populated with the
  # commit under test. `authenticated-clone.sh` begins with `rm -rf <dest>`, so
  # "cloning" such an entry first deletes the primary checkout out from under
  # the running job and then fails to create a work tree over its own cwd (git
  # exit 128, `could not create work tree dir ... File exists`). That is not a
  # hypothetical: run 35442038380 in codetracer-native-recorder died exactly
  # there.
  #
  # WHY SKIP RATHER THAN FAIL. The entry is not a typo. The same `siblings:`
  # list can be correct for one caller and self-naming for another: a reusable
  # workflow that clones "the workspace the codetracer core build needs" names
  # `codetracer-native-recorder` because the core build requires it beside the
  # checkout — and that list is right for the five callers that are not the
  # native recorder, and names the trigger for the one that is. A static list
  # cannot express "everyone but me", and the repo the entry asks for is already
  # present at exactly the path the entry would put it, at the commit under
  # test. The requirement is satisfied; the clone is the only thing wrong.
  #
  # KEYED BY NAME, NOT BY OWNER. The collision is on the DESTINATION directory,
  # which is derived from the name alone; an `other-owner/<self>` entry would
  # land on the primary checkout just the same. An owner that differs from
  # `$GITHUB_REPOSITORY`'s is reported, because the checkout that stands in for
  # the clone is from the triggering owner, not the requested one.
  #
  # AN EXPLICIT `=<ref>` ON SELF CANNOT BE HONOURED. The checkout is at
  # `$GITHUB_SHA` and nothing here will replace it. A ref that names that same
  # commit is redundant and skipped quietly; any other ref is skipped with a
  # `::warning::` naming both revisions, because the caller asked for a
  # revision this step is not going to give them.
  #
  # The skip happens BEFORE the entry is appended, so the trigger is never
  # asked of the lock (a `pull_request` lock is keyed by the PR BASE and would
  # answer with a revision that is not the checkout's), never counted toward
  # `NEED_LOCK`, never used as the probe sibling, and never in the resolution
  # table. What IS said is said here, at the point of decision, so a reader of
  # the job log sees a decision and not an omission.
  if [ "${nm}" = "${SELF}" ]; then
    SELF_SKIPPED=$((SELF_SKIPPED + 1))
    echo "clone-siblings: skipping sibling entry '${entry}': it names the triggering repository (${GITHUB_REPOSITORY}), which is already checked out at \$GITHUB_WORKSPACE at ${GITHUB_SHA}. A sibling is cloned to \$GITHUB_WORKSPACE/../<name>, and for '${nm}' that is \$GITHUB_WORKSPACE itself; cloning there would destroy the primary checkout. The triggering repository is never a sibling of itself, so this entry is dropped and the remaining entries proceed."
    if [ -n "${ow}" ] && [ "${ow}" != "${GITHUB_REPOSITORY%%/*}" ]; then
      echo "::warning::clone-siblings: the skipped entry '${entry}' asks for owner '${ow}', but the checkout standing in for it at \$GITHUB_WORKSPACE is ${GITHUB_REPOSITORY}. If a different owner's copy of '${nm}' was genuinely meant, it cannot be placed at ../${nm}: that path is the primary checkout."
    fi
    if [ -n "${rf}" ] && [ "${rf}" != "${GITHUB_SHA}" ]; then
      echo "::warning::clone-siblings: the skipped entry '${entry}' asks for revision '${rf}', but the triggering repository is checked out at ${GITHUB_SHA} and this step will not replace the primary checkout. That revision is NOT what the job runs against. Drop the '=${rf}' from this entry, or check out the revision you want as the trigger."
    fi
    continue
  fi
  NAMES+=("${nm}")
  REFS+=("${rf}")
  OWNERS+=("${ow}")
  ACKED+=("${ack}")
  [ -z "${rf}" ] && NEED_LOCK=1
done
if [ "${#NAMES[@]}" -eq 0 ]; then
  echo "No cross-repo siblings to clone: every entry (${SELF_SKIPPED}) named the triggering repository ${GITHUB_REPOSITORY}, which is already checked out at \$GITHUB_WORKSPACE."
  exit 0
fi

# ---------------------------------------------------------------------------
# An explicit `name=ref` override is a REVISION, and it was the one revision in
# this action nothing checked.
#
# `resolve-sibling-rev.sh` shape-checks every revision it reads out of a lock
# (its `check_rev_shape`), for two reasons that are on the record. A value like
# `main` makes CI build a branch TIP, which is the silent, unpinned resolve this
# whole mechanism exists to prevent. And a value starting with `-` is not a
# refspec at all: this step substitutes it into `git fetch <remote> <rev>`, git
# parses options AFTER the remote, and `--upload-pack=<cmd>` is handed to
# `sh -c` — command execution on the runner, after which the fetch SUCCEEDS and
# the step goes green.
#
# The override path reached `git fetch` without passing through any of that,
# because it never goes near the resolver. Same substitution, same git, so it
# gets the same standard.
#
# The check is a whitelist over the characters a branch, tag or SHA can contain,
# which is deliberately narrower than `git check-ref-format`: everything this org
# actually passes today (`main`, `mcr-backend-integration`, `refs/heads/dev`, a
# 40-hex SHA) is inside it, and everything that makes git do something other than
# name a revision — a leading `-`, whitespace, `;`, `$`, `:`, `~`, `^`, `?`, `*`,
# `[`, `\` — is outside it.
ref_shape_ok() { # <ref>
  local r="$1" i=0 c
  [ -n "${r}" ] || return 1
  case "${r}" in
  -* | .* | /*) return 1 ;;
  */ | *.) return 1 ;;
  *..* | *//* | *@\{*) return 1 ;;
  *.lock) return 1 ;;
  esac
  while [ "${i}" -lt "${#r}" ]; do
    c="${r:${i}:1}"
    case "${c}" in
    [0-9A-Za-z._/-]) ;;
    *) return 1 ;;
    esac
    i=$((i + 1))
  done
  return 0
}

is_sha40() { # <rev>
  local r="$1" i=0 c
  [ "${#r}" -eq 40 ] || return 1
  while [ "${i}" -lt 40 ]; do
    c="${r:${i}:1}"
    case "${c}" in
    [0-9a-f]) ;;
    *) return 1 ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# Validated before ANYTHING is cloned — including the manifests repo — so a
# hostile or malformed entry costs no network and leaves no half-populated
# workspace parent behind. Whether an override is REPRODUCIBLE is a separate
# question that needs the lock to answer, so it is asked in PASS 1 below.
BAD_REFS=""
for i in "${!NAMES[@]}"; do
  [ -z "${REFS[$i]}" ] && continue
  ref_shape_ok "${REFS[$i]}" || BAD_REFS="${BAD_REFS} ${NAMES[$i]}=${REFS[$i]}"
done
if [ -n "${BAD_REFS}" ]; then
  echo "::error::refusing sibling override(s) whose revision is not a usable ref:${BAD_REFS}"
  echo "::error::An override revision is substituted into 'git fetch <remote> <rev>'. git parses options after the remote, so a value beginning with '-' is an OPTION, and '--upload-pack=<cmd>' executes <cmd> on this runner. A revision must be a plain branch name, tag or 40-hex commit SHA: [0-9A-Za-z._/-] only, not starting with '-', '.' or '/'."
  exit 1
fi

# ---------------------------------------------------------------------------
# WHERE EACH SIBLING IS PLACED: the workspace manifest, when the caller names
# one (`workspace-manifest-repo`).
#
# A sibling used to land at `../<name>` unconditionally. That is the workspace
# layout only while a repo's NAME equals its workspace PATH, and the manifest
# does not promise that: the `nim` repository is declared
# `name = "nim"`, `path = "codetracer-nim"`, so a consumer whose tests build
# `../codetracer-nim` found `../nim` instead and failed on a sibling CI had in
# fact cloned. The resolver has always known the two differ
# (resolve-sibling-rev.sh's header; its `nim -> codetracer-nim` contract), but
# a revision was all this step ever asked it for.
#
# Neither lock can answer the placement question. A committed `repro.lock`
# (solved-graph-lock v3) records no paths by design (a v2 `path` was a
# machine-local hint, never an identity; see `load_committed_lock`), and an
# explicit `name=ref` entry consults no lock at all. The `repos/*.toml`
# fragments of the workspace manifest are the declaration, so placement is read
# from them and from nothing else: no guessing from the remote URL, no
# per-consumer table of exceptions.
#
# Opt-in, because every consumer pins this action fleet-wide and a new clone of
# a private repository is a new way for every one of their jobs to fail. A
# caller that opts in has made the manifest authoritative, so everything that
# would make a placement a guess is a refusal (see `resolve_placements`).
#
# Validated here, with the override refs, so a malformed value costs no network
# and leaves nothing half-cloned.
WSM_REPO="${WORKSPACE_MANIFEST_REPO:-}"
WSM_REPO="${WSM_REPO//[[:space:]]/}"
WSM_REF="${INPUT_WORKSPACE_MANIFEST_REF:-}"
WSM_REF="${WSM_REF//[[:space:]]/}"
WSM_OWNER=""
if [ -n "${WSM_REPO}" ]; then
  case "${WSM_REPO}" in
  */*/* | /* | */ | -* | .*)
    echo "::error::clone-siblings: 'workspace-manifest-repo' must be owner/name (got '${WSM_REPO}')."
    exit 1
    ;;
  */*) ;;
  *)
    echo "::error::clone-siblings: 'workspace-manifest-repo' must be owner/name (got '${WSM_REPO}')."
    exit 1
    ;;
  esac
  # The same whitelist as an override ref, and for the same reason: the value
  # is substituted into a git command line.
  if ! ref_shape_ok "${WSM_REPO}"; then
    echo "::error::clone-siblings: 'workspace-manifest-repo' '${WSM_REPO}' is not a usable owner/name: [0-9A-Za-z._-] only on each side of the '/'."
    exit 1
  fi
  WSM_OWNER="${WSM_REPO%%/*}"
  if [ -n "${WSM_REF}" ] && ! ref_shape_ok "${WSM_REF}"; then
    echo "::error::clone-siblings: 'workspace-manifest-ref' '${WSM_REF}' is not a usable branch or tag: [0-9A-Za-z._/-] only, not starting with '-', '.' or '/'."
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# The git credential for everything this step clones.
#
# This used to be a token embedded in every clone URL plus, in each sibling's own
# `.git/config`, a catch-all `url.<credentialed github.com>.insteadOf` covering
# the whole of github.com. That left a live App token in the `.git/config` of
# every sibling clone and every submodule of every sibling clone — files that sit
# next to the workspace, get archived as artifacts, and on this org's self-hosted
# runners survive into the next job — and it authenticated every github.com fetch
# those clones ever made, third parties included. A URL-borne credential is also
# the one shape git hands to `credential approve` on success, so on a runner with
# a `credential.helper` it was additionally written to `~/.git-credentials`.
#
# It is now an `http.https://github.com/<owner>/.extraHeader` in THIS STEP's
# process environment. Child processes inherit it (including `git submodule
# update --recursive`, at every depth); nothing else does, and nothing writes it
# down.
#
# THE SCOPE IS DERIVED, not configured: it is the exact set of owners this step
# is about to clone from — every sibling's owner plus the owners of the manifest
# repos. A sibling this action can name is therefore a sibling this action can
# authenticate, by construction.
# shellcheck source=../git-auth/scoped-git-auth.sh
. "${GIT_AUTH_DIR}/scoped-git-auth.sh"

CLONE_OWNERS=()
add_owner() {
  local o="$1" e
  [ -z "${o}" ] && return 0
  for e in ${CLONE_OWNERS[@]+"${CLONE_OWNERS[@]}"}; do
    [ "${e}" = "${o}" ] && return 0
  done
  CLONE_OWNERS+=("${o}")
}
# A PUBLIC REPOSITORY OUTSIDE THE TOKEN'S OWNERS IS CLONED WITH NO CREDENTIAL.
#
# The coverage check below exists because a PRIVATE repository under an owner
# the token does not cover answers 404, which reads as a typo. A public one has
# neither problem: it needs no token, and the rest of the job never needs one
# for it either, so widening `token-owner` for it would only hand this
# organisation's token to another one. codetracer-cardano-recorder's
# `aiken-lang/stdlib` is the first such sibling.
#
# The probe is what keeps the check honest: it is made with credentials and
# prompts disabled, and with HOME moved so an ambient ~/.netrc or global git
# config has nothing to offer, so a private repository, a typo and an
# unreachable GitHub all fail it, stay in scope and reach the coverage check as
# before. That check then says the token does not cover the owner, which is the
# wrong reading of a network or TLS failure, so the probe's own error is printed
# first: it is the only place a public repository's failed probe can be told
# from a private one. The error cannot hold a credential, since none was sent.
#
# Disabling the helper is not enough. This step runs in the primary checkout,
# and `ls-remote`, unlike `clone`, reads that repository's config, where
# `actions/checkout` leaves `http.https://github.com/.extraheader` holding the
# job's token. So the probe clears that key by its full name: a plain
# `http.extraHeader=` is less specific than the URL-scoped entry, and git keeps
# the more specific one (https://git-scm.com/docs/git-config#Documentation/git-config.txt-httpltURLgt).
owner_in_job_scope() { # <owner>
  local t
  for t in ${JOB_TOKEN_OWNERS}; do
    [ "${t}" = "$1" ] && return 0
  done
  return 1
}
PROBE_ERROR=""
publicly_readable() { # <owner> <name>
  PROBE_ERROR="$(HOME="${RUNNER_TEMP:-/tmp}/clone-siblings-probe-no-home" GIT_CONFIG_GLOBAL=/dev/null GIT_ASKPASS='' SSH_ASKPASS='' \
    GIT_TERMINAL_PROMPT=0 git -c credential.helper= -c core.askPass= \
    -c http.https://github.com/.extraHeader= ls-remote \
    "https://github.com/$1/$2" HEAD 2>&1 >/dev/null)"
}
for i in "${!OWNERS[@]}"; do
  ow="${OWNERS[$i]}"
  if [ -n "${JOB_TOKEN_OWNERS//[[:space:]]/}" ] && ! owner_in_job_scope "${ow}"; then
    if publicly_readable "${ow}" "${NAMES[$i]}"; then
      echo "${ow}/${NAMES[$i]} is public and outside the token's owners [${JOB_TOKEN_OWNERS}]; cloning it with no credential."
      continue
    fi
    echo "clone-siblings: an anonymous read of ${ow}/${NAMES[$i]} failed, so it is treated as private: ${PROBE_ERROR}"
  fi
  add_owner "${ow}"
done
# Every entry may have been public; the scoped credential still needs an owner.
[ "${#CLONE_OWNERS[@]}" -eq 0 ] && add_owner "${DEFAULT_OWNER}"
# The manifest owners are added unconditionally, because the lock is now
# consulted for EVERY entry and not only for the bare ones. See "WHY THE LOCK IS
# READ EVEN WHEN NOTHING RESOLVES FROM IT" below.
# Only when the record store is what will be read: a committed-lock resolve
# contacts no manifests repo, so it needs no credential for one.
if [ "${LOCK_STORE}" = "record-store" ]; then
  add_owner "$(scoped_git_auth_owner_of "${MANIFESTS_REPO}")"
  if [ -n "${PRIVATE_MANIFESTS_REPO}" ]; then
    add_owner "$(scoped_git_auth_owner_of "${PRIVATE_MANIFESTS_REPO}")"
  fi
fi
# The workspace manifest is cloned in this step too, so it is in the scope for
# the same reason the record store is.
[ -n "${WSM_OWNER}" ] && add_owner "${WSM_OWNER}"

if [ "${#CLONE_OWNERS[@]}" -eq 0 ]; then
  echo "::error::no GitHub owner to clone from: 'sibling-owner' is empty and no sibling entry is spelled owner/name."
  exit 1
fi

export TOKEN_OWNERS="${CLONE_OWNERS[*]}"
export SCOPED_GIT_AUTH_REWRITES=1
export SCOPED_GIT_AUTH_MASK=1
scoped_git_auth_build
scoped_git_auth_export
scoped_git_auth_report

# ---------------------------------------------------------------------------
# The coupling this action used to hide.
#
# The sibling owner was hard-coded to `metacraft-labs` here while `setup-nix`'s
# `token-owner` defaulted to the same string in a different file. Nothing tied
# them together, and while the CI token authenticated all of github.com nothing
# had to: a mismatch simply worked. It no longer does — an owner outside
# `setup-nix`'s scope gets a 404 on a private repo, which reads as a wrong
# repository name — so the disagreement is detected here, by name, before
# anything is cloned.
if [ -n "${JOB_TOKEN_OWNERS//[[:space:]]/}" ]; then
  TOKEN_OWNERS="${JOB_TOKEN_OWNERS}" \
    scoped_git_auth_require_covered "clone-siblings" \
    ${CLONE_OWNERS[@]+"${CLONE_OWNERS[@]}"} || exit 1
fi

# ---------------------------------------------------------------------------
# WHY THE LOCK IS READ EVEN WHEN NOTHING RESOLVES FROM IT
#
# The manifest repo used to be cloned only when at least one entry was bare
# (`NEED_LOCK`). That made the most dangerous sibling list in existence — one
# where EVERY entry carries an explicit `=ref` — the one list this action never
# checked against anything: it could not know that four of those refs were
# replacing revisions the lock was pinning correctly, because it never looked at
# the lock. That is not hypothetical. It is what a proposed fix to
# `codetracer`'s isonim siblings would have done: pin all nine to `=dev`, of
# which four were already, correctly, pinned by the lock. CI would have gone on
# passing while those four silently became moving branch tips.
#
# So the lock is now read whenever there is anything to clone. What `NEED_LOCK`
# still decides is whether it is REQUIRED: a bare entry has no other source of a
# revision, so for it a missing or unreadable lock is fatal exactly as before.
# When every entry is explicit the lock is advisory — it is consulted to detect
# overrides, and if it cannot be read the step says so and continues, because it
# would have continued without even trying before this change.
#
# MANIFEST LAYERS. `LAYER_ARGS` accumulates one `--manifest-dir` per layer,
# least specific FIRST — the order is the resolver's precedence order
# (reprobuild-specs/Workspace-And-Develop-Mode.md §"Layering Rules": a repo
# declared in several layers is deduplicated with the more specific layer taking
# precedence). With no `private-manifests-repo` this is a one-element list, i.e.
# byte-for-byte the single-layer resolve every consumer already gets.
MAN=""
LOCK_SHA=""
LAYER_ARGS=()

lock_unavailable() { # <reason>
  # Fatal when something has to resolve FROM the lock; otherwise the override
  # check is the only casualty, and losing it must not fail a job that never
  # asked the lock for anything.
  if [ "${NEED_LOCK}" -eq 1 ]; then
    echo "::error::$1"
    exit 1
  fi
  echo "::warning::$1 Every sibling in this list carries an explicit ref, so nothing needed a revision FROM the lock and the clones proceed — but this run cannot tell you whether any of those refs is replacing a revision the lock pins."
  LAYER_ARGS=()
}

# ---------------------------------------------------------------------------
# THE COMMITTED LOCK (lock-store: committed, the default).
#
# `repro lock refresh` writes one `deps` inline table per develop-set sibling
# into the repo's committed `repro.lock`, on ONE line:
#
#   deps = [{ name = "x", coord_kind = "vcs", url = "…",
#             ref = "dev", revision = "<commit>", integrity = "git-sha1:<commit>",
#             … }, { … }]
#
# That line is the whole input. It is read with bash builtins only (see
# PORTABILITY above), and read STRICTLY: this is a statement about which
# commits CI builds, so a value that is not a commit id, or an integrity that
# names a different commit than the revision, is a defect to report — never a
# value to guess around.
#
# CL_STATE: "ok" (lock read), "absent" (no repro.lock in the checkout),
# "unreadable" (present but not a solved-graph lock we can read; CL_WHY says
# why). The per-sibling lookup reports the resolver's exit-code vocabulary so
# PASS 1 treats both stores alike: 0 found, 4 not pinned, 5 malformed entry.
# ---------------------------------------------------------------------------
CL_FILE="${MCL_CONSUMER_ROOT}/repro.lock"
CL_STATE=""
CL_WHY=""
CL_NAMES=()
CL_SELF=()
CL_REVS=()
CL_INTEGS=()

cl_field() { # <inline-table-body> <key> -> value on stdout; rc 1 when absent
  local body=", $1" key="$2" rest
  case "${body}" in
  *", ${key} = \""*) ;;
  *) return 1 ;;
  esac
  rest="${body#*", ${key} = \""}"
  printf '%s' "${rest%%\"*}"
}

load_committed_lock() {
  local line deps entry body schema_ok=0 legacy=0 self
  if [ ! -f "${CL_FILE}" ]; then
    CL_STATE="absent"
    return 0
  fi
  deps=""
  local in_deps=0 item
  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line%$'\r'}"
    if [ "${in_deps}" -eq 1 ]; then
      # The multi-line layout reprobuild writes: one inline table per line,
      # `#` comment lines among them, `]` alone on the last line. Joined
      # here into the one-line form the reader below takes apart.
      item="${line#"${line%%[![:space:]]*}"}"
      case "${item}" in
      '' | '#'*) continue ;;
      ']'*) in_deps=0; continue ;;
      esac
      item="${item%,}"
      deps="${deps:+${deps}, }${item}"
      continue
    fi
    case "${line}" in
    'schema = "reprobuild.solved-graph-lock.v2"') schema_ok=1; legacy=1 ;;
    'schema = "reprobuild.solved-graph-lock.v3"') schema_ok=1 ;;
    'deps = [') deps=""; in_deps=1 ;;
    'deps = ['*) deps="${line#deps = [}" ;;
    esac
  done <"${CL_FILE}"
  if [ "${schema_ok}" -ne 1 ]; then
    CL_STATE="unreadable"
    CL_WHY="it does not declare a supported solved-graph-lock schema (v2 or v3) (regenerate it with 'repro lock refresh')"
    return 0
  fi
  deps="${deps%]}"
  CL_STATE="ok"
  while [ -n "${deps}" ]; do
    case "${deps}" in
    '{ '*' }'*) ;;
    *)
      CL_STATE="unreadable"
      CL_WHY="its deps array is not a list of inline tables"
      return 0
      ;;
    esac
    entry="${deps%%" }"*}"
    body="${entry#"{ "}"
    deps="${deps#"${entry} }"}"
    deps="${deps#", "}"
    CL_NAMES+=("$(cl_field "${body}" name)")
    self="$(cl_field "${body}" self || true)"
    # Only v2's root marker survives migration; sibling paths are not identities.
    if [ "${legacy}" -eq 1 ] && [ "$(cl_field "${body}" path || true)" = "." ]; then
      self="true"
    fi
    CL_SELF+=("${self}")
    CL_REVS+=("$(cl_field "${body}" revision)")
    CL_INTEGS+=("$(cl_field "${body}" integrity)")
  done
}

is_commit_id() { # <rev>: a full 40-hex (sha1) or 64-hex (sha256) object id
  local r="$1" i=0 c
  [ "${#r}" -eq 40 ] || [ "${#r}" -eq 64 ] || return 1
  while [ "${i}" -lt "${#r}" ]; do
    c="${r:${i}:1}"
    case "${c}" in
    [0-9a-f]) ;;
    *) return 1 ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# committed_lock_rev <sibling> -> revision on stdout; rc 0 / 4 / 5 as above,
# with the reason for a 5 on stderr.
committed_lock_rev() {
  local name="$1" i rev integ
  for i in "${!CL_NAMES[@]}"; do
    [ "${CL_SELF[$i]}" = "true" ] && continue
    if [ "${CL_NAMES[$i]}" = "${name}" ]; then
      rev="${CL_REVS[$i]}"
      integ="${CL_INTEGS[$i]}"
      if ! is_commit_id "${rev}"; then
        echo "committed repro.lock: the entry for '${name}' records revision '${rev}', which is not a commit id. A lock pins commits; a branch name here would build whatever that branch points at when the job runs." >&2
        return 5
      fi
      case "${integ}" in
      git-sha1:* | git-sha256:*)
        if [ "${integ#*:}" != "${rev}" ]; then
          echo "committed repro.lock: the entry for '${name}' is self-contradictory: revision ${rev} but integrity ${integ} names a different commit. Re-pin it with 'repro lock refresh'." >&2
          return 5
        fi
        ;;
      esac
      printf '%s' "${rev}"
      return 0
    fi
  done
  return 4
}

if [ "${LOCK_STORE}" = "committed" ]; then
  load_committed_lock
  case "${CL_STATE}" in
  ok)
    LOCK_SHA="${GITHUB_SHA}"
    echo "Resolving siblings from the committed repro.lock of ${SELF}@${GITHUB_SHA} (lock-store: committed); no record store is consulted."
    ;;
  absent)
    lock_unavailable "No committed repro.lock in ${GITHUB_REPOSITORY} at ${GITHUB_SHA} (looked for ${CL_FILE}). With lock-store: committed (the default) a sibling's revision comes from the triggering commit's own repro.lock. THE FIX: name the siblings in ${SELF}'s repro.nim (a 'pinned:' block for one CI only clones, a 'uses:' edge for one the build reads), run 'repro lock refresh' in ${SELF}, and commit the repro.lock it writes. If this project deliberately keeps its locks in a team record store instead, set 'lock-store: record-store'."
    ;;
  *)
    lock_unavailable "The committed repro.lock of ${SELF}@${GITHUB_SHA} cannot be read: ${CL_WHY}."
    ;;
  esac
else
MAN="${RUNNER_TEMP}/metacraft-manifests"
rm -rf "${MAN}"
# Credential-free URL. Authentication rides the scoped extraHeader installed
# above, which covers this repo's owner because the scope was derived from
# `manifests-repo` itself.
MAN_URL="https://github.com/${MANIFESTS_REPO}.git"
echo "Cloning manifests repo on branch '${MANIFESTS_REF}'..."
if ! git clone --depth 1 --branch "${MANIFESTS_REF}" "${MAN_URL}" "${MAN}"; then
  lock_unavailable "Failed to clone manifests repo from ${MAN_URL} on branch ${MANIFESTS_REF}."
else
  LAYER_ARGS+=(--manifest-dir "${MAN}")

  # The org/team-private layer, when the caller declares one. It is cloned with
  # the SAME token — a private manifest repo is access-controlled by definition,
  # so a failure to clone it is never a silent downgrade to the public layer:
  # that would resolve private siblings to whatever the public layer happens to
  # say, or fail much later with a misleading diagnostic. When the lock is only
  # advisory the whole check is dropped rather than run against half the layers,
  # for the same reason: a partial layer set can report an override that is not
  # one, or miss one that is.
  if [ -n "${PRIVATE_MANIFESTS_REPO}" ]; then
    PRIV_MAN="${RUNNER_TEMP}/metacraft-manifests-private"
    rm -rf "${PRIV_MAN}"
    PRIV_URL="https://github.com/${PRIVATE_MANIFESTS_REPO}.git"
    echo "Cloning PRIVATE manifests repo on branch '${PRIVATE_MANIFESTS_REF}'..."
    if ! git clone --depth 1 --branch "${PRIVATE_MANIFESTS_REF}" "${PRIV_URL}" "${PRIV_MAN}"; then
      lock_unavailable "Failed to clone the private manifests repo ${PRIVATE_MANIFESTS_REPO} on branch ${PRIVATE_MANIFESTS_REF}. A private manifest layer was declared, so resolving siblings from the public layer alone would silently drop every pin the private layer owns. Check that the CI App token has read access to it."
    else
      LAYER_ARGS+=(--manifest-dir "${PRIV_MAN}")
    fi
  fi
fi

# Which commit's lock to use; `--no-walk` needs that commit itself locked. See
# "WHICH COMMIT'S LOCK" at the top of action.yml.
if [ "${#LAYER_ARGS[@]}" -gt 0 ]; then
  case "${GITHUB_EVENT_NAME}" in
  pull_request) CANDS="${PR_BASE_SHA:-}" ;;
  push) CANDS="${GITHUB_SHA} ${EVENT_BEFORE:-}" ;;
  *) CANDS="${GITHUB_SHA}" ;;
  esac
  for c in ${CANDS}; do
    [ -z "${c}" ] && continue
    [ "${c}" = "0000000000000000000000000000000000000000" ] && continue
    probe_rc=0
    "${RESOLVER}" --repo "${SELF}" --sibling "${NAMES[0]}" \
      "${LAYER_ARGS[@]}" --sha "${c}" --no-walk >/dev/null || probe_rc=$?
    # Exit 4 — "a lock exists for this commit, but no manifest layer names the
    # probed sibling" — is an answer ABOUT THE SIBLING, not about the lock. The
    # lock was found, so this commit IS the locked commit, and it is the right
    # commit for every other sibling in the list. Treating it as "the lock
    # cannot be used" made the whole step's success depend on whether the first
    # lock-resolved entry happened to be a member of the workspace project, and
    # reported a membership gap as a corrupt artifact. The per-sibling pass
    # below reports it by name instead.
    if [ "${probe_rc}" -eq 0 ] || [ "${probe_rc}" -eq 4 ]; then
      LOCK_SHA="${c}"
      break
    fi
    # Exit 3 is the resolver's only "this commit is not locked" answer, and the
    # only one worth trying the next candidate for. What is left (5 malformed,
    # 6 self-contradictory) means a lock EXISTS but cannot be trusted. Falling
    # through to the next candidate would bury that behind the generic "no lock"
    # error below and could pin siblings from a DIFFERENT commit, so stop here.
    if [ "${probe_rc}" -ne 3 ]; then
      echo "::error::Workspace lock for ${SELF}@${c} exists but cannot be used (resolve-sibling-rev exit ${probe_rc}); see its diagnostic above."
      exit 1
    fi
  done
  if [ -z "${LOCK_SHA}" ]; then
    LAYERS_DESC="${MANIFESTS_REPO}@${MANIFESTS_REF}"
    if [ -n "${PRIVATE_MANIFESTS_REPO}" ]; then
      LAYERS_DESC="${LAYERS_DESC} or ${PRIVATE_MANIFESTS_REPO}@${PRIVATE_MANIFESTS_REF}"
    fi
    lock_unavailable "No workspace lock for ${SELF} (candidates: ${CANDS}). No reprobuild locks/<project>/${SELF}/<sha>.toml exists in ${LAYERS_DESC}. (Legacy repo-workspaces <sha>.xml records are not locks: support was removed on 2026-09-29.) The commit must be published through the workspace tooling ('repro workspace lock' / the reprobuild pre-push hook), and its lock pushed to the manifest repo."
  else
    echo "Resolved workspace-lock commit for ${SELF}: ${LOCK_SHA}"
    # WHEN THE PINS WERE GENERATED, printed beside the pins themselves.
    #
    # Every line below says WHICH revision a sibling is at and none of them said
    # WHEN that set of revisions was a fact about a real workspace. A lock from
    # this morning and a lock from four months ago produce byte-identical
    # resolution tables, so "the fix I just landed is not in this build" reads
    # as a wiring defect until somebody goes to the manifests repo and looks the
    # record up by hand. That happened, across six runs, for want of one line --
    # and `created_at` was already in the file `resolve-sibling-rev.sh` had open.
    #
    # Reported, never enforced. Age is NOT a defect: a lock is a statement about
    # a workspace that existed, and an old one is still true. Failing on age
    # would be a guess about which of two true statements the job wanted. So
    # this prints and nothing more, and nothing downstream branches on it.
    #
    # A failure here is not a failure of the step. The resolver already answered
    # the question that matters (this commit IS locked) before we got here, and
    # a missing timestamp -- a lock whose [lock] table has no created_at -- must
    # not take down a clone that would otherwise work.
    LOCK_CREATED_AT=""
    LOCK_CREATED_AT=$("${RESOLVER}" --repo "${SELF}" --print-created-at \
      "${LAYER_ARGS[@]}" --sha "${LOCK_SHA}" --no-walk 2>/dev/null) || LOCK_CREATED_AT=""
    case "${LOCK_CREATED_AT}" in
    "" | unknown)
      LOCK_AGE_NOTE="generation time not recorded in the lock"
      ;;
    *)
      LOCK_AGE_NOTE="generated ${LOCK_CREATED_AT}"
      age_days=$(lock_age_days "${LOCK_CREATED_AT}") || age_days=""
      [ -n "${age_days}" ] && LOCK_AGE_NOTE="${LOCK_AGE_NOTE} (${age_days} day(s) ago)"
      ;;
    esac
    echo "Workspace lock ${SELF}@${LOCK_SHA}: ${LOCK_AGE_NOTE}"
  fi
fi
fi # lock-store: record-store

# ---------------------------------------------------------------------------
# PASS 1 — resolve every revision. Nothing is cloned yet.
#
# Resolution used to be interleaved with cloning under `set -e`, so the first
# sibling the lock could not answer for aborted the step with some of the others
# already on disk. Two things were wrong with that. A caller bringing N repos
# onto the lock at once learned about them one CI run at a time; and the
# workspace parent was left half-populated, which the next step then builds
# against.
#
# Resolver exit 4 gets its own bucket. It means "a lock exists and no manifest
# layer pins this sibling", which is a statement about the WORKSPACE MEMBERSHIP
# of that repo — its project does not declare it — and not about the health of
# the lock. The others (5 malformed, 6 self-contradictory) are lock defects and
# still stop everything at once.
#
# EVERY entry is asked of the lock, including one that carries an explicit ref.
# The answer does not change what an explicit entry clones; it changes what this
# step can SAY about it, which is the difference between an override you can see
# in the log and one nobody finds out about for a week.
declare -a REVS=() SRCS=() LOCKREVS=()
MISSING=""
OVERRIDES=()
for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}"
  ref="${REFS[$i]}"

  lock_rev=""
  if [ -n "${LOCK_SHA}" ]; then
    rrc=0
    if [ "${LOCK_STORE}" = "committed" ]; then
      lock_rev="$(committed_lock_rev "${name}" 2>"${RUNNER_TEMP}/resolve.err")" || rrc=$?
    else
      lock_rev="$("${RESOLVER}" --repo "${SELF}" --sibling "${name}" \
        "${LAYER_ARGS[@]}" --sha "${LOCK_SHA}" --no-walk 2>"${RUNNER_TEMP}/resolve.err")" || rrc=$?
    fi
    if [ "${rrc}" -ne 0 ]; then
      lock_rev=""
      # 5 (malformed) and 6 (contradictory) are lock defects. For a BARE entry
      # they are fatal, as they always have been. For an explicit one the
      # revision does not come from the lock at all, so the defect costs only
      # the override check — a warning, not a new way for this action to fail a
      # job that used to pass.
      if [ "${rrc}" -ne 4 ] && [ "${rrc}" -ne 3 ]; then
        printf '%s\n' "$(<"${RUNNER_TEMP}/resolve.err")" >&2
        if [ -z "${ref}" ]; then
          echo "::error::Workspace lock for ${SELF}@${LOCK_SHA} exists but cannot be used for sibling '${name}' (resolve-sibling-rev exit ${rrc}); see its diagnostic above."
          exit 1
        fi
        echo "::warning::The workspace lock for ${SELF}@${LOCK_SHA} could not be read for sibling '${name}' (resolve-sibling-rev exit ${rrc}). '${name}' carries an explicit ref so it still clones, but this run cannot tell you whether that ref is replacing a revision the lock pins."
      fi
    fi
  fi

  if [ -z "${ref}" ]; then
    if [ -n "${lock_rev}" ]; then
      REVS+=("${lock_rev}")
      SRCS+=("lock")
      LOCKREVS+=("${lock_rev}")
    else
      MISSING="${MISSING} ${name}"
      REVS+=("")
      SRCS+=("missing")
      LOCKREVS+=("")
    fi
    continue
  fi

  REVS+=("${ref}")
  LOCKREVS+=("${lock_rev}")
  if [ -z "${lock_rev}" ]; then
    # The legitimate escape hatch: the lock has nothing to say about this repo,
    # so the caller's ref is the only answer there is. It still pins nothing
    # unless it is a SHA, and that is worth one line in the log — but it is not
    # an override of anything.
    SRCS+=("explicit")
    if ! is_sha40 "${ref}"; then
      echo "::warning::sibling '${name}' is pinned by the explicit entry '${name}=${ref}', not by the workspace lock, and '${ref}' is not a 40-hex commit SHA. This build is therefore not reproducible for '${name}': it resolves to wherever that ref points right now. The lock does not pin '${name}' at all, so the lasting fix is to declare it in ${SELF}'s project manifest."
    fi
  elif [ "${ref}" = "${lock_rev}" ]; then
    # Names exactly what the lock names, so nothing is overridden and nothing is
    # warned about. Reported in the table with its own label all the same,
    # because a hand-written SHA that agrees today starts overriding the moment
    # the lock moves — and there is an entry in this org's fleet in exactly that
    # state right now.
    SRCS+=("explicit-agrees")
  else
    SRCS+=("override")
    [ "${ACKED[$i]}" -eq 1 ] || OVERRIDES+=("${name}|${lock_rev}|${ref}")
  fi
done

if [ -n "${MISSING}" ] && [ "${LOCK_STORE}" = "committed" ]; then
  echo "::error::The committed repro.lock of ${SELF}@${GITHUB_SHA} pins no revision for these sibling(s):${MISSING}. Nothing was cloned. A committed lock records the develop set its repo was built against, so these repos are not part of what ${SELF}'s lock describes."
  echo "::error::THE FIX: name them in ${SELF}'s repro.nim, in a 'pinned:' block of its package (a sibling CI only clones) or through a 'uses:' edge (one its build reads), run 'repro lock refresh' in ${SELF}, and commit the repro.lock it writes. 'repro lock refresh' records only what repro.nim derives; the 'depends' edges of the workspace manifest's repos/${SELF}.toml do not reach the lock. Siblings are matched by repo NAME (or a '../<name>' path). Do NOT reach for '<name>=<branch>': cloning a branch tip is the unpinned build this step refuses to do."
  exit 1
fi
if [ -n "${MISSING}" ]; then
  FIX_IN="${MANIFESTS_REPO}"
  if [ -n "${PRIVATE_MANIFESTS_REPO}" ]; then
    FIX_IN="${FIX_IN} (or ${PRIVATE_MANIFESTS_REPO}, for repos that belong in the private layer)"
  fi
  echo "::error::The workspace lock for ${SELF}@${LOCK_SHA} pins no revision for these sibling(s):${MISSING}. The lock is intact — it answered for the others — so this is not a corrupt or stale lock. A lock can only pin what its project declares, and these repos are not members of the workspace project that lock describes, so it has nothing to say about them."
  echo "::error::THE FIX, in this order. (1) Declare them in ${SELF}'s project manifest in ${FIX_IN}; the next lock then pins them, and every lock after that, with nothing left to maintain. Siblings are keyed by repo NAME, which can differ from the workspace path, so check the spelling before concluding a repo is missing. (2) Only where (1) is genuinely impossible, name a revision explicitly with a '<name>=<40-hex sha>' entry in 'siblings' — a commit SHA, never a branch. Do NOT reach for '<name>=<branch>' to clear this error: cloning a branch tip is precisely the unpinned, unreproducible fallback this action refuses to have. And do NOT add a ref to entries this error does not name — those are pinned correctly right now, and adding one would un-pin them."
  exit 1
fi

# ---------------------------------------------------------------------------
# PASS 1b — resolve every PLACEMENT. Still nothing is cloned.
#
# PLACES[i] is the workspace-root-relative path sibling i is cloned at. Without
# `workspace-manifest-repo` it is the NAME, i.e. `../<name>`, as it always was.
# With it, it is the `path` of the `repos/*.toml` fragment whose `[repo] name`
# is the sibling's name (see the input's description and the comment where it
# is validated).
#
# Fragment FILE names are not repo names (`repos/codemirror-state.toml` declares
# `name = "state"`), so every fragment is read and matched on its `name` key.
# The reader is bash builtins only, like the rest of this step, and reads only
# what it needs: the `name` and `path` keys of the `[repo]` table.
declare -a PLACES=()
for i in "${!NAMES[@]}"; do PLACES+=("${NAMES[$i]}"); done

# path_shape_ok <path>: a workspace-root-relative path that can only name a
# directory below the workspace root. The rules reprobuild applies to a
# fragment's `path` (no absolute or drive path, no `..` or `.` segment, no
# empty segment), plus the character whitelist the override refs use, because
# the value becomes a `git` destination argument.
path_shape_ok() { # <path>
  local p="$1" seg rest
  ref_shape_ok "${p}" || return 1
  rest="${p}/"
  while [ -n "${rest}" ]; do
    seg="${rest%%/*}"
    rest="${rest#*/}"
    case "${seg}" in
    '' | . | ..) return 1 ;;
    esac
  done
  return 0
}

# toml_value <rhs>: the value of a `key = <rhs>` line, quotes removed and any
# trailing comment dropped. Basic and literal strings only, which is all a
# fragment's `name` and `path` ever are.
toml_value() { # <rhs>
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  case "${v}" in
  \"*) v="${v#\"}" && v="${v%%\"*}" ;;
  \'*) v="${v#\'}" && v="${v%%\'*}" ;;
  *)
    v="${v%%#*}"
    v="${v%"${v##*[![:space:]]}"}"
    ;;
  esac
  printf '%s' "${v}"
}

resolve_placements() {
  local wsm="${RUNNER_TEMP}/workspace-manifest" f line key val in_repo nm pth i j
  local -a FR_NAMES=() FR_PATHS=() FR_FILES=()
  local undeclared="" dup="" badpath=""
  rm -rf "${wsm}"
  # Shallow and blob-less, then only `repos/` is checked out: the fragments are
  # a few hundred small files in a repository that also carries the
  # workspace's history, docs and journals. A server that cannot filter sends
  # the blobs anyway, which costs bandwidth and changes nothing else.
  local -a clone_args=(clone --quiet --depth 1 --filter=blob:none --sparse --no-tags)
  [ -n "${WSM_REF}" ] && clone_args+=(--branch "${WSM_REF}")
  echo "Reading sibling placements from the workspace manifest ${WSM_REPO}${WSM_REF:+@${WSM_REF}}..."
  if ! git "${clone_args[@]}" "https://github.com/${WSM_REPO}.git" "${wsm}" ||
    ! git -C "${wsm}" sparse-checkout set repos; then
    echo "::error::clone-siblings: could not read the workspace manifest ${WSM_REPO}${WSM_REF:+ at '${WSM_REF}'} (see git's message above). 'workspace-manifest-repo' makes that manifest the authority on where each sibling is placed, so cloning at a guessed '../<name>' instead would put a sibling whose name differs from its workspace path where nothing looks for it. Nothing was cloned. Check that the repository exists and that the CI token can read it, or remove 'workspace-manifest-repo' to keep the '../<name>' placement."
    exit 1
  fi
  for f in "${wsm}"/repos/*.toml; do
    [ -f "${f}" ] || continue
    in_repo=0
    nm=""
    pth=""
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      case "${line}" in
      '' | '#'*) continue ;;
      '['*)
        in_repo=0
        [ "${line%%]*}" = "[repo" ] && in_repo=1
        continue
        ;;
      esac
      [ "${in_repo}" -eq 1 ] || continue
      key="${line%%=*}"
      [ "${key}" = "${line}" ] && continue
      key="${key%"${key##*[![:space:]]}"}"
      val="$(toml_value "${line#*=}")"
      case "${key}" in
      name) nm="${val}" ;;
      path) pth="${val}" ;;
      esac
    done <"${f}"
    [ -n "${nm}" ] || continue
    FR_NAMES+=("${nm}")
    FR_PATHS+=("${pth}")
    FR_FILES+=("${f#"${wsm}"/}")
  done
  if [ "${#FR_NAMES[@]}" -eq 0 ]; then
    echo "::error::clone-siblings: the workspace manifest ${WSM_REPO}${WSM_REF:+@${WSM_REF}} has no repos/*.toml fragment declaring a [repo] name, so it cannot be the manifest 'workspace-manifest-repo' should name. Nothing was cloned."
    exit 1
  fi

  for i in "${!NAMES[@]}"; do
    local hit=-1
    for j in "${!FR_NAMES[@]}"; do
      [ "${FR_NAMES[$j]}" = "${NAMES[$i]}" ] || continue
      if [ "${hit}" -ge 0 ]; then
        dup="${dup} ${NAMES[$i]}(${FR_FILES[$hit]},${FR_FILES[$j]})"
        continue
      fi
      hit="${j}"
    done
    if [ "${hit}" -lt 0 ]; then
      undeclared="${undeclared} ${NAMES[$i]}"
      continue
    fi
    # A fragment without `path` keeps the repo at its name, which is what
    # reprobuild does with it.
    pth="${FR_PATHS[$hit]:-${NAMES[$i]}}"
    if ! path_shape_ok "${pth}"; then
      badpath="${badpath} ${NAMES[$i]}=${pth}(${FR_FILES[$hit]})"
      continue
    fi
    PLACES[i]="${pth}"
  done

  if [ -n "${undeclared}${dup}${badpath}" ]; then
    [ -n "${undeclared}" ] && echo "::error::clone-siblings: the workspace manifest ${WSM_REPO} declares no repository named:${undeclared}. Its fragments are matched on their [repo] name, which can differ from the fragment's file name and from the workspace path; check the spelling. A repository the workspace does not declare has no workspace path, so there is nowhere correct to put it. Declare it ('repro ws repos add'), or drop it from 'siblings'."
    [ -n "${dup}" ] && echo "::error::clone-siblings: the workspace manifest ${WSM_REPO} declares these names in more than one fragment:${dup}. One repository has one workspace path; fix the manifest."
    [ -n "${badpath}" ] && echo "::error::clone-siblings: the workspace manifest ${WSM_REPO} declares a path this step will not clone into:${badpath}. A path must be workspace-root-relative, use [0-9A-Za-z._/-] only, and contain no empty, '.' or '..' segment."
    echo "::error::clone-siblings: nothing was cloned."
    exit 1
  fi

  # A sibling placed ON the primary checkout would be `rm -rf`'d into it by the
  # clone below. The entry naming the triggering repository was already
  # dropped by name; this catches a manifest that gives some other name the
  # checkout's own path.
  local consumer_base="${MCL_CONSUMER_ROOT//\\//}"
  consumer_base="${consumer_base%/}"
  consumer_base="${consumer_base##*/}"
  for i in "${!NAMES[@]}"; do
    if [ "${PLACES[$i]}" = "${consumer_base}" ]; then
      echo "::error::clone-siblings: the workspace manifest ${WSM_REPO} places sibling '${NAMES[$i]}' at '${PLACES[$i]}', which is the primary checkout of ${GITHUB_REPOSITORY}. Cloning there would delete the commit under test. Nothing was cloned."
      exit 1
    fi
  done

  # Two siblings placed at ONE path: the second clone would `rm -rf` the first
  # and the job would build against whichever came last, with both reported as
  # cloned. Duplicate NAMES were refused above; this is two names, two
  # fragments, one `path`.
  local clash=""
  for i in "${!NAMES[@]}"; do
    for j in "${!NAMES[@]}"; do
      [ "${j}" -gt "${i}" ] || continue
      [ "${PLACES[$i]}" = "${PLACES[$j]}" ] || continue
      clash="${clash} ${PLACES[$i]}(${NAMES[$i]},${NAMES[$j]})"
    done
  done
  if [ -n "${clash}" ]; then
    echo "::error::clone-siblings: the workspace manifest ${WSM_REPO} places more than one sibling at the same path:${clash}. Each clone replaces the directory it lands in, so only the last would survive. Fix the manifest. Nothing was cloned."
    exit 1
  fi
}
if [ -n "${WSM_REPO}" ]; then
  resolve_placements
fi

# ---------------------------------------------------------------------------
# The resolution table. One line per sibling, on every run, whether or not
# anything is wrong — an accidental override has to be visible in a log that
# SUCCEEDED, which is the only kind of log this case ever produced.
if [ -n "${LOCK_SHA}" ] && [ "${LOCK_STORE}" = "committed" ]; then
  echo "Sibling resolution for ${SELF} (committed repro.lock at ${SELF}@${LOCK_SHA}):"
elif [ -n "${LOCK_SHA}" ]; then
  echo "Sibling resolution for ${SELF} (workspace lock ${SELF}@${LOCK_SHA}):"
else
  echo "Sibling resolution for ${SELF} (no workspace lock was consulted):"
fi
for i in "${!NAMES[@]}"; do
  case "${SRCS[$i]}" in
  lock) note="" ;;
  explicit) note="  <- the lock does not pin this repo" ;;
  explicit-agrees) note="  <- the same revision the lock pins" ;;
  override)
    if [ "${ACKED[$i]}" -eq 1 ]; then
      note="  <- acknowledged with '!='; the lock pins ${LOCKREVS[$i]}"
    else
      note="  <- UNACKNOWLEDGED; the lock pins ${LOCKREVS[$i]}"
    fi
    ;;
  *) note="" ;;
  esac
  # The placement, when the workspace manifest moved it off `../<name>`.
  place=""
  [ "${PLACES[$i]}" != "${NAMES[$i]}" ] && place=" at ../${PLACES[$i]} (workspace path)"
  echo "  ${OWNERS[$i]}/${NAMES[$i]} -> ${REVS[$i]} (${SRCS[$i]})${place}${note}"
done

# ---------------------------------------------------------------------------
# An explicit ref that replaces a revision the lock PINS.
#
# This is the dangerous half of `name=ref`, and until now it happened in
# complete silence. A bare `name` means "whatever the lock pins"; adding `=ref`
# to it takes a repo that was pinned, reproducibly, and turns it into whatever
# that ref points at when the job runs. Nothing about that is visible in a green
# build: CI keeps passing, and the drift surfaces days later somewhere that
# looks unrelated. This action already fails loudly on a MISSING lock for
# exactly this reason; an override of a lock that EXISTS is the same loss of
# reproducibility, chosen rather than suffered.
#
# WHY THE ACKNOWLEDGEMENT IS PER-ENTRY. `name!=ref` says "yes, I mean this one".
# The alternative — one action-level switch that permits overrides for the whole
# list — reproduces the exact mistake this check was written after: a caller
# under pressure sets the switch once, and from then on every entry in the list,
# including the ones the lock was pinning perfectly well, is silently exempt.
# That is the near-miss, restored as a feature. An acknowledgement that has to
# be written on the entry it applies to cannot spread on its own, and shows up
# in a diff next to the thing it excuses.
#
# WHY THE DEFAULT IS `warn` AND NOT `error`. Every consumer of this action pins
# `@main`, so a new hard failure lands on all of them at once with no way to
# prepare. A sweep of the org found real callers overriding lock pins today —
# one `.github/sibling-repos` in which 15 of 21 explicit entries name a repo the
# lock pins, including a 40-hex pin that has drifted from the lock's. Failing by
# default would take those workflows out the moment this merged, which is the
# fleet-wide outage this change exists to prevent, arriving as the change
# itself. So the default is loud and non-breaking; a repo that has acknowledged
# its overrides sets `on-lock-override: error` and can never regress; and the
# default flips once the fleet is clean, at which point every deliberate
# override is already spelled `!=` and nothing breaks at the flip.
if [ "${#OVERRIDES[@]}" -gt 0 ]; then
  OV_HEAD="clone-siblings: ${#OVERRIDES[@]} sibling entry/entries override a revision the workspace lock already pins for ${SELF}@${LOCK_SHA}."
  if [ "${ON_LOCK_OVERRIDE}" = "error" ]; then
    echo "::error::${OV_HEAD}"
  else
    echo "::warning::${OV_HEAD} This build is NOT reproducible from the lock."
  fi
  for r in "${OVERRIDES[@]}"; do
    rn="${r%%|*}"
    rest="${r#*|}"
    echo "    ${rn}: the lock pins ${rest%%|*} -> this entry requests '${rest#*|}'"
  done
  echo "  IF THE PIN IS WHAT YOU WANT (it usually is): delete the '=<ref>' and leave the bare name. The lock then keeps the repo pinned for every future commit, with nothing to maintain."
  echo "  IF THE OVERRIDE IS DELIBERATE: spell it '<name>!=<ref>'. It is per-entry on purpose, so acknowledging one override cannot quietly exempt the rest of the list. The entries above become:"
  for r in "${OVERRIDES[@]}"; do
    rn="${r%%|*}"
    rest="${r#*|}"
    echo "      ${rn}!=${rest#*|}"
  done
  if [ "${ON_LOCK_OVERRIDE}" != "error" ]; then
    echo "  This is a warning and not a failure only because this action is consumed at '@main' fleet-wide. Once this repo's overrides are all acknowledged, set 'on-lock-override: error' so it cannot regress."
  fi

  # The Actions job summary, so an override is visible on the run's summary page
  # and not only to whoever opens the raw log of one job out of fifteen. A
  # warning nobody is shown is the same as no warning, which is what the silent
  # version of this was.
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo "### clone-siblings: workspace-lock pin overridden"
      echo ""
      echo "\`${SELF}\` cloned ${#OVERRIDES[@]} sibling(s) at a revision **other than** the one the workspace lock pins, so this build is not reproducible from the lock."
      echo ""
      echo "| sibling | lock pins | entry requests |"
      echo "| --- | --- | --- |"
      for r in "${OVERRIDES[@]}"; do
        rn="${r%%|*}"
        rest="${r#*|}"
        echo "| \`${rn}\` | \`${rest%%|*}\` | \`${rest#*|}\` |"
      done
      echo ""
      echo "Delete the \`=<ref>\` to keep the pin, or spell it \`<name>!=<ref>\` to acknowledge the override."
    } >>"${GITHUB_STEP_SUMMARY}" 2>/dev/null || true
  fi

  if [ "${ON_LOCK_OVERRIDE}" = "error" ]; then
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# PASS 2 — clone, now that every revision is known and legal.
#
# Shallowest placement first. A workspace path may nest inside another
# sibling's (`codetracer/refs/codemirror-state` inside `codetracer`), and every
# clone starts by replacing its destination directory, so cloning the outer
# repository second would delete the inner one it contains. An ancestor path
# always has fewer segments than its descendants, so ordering by segment count
# is enough; within one depth the input order is kept. Without the workspace
# manifest every placement is one segment and the order is the input order.
CLONE_ORDER=()
_depth=1
while [ "${#CLONE_ORDER[@]}" -lt "${#NAMES[@]}" ]; do
  for i in "${!NAMES[@]}"; do
    _segs="${PLACES[$i]//[!\/]/}"
    [ "$((${#_segs} + 1))" -eq "${_depth}" ] && CLONE_ORDER+=("${i}")
  done
  _depth=$((_depth + 1))
done
SIBLING_PATHS=""
for i in "${CLONE_ORDER[@]}"; do
  name="${NAMES[$i]}"
  owner="${OWNERS[$i]}"
  rev="${REVS[$i]}"
  WORKSPACE_NORM="${MCL_CONSUMER_ROOT//\\//}"
  # `../<name>`, or the workspace path PASS 1b read from the manifest. A path
  # may nest (`codetracer/refs/codemirror-state`); `git init` creates the
  # missing parents.
  dest="${WORKSPACE_NORM}/../${PLACES[$i]}"
  # Credential-free URL; the scoped extraHeader in this step's environment
  # authenticates it, and `git submodule update --recursive` inherits that
  # environment at every depth — which is what keeps the PRIVATE submodule path
  # working (codetracer's libs/tree-sitter-nim inside a public repo,
  # codetracer-native-backend recursing into a private codetracer-rr) with
  # nothing written to any `.git/config`.
  #
  # Failures are no longer discarded to /dev/null: an owner-scoped credential
  # makes auth-denied a reachable configuration error, and the previous code
  # produced no output at all for it.
  bash "${GIT_AUTH_DIR}/authenticated-clone.sh" \
    --repo "${owner}/${name}" --dest "${dest}" --rev "${rev}" \
    --shallow --submodules-optional
  SIBLING_PATHS="${SIBLING_PATHS} ${name}=$(cd "${dest}" && pwd)"
done
# Expose the clone locations for later steps (e.g. flake overrides).
echo "CT_SIBLING_PATHS=${SIBLING_PATHS# }" >>"${GITHUB_ENV}"
# The `lock-overrides` output: every sibling cloned at a revision other than the
# one the lock pins for it, as `name=ref`, acknowledged (`!=`) or not. A clone
# the lock does not pin (`explicit`) or that names the lock's own revision
# (`explicit-agrees`) overrides nothing and is not listed. setup-dev-env reads
# this to leave `--locked` off `dev-exec repro build|test|...`: such a job asked
# for a develop build of those siblings, and a locked build would set the
# clones aside (reprobuild-specs/CI-Dev-Env-Actions-And-Workspace-Alignment.md
# §1, the amendment of 2026-11-24).
LOCK_OVERRIDES=""
for i in "${!NAMES[@]}"; do
  [ "${SRCS[$i]}" = "override" ] && LOCK_OVERRIDES="${LOCK_OVERRIDES} ${NAMES[$i]}=${REVS[$i]}"
done
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "lock-overrides=${LOCK_OVERRIDES# }" >>"${GITHUB_OUTPUT}"
fi
if [ "${SELF_SKIPPED}" -gt 0 ]; then
  echo "Cloned ${#NAMES[@]} sibling(s) adjacent to the host checkout; ${SELF_SKIPPED} entry/entries naming the triggering repository (${SELF}) were skipped, see above."
else
  echo "Cloned ${#NAMES[@]} sibling(s) adjacent to the host checkout."
fi

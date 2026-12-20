#!/usr/bin/env bash
#
# configure-git-auth.sh — prepare the job's Git for GitHub without installing
# any credential.
#
# setup-nix used to install a Git credential for every later step of the job
# here: a `credential.<scope>.helper` in GIT_CONFIG_* exported through
# $GITHUB_ENV, reading the job's token from `$MCL_JOB_CREDENTIALS_DIR/git-token`.
# Every later step, whatever it ran, could read that file and that
# configuration. It installs none now. A step that fetches private
# repositories runs inside refresh-build-auth (`run:`), which hands a token
# limited to the repositories it names to that step's processes only and
# revokes it when the step ends.
#
# What is left is credential-free:
#
#   1. The ssh -> https URL rewrites, so `.gitmodules` URLs spelled
#      `git@github.com:` or `ssh://git@github.com/` are fetched over https
#      (anonymously, or with the credential of the step that runs the fetch).
#   2. Removing credentials earlier jobs left in the runner's persistent
#      $HOME: an `x-access-token` URL rewrite, and `http.<github>.extraHeader`
#      entries (scoped_git_auth_evict_stale_home_headers).
#   3. Removing a Git token file an earlier version of this action left in a
#      reused job credential directory.
#
# Environment:
#   GH_TOKEN, TOKEN_OWNERS, EXTRA_TOKEN_URL_PREFIXES  ignored (accepted so an
#                             old caller's environment is harmless).
#   MCL_JOB_CREDENTIALS_DIR   optional; its `git-token` is removed.
#
# Contract suite: ./configure-git-auth-test.sh (pure bash + real git).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../git-auth/scoped-git-auth.sh
. "$HERE/../git-auth/scoped-git-auth.sh"

# --- 1. credential-free URL-scheme rewrites -------------------------------
#
# `.gitmodules` in this org's repos spells submodule URLs in all three styles,
# and these rewrites are what makes the ssh spellings reachable by an https
# credential.
#
# They are written to `--global` because they must apply to every git in the
# job whether or not it inherited this step's environment, and they carry no
# credential, so a copy that outlives the job is inert. (`clone-siblings` and `clone-repo` take
# the same rewrites through the process environment instead — they are one step,
# not a job-wide contract, and they should leave nothing behind at all.)
#
# NOTE ON NIX. This comment used to claim "Nix's internal git fetcher does not
# read gitconfig at all", offered as the reason `clone-repo` rewrites
# `.gitmodules` on disk. That has been false since Nix 2.20.0: libgit2 fetching
# was reverted in 8d422c2f (2024-01-18, "libgit2 is not capable of using
# git-credentials helpers yet"), and `src/libfetchers/git-utils.cc` has shelled
# out to the `git` binary ever since — so a Nix fetch is a `git fetch` and
# inherits `GIT_CONFIG_COUNT`, `insteadOf`, `extraHeader` and the rest.
#
# The real, narrower reason `clone-repo` still normalises `.gitmodules` is that
# Nix resolves a submodule's URL with libgit2's `git_submodule_resolve_url`,
# which handles relative URLs and does NOT apply `insteadOf`; a scp-style
# `git@github.com:owner/repo` therefore never becomes a URL Nix can hand to the
# `git` binary in the first place.
#
# The distinction matters more than the fix: "Nix ignores gitconfig" would mean
# a step-scoped Git credential does not reach Nix at all, and someone
# reasoning from it would conclude they need a broader mechanism — a netrc, or a
# catch-all — to authenticate Nix's fetches. They do not. A false comment about
# credential scope is how the next person reasons their way into a real hole.
#
# `insteadOf` is multi-valued and both values must survive, so each is written
# with `--replace-all` plus a VALUE-PATTERN matching only itself: that makes a
# re-run on a reused home directory idempotent (it rewrites its own line) while
# leaving the sibling value alone. A bare `--replace-all` would drop whichever
# was written first.
git config --global --replace-all url."https://github.com/".insteadOf \
  "git@github.com:" '^git@github\.com:$'
git config --global --replace-all url."https://github.com/".insteadOf \
  "ssh://git@github.com/" '^ssh://git@github\.com/$'

# --- 2. evict any credential-bearing rewrite left by an earlier job --------
#
# A runner whose $HOME predates this change still has
# `url.https://x-access-token:<stale token>@github.com/.insteadOf` in
# `~/.gitconfig`. Leaving it would defeat every line above: it still matches
# `https://github.com/` and still injects a credential into the URL. It is also,
# on its own terms, a stale secret sitting in a file, so remove it whether or
# not this run installs a replacement.
#
# `--get-regexp` exits 1 when nothing matches; that is not an error here.
while IFS= read -r _key; do
  [[ -z $_key ]] && continue
  case "$_key" in
  url.*x-access-token*) ;;
  *) continue ;;
  esac
  git config --global --unset-all "$_key" 2>/dev/null || true
  # `--unset-all` empties the value list but leaves the (now empty) subsection
  # behind; `--remove-section` clears it so a later `--get-regexp` is quiet.
  git config --global --remove-section "${_key%.insteadOf}" 2>/dev/null || true
done < <(
  { git config --global --get-regexp '^url\..*\.insteadOf$' 2>/dev/null || true; } |
    while IFS= read -r _line; do printf '%s\n' "${_line%% *}"; done
)

# --- 3. stale credential headers and token files --------------------------
scoped_git_auth_evict_stale_home_headers "https://github.com/"
if [ -n "${MCL_JOB_CREDENTIALS_DIR:-}" ] && [ -d "$MCL_JOB_CREDENTIALS_DIR" ] && [ ! -L "$MCL_JOB_CREDENTIALS_DIR" ]; then
  rm -f -- "$MCL_JOB_CREDENTIALS_DIR/git-token"
fi
echo "configure-git-auth: no Git credential is installed for later steps; run a step that fetches private repositories inside refresh-build-auth"

#!/usr/bin/env bash
#
# link-reprobuild-source.sh -- leave a compatibility link at the place the
# source build's Reprobuild checkout used to be.
#
# Usage (the `Link the source checkout where it used to be` step):
#
#   MCL_WORKSPACE_ROOT=<workspace directory> \
#   REPROBUILD_SOURCE_ROOT=<source root under RUNNER_TEMP> \
#   GITHUB_OUTPUT=<step output file> \
#     bash link-reprobuild-source.sh
#
# Output (GITHUB_OUTPUT): `published-directory`, the spelling of the
# checkout that later steps write into the job's PATH and environment
# (`<it>/build/bin` on GITHUB_PATH, REPROBUILD_NIX_DAEMON_BIN). It is the
# link when the link was made or kept, and the checkout itself when there is
# no workspace directory to link from. Consumers compare those values as
# strings with `$GITHUB_WORKSPACE/.reprobuild-src/build/bin/...`
# (codetracer-trace-format, codetracer-ton-recorder, nim-libvterm, ...), and
# a path under RUNNER_TEMP fails that comparison although the link resolves
# to the same file. The `source-directory` output is not this: it stays the
# checkout under RUNNER_TEMP, which is what works once the link is gone and
# what `${source-directory%/*}/runquota` needs. On Windows the value is in
# Windows form (`cygpath -w`), as the PowerShell build step writes it.
#
# The source route clones Reprobuild to `<source root>/.reprobuild-src`,
# under RUNNER_TEMP. It used to clone it to `<workspace directory>/.reprobuild-src`,
# which is the consumer's checkout in the default layout, and about 35 places
# in other repositories' workflows read it there as
# `$GITHUB_WORKSPACE/.reprobuild-src`. Until they read setup-reprobuild's
# `source-directory` output (setup-dev-env's `repro-source-directory`), this
# link keeps them working. Its removal is tracked in the project's planning
# repository; it goes once no workflow reads `.reprobuild-src` from the
# checkout.
#
# Only `.reprobuild-src` is linked. RunQuota and the other siblings stay out
# of the consumer's checkout: RunQuota cloned there is what failed
# isonim-freya's whole-tree scan (PR #8, run 47549002122).
#
# What is at the old place decides what happens:
#
#   nothing                     a link is made
#   a link to the checkout      kept
#   a link anywhere else, or    replaced: on a self-hosted runner the
#   a dangling link             directory outlives the job, and a link from
#                               an earlier job points into a RUNNER_TEMP that
#                               has since been emptied
#   the clone an older         moved to RUNNER_TEMP (renamed, never
#   setup-reprobuild left       deleted), and a link is made. Every
#                               setup-reprobuild before the move cloned
#                               Reprobuild here itself, and on a self-hosted
#                               runner where actions/checkout does not clean
#                               it, that clone outlives the job. See
#                               `legacy_clone_mismatch` for how it is told
#                               apart, and `adopt_legacy_clone` for the move.
#   any other directory, or     REFUSED, and the step fails. It is left
#   a file                      exactly as it is. This action did not make it,
#                               so it may be someone's work, and reading it
#                               would give the consumer a stale or foreign
#                               checkout instead of the one that was built.
#
# The link is a symlink, and on Windows a directory junction, made as
# reprobuild-provision makes its sibling links. The repository that contains
# the old place (normally the consumer's checkout) gets the link's path in
# its `info/exclude`, once, so the link is not an untracked file in the
# repository under test: `git status --porcelain` stays as actions/checkout
# left it. A workspace directory outside any Git checkout gets no exclude.
#
# Bash builtins, git, `rm`, `ln`, `mv` and `mkdir` only: on the self-hosted
# macOS runners the PATH can carry bash and git but no coreutils (see
# reprobuild-provision), and macOS keeps those four in /bin.
set -euo pipefail

ws="${MCL_WORKSPACE_ROOT:?MCL_WORKSPACE_ROOT is not set}"
root="${REPROBUILD_SOURCE_ROOT:?REPROBUILD_SOURCE_ROOT is not set}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
# Windows runners hand both over with backslashes.
ws="${ws//\\//}"
ws="${ws%/}"
root="${root//\\//}"
root="${root%/}"
name=.reprobuild-src
link="${ws}/${name}"
target="${root}/${name}"

say() { echo "setup-reprobuild: $*"; }

# An inherited GIT_DIR or GIT_WORK_TREE would name another repository to
# every git below: the one the old place is tested as, and the one whose
# exclude gets the link.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_PREFIX

if [ ! -d "${target}" ]; then
  echo "::error::setup-reprobuild: the source checkout ${target} does not exist, so there is nothing to link at ${link}." >&2
  exit 1
fi

# An ownership marker in the Git directory of the checkout this action
# cloned, so that a later version that finds a real directory somewhere can
# tell its own checkout from anyone else's by one file, instead of by the
# tests below that recognise the clones made before it existed. Inside `.git`,
# so it is no untracked file of the checkout. The link needs none: it is
# recognised as a link. A checkout without a .git directory gets none.
marker=setup-reprobuild-owned
if [ -d "${target}/.git" ] && ! [ -L "${target}/.git" ]; then
  printf '%s\n' "setup-reprobuild (metacraft-github-actions) cloned this checkout for its source route." >"${target}/.git/${marker}"
else
  say "${target} has no .git directory; no ownership marker is written."
fi

# `on_windows` -- links are junctions there; see reprobuild-provision's
# link_sibling, which this follows. Decided by the shell, not by finding
# powershell.exe or cmd.exe on PATH: WSL's interop puts both on a Linux PATH,
# where cygpath does not exist and a junction cannot be made.
on_windows() {
  case "${OSTYPE:-}" in
    msys* | cygwin*) return 0 ;;
    *) return 1 ;;
  esac
}

# `publish <path>` -- the spelling later steps publish; see the header.
publish() {
  local spelled="${1}"
  if on_windows; then
    spelled="$(cygpath -w "${1}")"
  fi
  printf 'published-directory=%s\n' "${spelled}" >>"${GITHUB_OUTPUT}"
}

make_link() {
  if ! on_windows; then
    ln -s "${target}" "${link}"
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "New-Item -ItemType Junction -Path '$(cygpath -w "${link}")' -Target '$(cygpath -w "${target}")'" >/dev/null
  else
    MSYS_NO_PATHCONV=1 cmd.exe /c "mklink /J \"$(cygpath -w "${link}")\" \"$(cygpath -w "${target}")\"" </dev/null >/dev/null
  fi
}

# `remove_link` -- the link only, never what it points at: `rm -f` without
# `-r` unlinks a symlink, and `rmdir` of a junction removes the junction.
remove_link() {
  rm -f "${link}" 2>/dev/null || true
  if { [ -L "${link}" ] || [ -e "${link}" ]; } && on_windows; then
    MSYS_NO_PATHCONV=1 cmd.exe /c "rmdir \"$(cygpath -w "${link}")\"" </dev/null >/dev/null 2>&1 || true
  fi
  if [ -L "${link}" ] || [ -e "${link}" ]; then
    echo "::error::setup-reprobuild: could not remove the stale link ${link}." >&2
    exit 1
  fi
}

# The one remote every setup-reprobuild that cloned into the workspace
# directory gave its checkout, spelled as they wrote it: `git clone` of this
# URL (setup-dev-env from 2026-06-19, then setup-reprobuild in the reprobuild
# repository, then here until 2026-09-08), and from then on
# git-auth/authenticated-clone.sh with GIT_AUTH_URL_BASE unset (`git init` and
# `git remote add origin` of it). None of them ever put a credential in it.
legacy_url=https://github.com/metacraft-labs/reprobuild.git

# `refuse_directory <why>` -- the refusal for a directory this action cannot
# tell is its own. Nothing is moved or deleted.
refuse_directory() {
  echo "::error::setup-reprobuild: ${link} is a directory, not a link, and it is not a Reprobuild checkout this action left there (${1}). The Reprobuild source checkout is now ${target} (the action's \`source-directory\` output), and only a compatibility link to it may stand at ${link}. Nothing was moved or deleted. Move or remove ${link} yourself, or read the checkout from \`source-directory\`." >&2
  exit 1
}

# `legacy_clone_mismatch` -- prints nothing when the directory at the old
# place is the checkout a setup-reprobuild older than the move to
# RUNNER_TEMP cloned there, and otherwise the first test it fails. What the
# old step left, and so what all of these hold for:
#
#   - its own repository, with `.git` a directory (`git clone` / `git init`),
#     whose top level is that directory;
#   - exactly one remote, `origin`, at `legacy_url` exactly. Read from the
#     repository's own config file, without includes and before `insteadOf`,
#     and never printed: someone else's clone may carry a credential in it;
#   - not tracked by the repository that contains the workspace directory
#     (it was an untracked nested repository there, not a submodule).
#
# A consumer's own clone of Reprobuild at `.reprobuild-src` with that one
# remote passes too. That is accepted: on this, the source route, every
# setup-reprobuild before the move ran `rm -rf` on that path and cloned over
# it, so no such clone survived a source-route job, and today it would only
# fail the step. It is moved, not deleted.
legacy_clone_mismatch() {
  if [ -L "${link}/.git" ] || [ ! -d "${link}/.git" ]; then
    echo "it has no .git directory of its own"
    return
  fi
  local top gitdir line count=0 first=""
  top="$(git -C "${link}" rev-parse --show-toplevel 2>/dev/null)" || top=""
  if [ -z "${top}" ] || ! [ "${top}" -ef "${link}" ]; then
    echo "Git does not take it for the top level of a repository"
    return
  fi
  gitdir="$(git -C "${link}" rev-parse --absolute-git-dir 2>/dev/null)" || gitdir=""
  if [ -z "${gitdir}" ] || ! [ "${gitdir}" -ef "${link}/.git" ]; then
    echo "its Git directory is not its own .git"
    return
  fi
  # The config is read here and hard-linked as the move's probe: both must
  # be the repository's own file, not one a link leads to.
  if [ -L "${link}/.git/config" ] || [ ! -f "${link}/.git/config" ]; then
    echo "its .git/config is not a file of its own"
    return
  fi
  while IFS= read -r line; do
    count=$((count + 1))
    first="${line%$'\r'}"
  done < <(git config --file "${link}/.git/config" --get-regexp '^remote\..*\.url$' 2>/dev/null || true)
  if [ "${count}" != 1 ] || [ "${first}" != "remote.origin.url ${legacy_url}" ]; then
    echo "its remotes are not exactly origin = ${legacy_url}"
    return
  fi
  if [ "$(git -C "${ws}" rev-parse --is-inside-work-tree 2>/dev/null)" = true ] &&
    [ -n "$(git -C "${ws}" ls-files -- "${name}" 2>/dev/null)" ]; then
    echo "the repository that contains ${ws} tracks it"
    return
  fi
}

# `adopt_legacy_clone` -- move the old clone out of the workspace directory
# into RUNNER_TEMP, which the runner empties after the job. It is a rename,
# so it is all or nothing: a rename that fails has moved nothing, and the step
# then fails as it did before this, with the directory where it was. A
# rename between filesystems would become copy-and-delete, which can stop
# half way (on Windows, Git's read-only pack files are where `rm` stops), so
# that is ruled out first: a hard link cannot cross a filesystem either.
# Nothing is ever deleted here.
adopt_legacy_clone() {
  local temp="${RUNNER_TEMP:-}" dest n=0 probe
  temp="${temp//\\//}"
  temp="${temp%/}"
  if [ -z "${temp}" ] || [ ! -d "${temp}" ]; then
    echo "::error::setup-reprobuild: ${link} is the Reprobuild checkout a setup-reprobuild older than the move to RUNNER_TEMP cloned there, but RUNNER_TEMP ('${temp}') is not a directory to move it to. Nothing was moved or deleted. Move or remove ${link} yourself." >&2
    exit 1
  fi
  # Neither the destination nor the probe beside it may exist: `mv` onto a
  # directory would move the clone into it, and the probe is removed after.
  dest="${temp}/rbsrc-stale-$$"
  while [ -e "${dest}" ] || [ -L "${dest}" ] || [ -e "${dest}.probe" ] || [ -L "${dest}.probe" ]; do
    n=$((n + 1))
    dest="${temp}/rbsrc-stale-$$-${n}"
  done
  probe="${dest}.probe"
  # A failed `ln` made nothing, so there is nothing to remove.
  if ! ln "${link}/.git/config" "${probe}" 2>/dev/null; then
    echo "::error::setup-reprobuild: ${link} is the Reprobuild checkout a setup-reprobuild older than the move to RUNNER_TEMP cloned there, but it cannot be renamed into ${temp}: a hard link between them fails, so they are on different filesystems (or this one has no hard links), and a move would be a copy. Nothing was moved or deleted. Move or remove ${link} yourself." >&2
    exit 1
  fi
  rm -f "${probe}"
  if ! mv "${link}" "${dest}"; then
    if [ -d "${link}/.git" ] && ! [ -e "${dest}" ]; then
      echo "::error::setup-reprobuild: ${link} is the Reprobuild checkout a setup-reprobuild older than the move to RUNNER_TEMP cloned there, but renaming it to ${dest} failed (on Windows, a process from an earlier job can hold a file in it open). Nothing was moved or deleted. Move or remove ${link} yourself." >&2
    else
      echo "::error::setup-reprobuild: renaming ${link} to ${dest} failed part way. Check both paths; nothing was deleted." >&2
    fi
    exit 1
  fi
  if [ -L "${link}" ] || [ -e "${link}" ] || ! [ -d "${dest}/.git" ]; then
    echo "::error::setup-reprobuild: after renaming ${link} to ${dest}, ${link} is still there or ${dest} is not the checkout. Check both paths; nothing was deleted." >&2
    exit 1
  fi
  echo "::notice::setup-reprobuild: ${link} was the Reprobuild checkout a setup-reprobuild older than the move to RUNNER_TEMP cloned there (its own Git repository, whose only remote is origin = ${legacy_url}). Moved it to ${dest}, which the runner empties after the job, and linked ${link} to ${target} in its place."
}

if [ ! -d "${ws}" ]; then
  say "the workspace directory ${ws} does not exist; no compatibility link is made."
  publish "${target}"
  exit 0
fi

# `-ef` follows links on both sides, so a symlink and a junction compare alike.
if [ -L "${link}" ] || [ -e "${link}" ]; then
  if [ "${link}" -ef "${target}" ]; then
    say "${link} already links to ${target}; kept."
  elif [ -L "${link}" ]; then
    if [ -e "${link}" ]; then
      say "${link} links to another directory, not to ${target}; replacing it."
    else
      say "${link} is a dangling link left by an earlier job; replacing it."
    fi
    remove_link
    make_link
  elif [ -d "${link}" ]; then
    why="$(legacy_clone_mismatch)"
    [ -z "${why}" ] || refuse_directory "${why}"
    adopt_legacy_clone
    make_link
  else
    echo "::error::setup-reprobuild: ${link} is a file, not a link, and this action did not make it. The Reprobuild source checkout is now ${target} (the action's \`source-directory\` output), and only a compatibility link to it may stand at ${link}. Nothing was moved or deleted. Move or remove ${link} yourself, or read the checkout from \`source-directory\`." >&2
    exit 1
  fi
else
  make_link
  say "linked ${link} -> ${target} (compatibility; read \`source-directory\` instead)."
fi
if ! [ "${link}" -ef "${target}" ]; then
  echo "::error::setup-reprobuild: ${link} does not lead to ${target} after linking it." >&2
  exit 1
fi
publish "${link}"

# The exclude goes to the repository that contains the link, wherever its
# git directory is: `--git-path info/exclude` names the common directory of a
# worktree and the modules directory of a submodule. A pattern in it is
# anchored at that repository's top level, so it carries the prefix of the
# workspace directory inside it. An inherited GIT_DIR would name another
# repository (it is unset at the top).
if [ "$(git -C "${ws}" rev-parse --is-inside-work-tree 2>/dev/null)" != true ]; then
  say "${ws} is not inside a Git checkout; no exclude entry is written for ${link}."
  exit 0
fi
exclude="$(git -C "${ws}" rev-parse --git-path info/exclude)"
prefix="$(git -C "${ws}" rev-parse --show-prefix)"
case "${exclude}" in
  /* | [A-Za-z]:/*) ;;
  *) exclude="${ws}/${exclude}" ;;
esac
# A directory name in the prefix is literal, but an exclude line is a glob:
# `sdk [1]/` would match only `sdk 1/`. Escape the glob characters.
prefix="${prefix//\\/\\\\}"
prefix="${prefix//\*/\\*}"
prefix="${prefix//\?/\\?}"
prefix="${prefix//\[/\\[}"
pattern="/${prefix}${name}"
# `unterminated` -- the file's last line has no newline, and ours would run
# into it.
unterminated=0
if [ -f "${exclude}" ]; then
  while IFS= read -r line || { [ -n "${line}" ] && unterminated=1; }; do
    if [ "${line%$'\r'}" = "${pattern}" ]; then
      say "${exclude} already excludes ${pattern}."
      exit 0
    fi
  done <"${exclude}"
fi
mkdir -p "${exclude%/*}"
[ "${unterminated}" = 0 ] || printf '\n' >>"${exclude}"
printf '%s\n' "${pattern}" >>"${exclude}"
say "added ${pattern} to ${exclude}."

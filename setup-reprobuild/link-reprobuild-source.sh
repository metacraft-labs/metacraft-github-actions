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
#   a directory or a file       REFUSED, and the step fails. It is left
#                               exactly as it is. This action did not make it
#                               (it makes only links there), so it may be
#                               someone's work, and reading it would give the
#                               consumer a stale or foreign checkout instead
#                               of the one that was built.
#
# The link is a symlink, and on Windows a directory junction, made as
# reprobuild-provision makes its sibling links. The repository that contains
# the old place (normally the consumer's checkout) gets the link's path in
# its `info/exclude`, once, so the link is not an untracked file in the
# repository under test: `git status --porcelain` stays as actions/checkout
# left it. A workspace directory outside any Git checkout gets no exclude.
#
# Bash builtins, git, `rm`, `ln` and `mkdir` only: on the self-hosted macOS
# runners the PATH can carry bash and git but no coreutils (see
# reprobuild-provision), and macOS keeps those three in /bin.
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

if [ ! -d "${target}" ]; then
  echo "::error::setup-reprobuild: the source checkout ${target} does not exist, so there is nothing to link at ${link}." >&2
  exit 1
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
  else
    what="a file"
    [ -d "${link}" ] && what="a directory"
    echo "::error::setup-reprobuild: ${link} is ${what}, not a link, and this action did not make it. The Reprobuild source checkout is now ${target} (the action's \`source-directory\` output), and only a compatibility link to it may stand at ${link}. Nothing was deleted. Move or remove ${link} yourself (on a self-hosted runner it can be a clone left by a setup-reprobuild older than the move to RUNNER_TEMP), or read the checkout from \`source-directory\`." >&2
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
# repository.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_PREFIX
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

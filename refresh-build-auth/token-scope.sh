#!/usr/bin/env bash
# The scope of the installation token refresh-build-auth mints.
#
# actions/create-github-app-token given no permission-* input returns a token
# that carries every permission the App holds, and given an owner but no
# repositories one that reaches every repository the App's installation on
# that owner covers. refresh.sh hands the token to every later step of the job
# (the job's Git token file, Nix access-tokens and netrc), so this action asks
# for the least its caller declared and refuses values the mint would misread.
#
# Inputs (environment):
#   OWNER                     the installation owner (inputs.owner)
#   REPOSITORIES              repository names of OWNER, separated by commas,
#                             spaces or newlines, without the owner. Empty:
#                             the workflow's own repository (GITHUB_REPOSITORY),
#                             which OWNER must own. `*`: every repository of the
#                             installation, for a set no one can name in
#                             advance (a lock file decides it).
#   PERMISSION_CONTENTS       read or write
#   PERMISSION_PULL_REQUESTS  empty (none), read or write
#   PERMISSION_ACTIONS        empty (none), read or write
#
# Output (GITHUB_OUTPUT): repositories=<comma-separated names>, empty for `*`.
# Contract suite: refresh-build-auth/token-scope-test.sh.
set -euo pipefail

die() {
  echo "::error::refresh-build-auth: $*" >&2
  exit 1
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

: "${GITHUB_OUTPUT:?GitHub step output file required}"
owner="${OWNER:-}"
case "$owner" in
  "" | -* | *[!A-Za-z0-9-]*) die "owner '$owner' is not a GitHub account name" ;;
esac

contents="${PERMISSION_CONTENTS:-}"
case "$contents" in
  read | write) ;;
  *) die "permission-contents must be read or write, not '$contents'" ;;
esac
permissions="contents:$contents"
for pair in "pull-requests=${PERMISSION_PULL_REQUESTS:-}" "actions=${PERMISSION_ACTIONS:-}"; do
  case "${pair#*=}" in
    "") ;;
    read | write) permissions="$permissions ${pair%%=*}:${pair#*=}" ;;
    *) die "permission-${pair%%=*} must be empty, read or write, not '${pair#*=}'" ;;
  esac
done

names=()
read -r -a names <<<"$(printf '%s' "${REPOSITORIES:-}" | tr ',\n\r\t' '    ')" || :

if [ "${#names[@]}" -eq 0 ]; then
  self="${GITHUB_REPOSITORY:-}"
  case "$self" in
    */*) ;;
    *) die "repositories is empty, which means this workflow's repository, but GITHUB_REPOSITORY is '$self'" ;;
  esac
  if [ "$(lower "${self%%/*}")" != "$(lower "$owner")" ]; then
    die "repositories is empty, which means this workflow's repository ($self), but owner is $owner: name the repositories of $owner the build reads, or * for every one"
  fi
  repositories="${self#*/}"
  scope="$owner/$repositories"
elif [ "${#names[@]}" -eq 1 ] && [ "${names[0]}" = "*" ]; then
  repositories=""
  scope="every repository of $owner the installation covers"
else
  repositories=""
  for name in "${names[@]}"; do
    case "$name" in
      "*") die "* stands alone in repositories; it cannot be mixed with names" ;;
      */*) die "'$name': name repositories of $owner without the owner" ;;
      . | .. | *[!A-Za-z0-9._-]*) die "'$name' is not a repository name" ;;
    esac
    case ",$repositories," in
      *",$name,"*) ;;
      *) repositories="${repositories:+$repositories,}$name" ;;
    esac
  done
  scope="$owner/{$repositories}"
fi

printf 'repositories=%s\n' "$repositories" >>"$GITHUB_OUTPUT"
echo "refresh-build-auth: minting a token for $scope with $permissions"

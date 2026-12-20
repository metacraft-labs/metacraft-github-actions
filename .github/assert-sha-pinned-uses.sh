#!/usr/bin/env bash
# assert-sha-pinned-uses.sh — every `uses:` in this repository's action
# manifests and workflows names a full 40-character commit.
#
# A tag (`@v7`) or a branch (`@dev`) is a name its owner can move, and every
# job that runs the step afterwards runs whatever commit the name points to
# then, with the step's inputs and environment: App private keys and tokens
# in the github-script and create-github-app-token steps, root on the runner
# in the Nix installer step. Some 40 repositories run these composite
# actions. A commit cannot move. Write the tag in a comment beside it:
#
#     uses: actions/github-script@f28e40c7f34bde8b3046d885e986cb6290c5673b # v7.1.0
#
# Local actions (`./x`) and `docker://` images are not repository refs and
# are skipped. Comment lines are skipped.
#
# Scans ROOT/*/action.yml, ROOT/*/action.yaml and ROOT/.github/workflows/*.
# Exits 0 when every ref is a commit, 1 listing each that is not, 2 when ROOT
# is not a directory.
#
# Run: bash .github/assert-sha-pinned-uses.sh [ROOT]   (ROOT defaults to the repository)
# Contract suite: .github/assert-sha-pinned-uses-test.sh.
set -euo pipefail

root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
if [ ! -d "$root" ]; then
  echo "assert-sha-pinned-uses: $root is not a directory" >&2
  exit 2
fi
root="${root%/}"

shopt -s nullglob
files=("$root"/*/action.yml "$root"/*/action.yaml "$root"/.github/workflows/*.yml "$root"/.github/workflows/*.yaml)
uses_re='^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*(.*)$'
commit_re='^[0-9a-f]{40}$'
checked=0
bad=0
for file in "${files[@]}"; do
  number=0
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    [[ $line =~ $uses_re ]] || continue
    spec="${BASH_REMATCH[2]}"
    spec="${spec%%[[:space:]]*}"
    spec="${spec#[\"\']}"
    spec="${spec%[\"\']}"
    case "$spec" in
      '' | ./* | docker://*) continue ;;
    esac
    checked=$((checked + 1))
    ref="${spec##*@}"
    if [[ $spec != *@* ]] || ! [[ $ref =~ $commit_re ]]; then
      echo "FAIL ${file#"$root"/}:$number: $spec does not name a full commit"
      bad=$((bad + 1))
    fi
  done <"$file"
done

if [ "$bad" -ne 0 ]; then
  echo "assert-sha-pinned-uses: $bad of $checked uses: refs name a tag or branch. Pin each to the 40-character commit its tag names now (git ls-remote --tags https://github.com/<owner>/<repo>) and keep the tag in a comment." >&2
  exit 1
fi
echo "assert-sha-pinned-uses: all $checked uses: refs name a commit."

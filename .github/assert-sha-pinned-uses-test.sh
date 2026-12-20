#!/usr/bin/env bash
# Contract suite for .github/assert-sha-pinned-uses.sh: fixture trees of
# manifests and workflows, then this repository as it is and with one of its
# pins put back to the tag it replaced.
#
# Run: bash .github/assert-sha-pinned-uses-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"
check="$here/assert-sha-pinned-uses.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*"
  fails=$((fails + 1))
}

sha=f28e40c7f34bde8b3046d885e986cb6290c5673b
n=0
# verdict <name> <want exit> <file> <text> [expected output line]
verdict() {
  local name="$1" want="$2" file="$3" text="$4" line="${5:-}" root rc
  n=$((n + 1))
  root="$work/case-$n"
  mkdir -p "$(dirname "$root/$file")"
  printf '%s' "$text" >"$root/$file"
  bash "$check" "$root" >"$root.log" 2>&1
  rc=$?
  if [ "$rc" -eq "$want" ] && { [ -z "$line" ] || grep -qxF "$line" "$root.log"; }; then
    pass "$name"
  else
    fail "$name (exit $rc, want $want): $(tr '\n' ' ' <"$root.log")"
  fi
}

workflow() { # <steps>
  printf 'name: t\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n%s' "$1"
}
manifest() { # <steps>
  printf 'name: a\ndescription: d\nruns:\n  using: composite\n  steps:\n%s' "$1"
}

echo "== tags and branches are refused =="
verdict "a major tag in a workflow" 1 .github/workflows/w.yml \
  "$(workflow '      - uses: actions/github-script@v7
')" "FAIL .github/workflows/w.yml:7: actions/github-script@v7 does not name a full commit"
verdict "a full version tag" 1 .github/workflows/w.yml "$(workflow '      - uses: actions/checkout@v5.1.0
')"
verdict "a branch in a composite action" 1 some-action/action.yml \
  "$(manifest '    - name: x
      uses: metacraft-labs/devops-modules/.github/setup-nix@dev
')" "FAIL some-action/action.yml:7: metacraft-labs/devops-modules/.github/setup-nix@dev does not name a full commit"
verdict "an abbreviated commit" 1 .github/workflows/w.yml "$(workflow '      - uses: actions/github-script@f28e40c
')"
verdict "an upper-case commit" 1 .github/workflows/w.yml \
  "$(workflow "      - uses: actions/github-script@$(printf '%s' "$sha" | tr 'a-f' 'A-F')
")"
verdict "no ref at all" 1 .github/workflows/w.yml "$(workflow '      - uses: actions/github-script
')"
verdict "a quoted tag" 1 .github/workflows/w.yml "$(workflow "      - uses: \"actions/github-script@v7\"
")"
verdict "a reusable workflow by tag" 1 .github/workflows/w.yml \
  'name: t
on: push
jobs:
  j:
    uses: metacraft-labs/devops-modules/.github/workflows/x.yml@v1
'
verdict "an action.yaml manifest is scanned" 1 other/action.yaml "$(manifest '    - uses: actions/checkout@v4
')"

echo "== commits, local actions and comments pass =="
verdict "a commit with its tag in a comment" 0 .github/workflows/w.yml \
  "$(workflow "      - uses: actions/github-script@$sha # v7.1.0
")" "assert-sha-pinned-uses: all 1 uses: refs name a commit."
verdict "a quoted commit" 0 .github/workflows/w.yml "$(workflow "      - uses: 'actions/github-script@$sha'
")"
verdict "uses: under a name:" 0 some-action/action.yml "$(manifest "    - name: x
      # v7.1.0
      uses: actions/github-script@$sha
")"
verdict "a local action and a docker image are not refs" 0 .github/workflows/w.yml "$(workflow '      - uses: ./setup-nix
      - uses: docker://alpine:3.20
')"
verdict "a commented-out tag is prose" 0 .github/workflows/w.yml "$(workflow "      # - uses: actions/github-script@v7
      - uses: actions/github-script@$sha
")"
verdict "files outside the manifests and workflows are not scanned" 0 docs/example.yml \
  "$(workflow '      - uses: actions/github-script@v7
')"
if bash "$check" "$work/missing" >/dev/null 2>&1; then
  fail "a missing root is an error"
else
  [ "$?" -eq 2 ] && pass "a missing root is an error" || fail "a missing root is an error"
fi

echo "== this repository =="
bash "$check" "$repo" >"$work/repo.log" 2>&1 && pass "every uses: here names a commit" ||
  fail "every uses: here names a commit: $(grep '^FAIL' "$work/repo.log" | head -5)"
# Negative control: one pin put back to the tag it replaced must fail.
copy="$work/copy"
mkdir -p "$copy"
(cd "$repo" && git ls-files -z -- '*/action.yml' '*/action.yaml' '.github/workflows/*') |
  while IFS= read -r -d '' name; do
    mkdir -p "$copy/$(dirname "$name")"
    cp "$repo/$name" "$copy/$name"
  done
target="$copy/refresh-build-auth/action.yml"
if grep -q "uses: actions/github-script@$sha # v7.1.0" "$target"; then
  sed -i.bak "s|uses: actions/github-script@$sha # v7.1.0|uses: actions/github-script@v7|" "$target"
  rm -f "$target.bak"
  bash "$check" "$copy" >"$work/copy.log" 2>&1
  rc=$?
  [ "$rc" -eq 1 ] && grep -q '^FAIL refresh-build-auth/action.yml:[0-9]*: actions/github-script@v7 does not name a full commit$' "$work/copy.log" &&
    pass "negative control: a tag restored in refresh-build-auth is refused" ||
    fail "negative control: a tag restored in refresh-build-auth is refused (exit $rc)"
else
  fail "negative control: refresh-build-auth runs github-script at $sha"
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "assert-sha-pinned-uses: $fails contract(s) broken" >&2
  exit 1
fi
echo "assert-sha-pinned-uses: all contracts hold"

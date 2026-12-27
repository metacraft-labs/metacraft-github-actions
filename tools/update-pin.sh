#!/usr/bin/env bash
# Move one tooling pin: rewrite `rev` and `narHash` in pins/<tool>.json from a
# fresh fetch of <rev>, and `derived` from that tree's flake.lock, and change
# nothing else in the file.
#
# usage: tools/update-pin.sh <tool> <full 40-hex rev>
#        tools/update-pin.sh --pin-release <tool>
#
# For a tool PIN_RELEASES in tools/check-pins.py lists (reprobuild), it also
# records `pinRelease`: the SHA-256 of each platform archive of this
# repository's prerelease `pin-<rev>`, read from the downloaded archives and
# cross-checked against the prerelease's own SHA256SUMS (a disagreement is a
# refusal). setup-reprobuild installs an archive from that prerelease only
# when it hashes to this record, so the record is what makes the prerelease
# route trusted. The `pins` workflow publishes the prerelease only after the
# pin has moved, so a bump usually finds none: the record is then dropped and
# that route stays closed until `--pin-release <tool>` records it, as its own
# reviewed change, once the prerelease is published. At an unchanged rev the
# existing record is kept. The download is read-only (`gh release download`,
# which needs a token that can read this repository's releases);
# UPDATE_PIN_RELEASE_SOURCE names a directory holding `pin-<rev>/<assets>`
# instead (the contract tests use it).
#
# The hash comes from `nix flake prefetch`, never from the caller, so a typed
# hash cannot disagree with the tree. `derived` (the locked references of the
# flake inputs DERIVED in tools/check-pins.py lists for <tool>) is read from
# the flake.lock of that same fetched tree, so it cannot disagree with it
# either; a tool with none listed carries no `derived`. Fetching a private repository needs the
# caller's Nix to hold a token that can read it; this script never prints one.
# A bump is a deploy for every consumer that follows the pin: put the reason
# (the release or milestone) in the commit message, not in the file.
set -euo pipefail

usage() {
  echo "usage: tools/update-pin.sh <tool> <full 40-hex rev>" >&2
  echo "       tools/update-pin.sh --pin-release <tool>" >&2
  exit 2
}
[ "$#" -eq 2 ] || usage
only_pin_release=false
if [ "$1" = --pin-release ]; then
  only_pin_release=true
  tool=$2
  rev=""
else
  tool=$1
  rev=$2
fi
case "$tool" in
  *[!a-z0-9-]* | "" | -*) echo "error: invalid tool name: $tool" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
file=$root/pins/$tool.json
[ -f "$file" ] || { echo "error: no such pin: $file" >&2; exit 2; }
if [ "$only_pin_release" = true ]; then
  rev=$(jq -er .rev "$file")
fi
if ! printf '%s' "$rev" | grep -Eq '^[0-9a-f]{40}$'; then
  echo "error: rev must be a full lowercase 40-hex commit SHA" >&2
  exit 2
fi

# pin_release_record <rev> <version> <platform>...: print the `pinRelease`
# object for the prerelease pin-<rev> as JSON, `{}` when it is not published
# or carries none of the archives. Fails on an archive whose hash disagrees
# with the prerelease's SHA256SUMS, or one SHA256SUMS does not list.
pin_release_record() {
  local want_rev=$1 version=$2 platform asset ext got listed record dir
  shift 2
  dir=$(mktemp -d)
  # shellcheck disable=SC2064 # expand $dir now
  trap "rm -rf -- '${dir:?}'" RETURN
  if [ -n "${UPDATE_PIN_RELEASE_SOURCE:-}" ]; then
    if [ -d "$UPDATE_PIN_RELEASE_SOURCE/pin-$want_rev" ]; then
      cp -R "$UPDATE_PIN_RELEASE_SOURCE/pin-$want_rev/." "$dir/"
    fi
  elif ! gh release download "pin-$want_rev" --repo "${REPRO_PIN_RELEASE_REPO:-metacraft-labs/metacraft-github-actions}" \
    --pattern SHA256SUMS --pattern "reprobuild-$version-*" --dir "$dir" 2>"$dir/.err"; then
    if grep -q 'release not found' "$dir/.err"; then
      echo "pin-$want_rev is not published; no archive hash is recorded" >&2
      echo '{}'
      return 0
    fi
    cat "$dir/.err" >&2
    echo "error: could not download the prerelease pin-$want_rev" >&2
    return 1
  fi
  record=$(jq -n --arg commit "$want_rev" '{commit: $commit}')
  for platform in "$@"; do
    case "$platform" in windows-*) ext=zip ;; *) ext=tar.gz ;; esac
    asset="reprobuild-$version-$platform.$ext"
    [ -f "$dir/$asset" ] || { echo "pin-$want_rev has no $asset" >&2; continue; }
    got=$(sha256sum "$dir/$asset" | cut -d' ' -f1)
    listed=$(awk -v want="$asset" '{ n=$2; sub(/^\*/,"",n); if (n==want) print $1 }' "$dir/SHA256SUMS" 2>/dev/null || true)
    if [ "$listed" != "$got" ]; then
      echo "error: $asset of pin-$want_rev hashes to $got, but its SHA256SUMS lists '${listed:-nothing}'; not recording it" >&2
      return 1
    fi
    echo "pin-$want_rev: $asset sha256 $got" >&2
    record=$(jq --arg k "$platform" --arg v "$got" '.[$k] = $v' <<<"$record")
  done
  if [ "$(jq 'length' <<<"$record")" -le 1 ]; then
    echo '{}'
  else
    printf '%s\n' "$record"
  fi
}

platforms=$(python3 -I "$root/tools/check-pins.py" --pin-release-platforms "$tool")
if [ "$only_pin_release" = true ]; then
  [ -n "$platforms" ] || { echo "error: $tool publishes no pin prerelease (PIN_RELEASES)" >&2; exit 2; }
  version=$(jq -er .version "$file")
  # shellcheck disable=SC2086 # one word per platform
  record=$(pin_release_record "$rev" "$version" $platforms)
  [ "$record" != '{}' ] || { echo "error: pin-$rev carries no archive to record" >&2; exit 1; }
  tmp=$(mktemp "$file.XXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  # `derived` stays the last key, as the bump below writes it.
  jq --argjson record "$record" \
    '(.derived // null) as $derived | del(.pinRelease, .derived) + {pinRelease: $record}
      + (if $derived == null then {} else {derived: $derived} end)' "$file" > "$tmp"
  mv -- "$tmp" "$file"
  trap - EXIT
  python3 -I "$root/tools/check-pins.py" --pins-dir "$root/pins"
  echo "pin $tool: recorded the pin-$rev archive hashes"
  exit 0
fi

owner=$(jq -er .owner "$file")
repo=$(jq -er .repo "$file")
prefetched=$(nix flake prefetch --json "github:$owner/$repo/$rev")
hash=$(jq -er .hash <<<"$prefetched")
tree=$(jq -er .storePath <<<"$prefetched")
derived=$(python3 -I "$root/tools/check-pins.py" --derive "$tool" "$tree/flake.lock")
# The archive hashes: kept at an unchanged rev, re-read for a new one, and
# dropped when the new rev's prerelease is not published yet.
record='{}'
if [ -n "$platforms" ]; then
  if [ "$(jq -r '.pinRelease.commit // ""' "$file")" = "$rev" ]; then
    record=$(jq -c '.pinRelease' "$file")
  else
    version=$(jq -er .version "$file")
    # shellcheck disable=SC2086 # one word per platform
    record=$(pin_release_record "$rev" "$version" $platforms)
  fi
fi

tmp=$(mktemp "$file.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
jq --arg rev "$rev" --arg hash "$hash" --argjson derived "$derived" --argjson record "$record" \
  '.rev = $rev | .narHash = $hash | del(.pinRelease, .derived)
    + (if $record == {} then {} else {pinRelease: $record} end)
    + (if $derived == {} then {} else {derived: $derived} end)' "$file" > "$tmp"
mv -- "$tmp" "$file"
trap - EXIT
python3 -I "$root/tools/check-pins.py" --pins-dir "$root/pins" --flake-lock "$tool=$tree/flake.lock"
echo "pin $tool -> $rev ($hash)"

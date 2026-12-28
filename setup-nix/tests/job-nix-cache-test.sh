#!/usr/bin/env bash
# Contract test for ../job-nix-cache.sh: each job uses its own Nix cache.
#
# No mocks: real Nix, real Git, and a public repository that has submodules, at
# a fixed revision. Two jobs share one HOME, as on a persistent runner, and get
# a RUNNER_TEMP each. Job 1 reads the revision from a Git checkout, job 2
# fetches the same revision as `github:` with its hash locked.
#
# Control: the same two jobs without the script. With a Nix older than 2.35.3
# job 2 must stop with "NAR hash mismatch"; newer versions read both trees alike
# (NixOS/nix pull request 16397), so there job 2 must pass.
#
# Needs nix, git and github.com. Run:  bash setup-nix/tests/job-nix-cache-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../job-nix-cache.sh"
action="$here/../action.yml"
work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT

repo=google/snappy
rev=946606459314e55d029c85f9a8c46f8809467f0f
locked='sha256-sLKiDlrIQCbZl+myP5JhQIbb5MZJurDc1rddSHitzj0='

fails=0
pass() { echo "ok   - $*"; }
fail() { echo "FAIL - $*"; fails=$((fails + 1)); }

checkout="$work/checkout"
git init -q "$checkout" &&
  git -C "$checkout" fetch -q --depth 1 "https://github.com/$repo" "$rev" &&
  git -C "$checkout" checkout -q FETCH_HEAD ||
  { echo "FAIL - cannot check out $repo at $rev"; exit 1; }

# job <scenario> <n> <script|none> <nix expression>: one job with the
# scenario's HOME and a RUNNER_TEMP of its own.
job() {
  local home="$work/$1/home" temp="$work/$1/temp$2" setup="$3" expr="$4" line
  local env=(PATH="$PATH" HOME="$home" TMPDIR="$work" RUNNER_TEMP="$temp" GITHUB_ENV="$temp.env")
  mkdir -p "$home" "$temp"
  : >"$temp.env"
  if [ "$setup" != none ]; then
    env -i "${env[@]}" bash "$setup" >/dev/null || return 1
  fi
  while IFS= read -r line; do env+=("$line"); done <"$temp.env"
  env -i "${env[@]}" nix --extra-experimental-features 'nix-command flakes' \
    eval --impure --raw --expr "$expr" 2>&1
}
from_git="(builtins.fetchTree { type = \"git\"; url = \"file://$checkout\"; shallow = true; }).narHash"
from_github="(builtins.fetchTree { type = \"github\"; owner = \"${repo%/*}\"; repo = \"${repo#*/}\"; rev = \"$rev\"; narHash = \"$locked\"; }).narHash"

# --- without the script
out1="$(job shared 1 none "$from_git")" || fail "control: job 1 cannot read the checkout: $out1"
rc=0
out2="$(job shared 2 none "$from_github")" || rc=$?
version="$(nix --version | awk '{print $NF}')"
if [ "$(printf '%s\n' 2.35.3 "$version" | sort -V | head -n 1)" = 2.35.3 ]; then
  if [ "$rc" -eq 0 ]; then pass "control: Nix $version reads both trees alike"; else fail "control: Nix $version: $out2"; fi
elif [ "$rc" -ne 0 ] && [[ $out2 == *"NAR hash mismatch"* ]]; then
  pass "control: with one cache for both jobs, job 2 stops with a NAR hash mismatch"
else
  fail "control: job 2 did not stop with a NAR hash mismatch (exit $rc): $out2"
fi

# --- with the script
out1="$(job own 1 "$script" "$from_git")" || fail "job 1 cannot read the checkout: $out1"
if out2="$(job own 2 "$script" "$from_github")"; then
  pass "with a cache per job, job 2 fetches the same revision"
else
  fail "job 2 cannot fetch the revision: $out2"
fi
for n in 1 2; do
  if compgen -G "$work/own/temp$n/nix-cache.*/fetcher-cache-v*.sqlite" >/dev/null; then
    pass "job $n's fetcher cache is in its RUNNER_TEMP"
  else
    fail "job $n left no fetcher cache in its RUNNER_TEMP"
  fi
done
if [ -e "$work/own/home/.cache/nix" ]; then
  fail "a job wrote to the shared $work/own/home/.cache/nix"
else
  pass "no job wrote to the shared cache directory"
fi

# --- a second setup-nix in the job, and what an earlier job left behind
# new_dir <RUNNER_TEMP> [NIX_CACHE_HOME]: the directory the script exports
new_dir() {
  : >"$work/new.env"
  env -u NIX_CACHE_HOME ${2:+NIX_CACHE_HOME="$2"} RUNNER_TEMP="$1" GITHUB_ENV="$work/new.env" bash "$script" >/dev/null &&
    sed -n 's/^NIX_CACHE_HOME=//p' "$work/new.env"
}
again="$work/again"
mkdir -p "$again"
one="$(new_dir "$again")"
two="$(new_dir "$again" "$one")"
if [ -d "$one" ] && [ "$two" = "$one" ]; then
  pass "a second setup-nix in a job keeps the directory"
else
  fail "a second setup-nix changed the directory from '$one' to '$two'"
fi
other="$(new_dir "$again")"
if [ -d "$other" ] && [ "$other" != "$one" ]; then
  pass "a job does not use a directory that an earlier job left"
else
  fail "a job got '$other', which an earlier job left"
fi
outside="$(new_dir "$again" "$work/own/home")"
if [[ $outside == "$again"/nix-cache.* ]]; then
  pass "a NIX_CACHE_HOME outside RUNNER_TEMP is replaced"
else
  fail "a NIX_CACHE_HOME outside RUNNER_TEMP was kept: '$outside'"
fi

# --- the runner's clean-up: Git's pack files are read-only
job own 3 "$script" "(builtins.fetchTree { type = \"git\"; url = \"https://github.com/$repo\"; rev = \"$rev\"; shallow = true; }).narHash" >/dev/null ||
  fail "job 3 cannot fetch over Git"
cache3="$(sed -n 's/^NIX_CACHE_HOME=//p' "$work/own/temp3.env")"
if [ -z "$cache3" ] || [ -z "$(find "$cache3" -type f ! -perm -u+w | head -n 1)" ]; then
  fail "the Git fetch left no read-only file, so the removal shows nothing"
elif rm -rf "$cache3" && [ ! -e "$cache3" ]; then
  pass "a cache with read-only pack files can be removed"
else
  fail "a cache with read-only pack files is still there after rm -rf"
fi

# --- the action runs the script before anything else
first="$(grep -nE '^    - (name|uses):' "$action" | head -n 1)"
if [[ $first == *"name: Use a Nix cache directory of this job"* ]] &&
  grep -qF 'job-nix-cache.sh"' "$action"; then
  pass "action.yml runs job-nix-cache.sh in its first step"
else
  fail "action.yml's first step is not the job's cache directory: $first"
fi

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }

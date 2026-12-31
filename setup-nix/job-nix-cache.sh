#!/usr/bin/env bash
# Give this job its own Nix cache directory: a new $RUNNER_TEMP/nix-cache.XXXXXX,
# exported to the later steps as NIX_CACHE_HOME.
#
# Nix keeps its fetcher cache, Git cache, tarball cache and evaluation cache
# there. By default they are below the home directory, which jobs on a
# persistent runner share. The runner empties RUNNER_TEMP when a job completes,
# also a cancelled one, and again before the next job. The name is new for every
# job because that clean-up skips what it cannot delete, such as files that a
# container job wrote as root. A job that runs setup-nix more than once keeps
# its directory.
#
# See issues/2026-12-28-jobs-on-one-persistent-runner-share-nix-s-fetcher-cache.md.
#
# Environment: RUNNER_TEMP and GITHUB_ENV (set by the runner).
set -euo pipefail

: "${RUNNER_TEMP:?the runner did not set RUNNER_TEMP}"
: "${GITHUB_ENV:?the runner did not set GITHUB_ENV}"

temp="${RUNNER_TEMP%/}"
dir="${NIX_CACHE_HOME:-}"
if [[ $dir != "$temp"/nix-cache.* ]] || [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
  dir="$(mktemp -d "$temp/nix-cache.XXXXXX")"
fi
echo "NIX_CACHE_HOME=$dir" >>"$GITHUB_ENV"
echo "setup-nix: this job's Nix cache directory is $dir"

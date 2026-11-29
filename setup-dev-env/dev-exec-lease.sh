#!/usr/bin/env bash
#
# dev-exec-lease.sh — run one dev-exec command under a RunQuota CI lease.
#
# The dev-exec wrappers of setup-dev-env (nix and reprobuild flavors, POSIX)
# install this script beside themselves as `dev-exec-lease` and run every
# command through it, INSIDE the development environment (after `nix develop
# --command`, or inside `repro exec`). It then `exec`s either
#
#   <client> jobserver --stats-key ci/<repo>/<program>[ <first word>] -- CMD...
#
# or CMD itself. `runquota jobserver` holds one lease on the host's RunQuota
# daemon while the command runs and serves the command a GNU make jobserver of
# the granted width (MAKEFLAGS / CARGO_MAKEFLAGS), so make and cargo stay
# within the grant, and the daemon learns the step's memory under the stats
# key. The lease lands in the job's session group and, where the host serves
# one, the `ci` reservation class, because the export step of setup-dev-env
# exported RUNQUOTA_SESSION and RUNQUOTA_SOCKET (the class socket) for the
# job.
#
# Why inside the environment, not around it: `nix develop` realises the dev
# shell through the nix-daemon, whose builds RunQuota admits on their own
# (its build hook). A lease held around `nix develop` would count that work a
# second time. The client is an absolute path, so the environment's PATH does
# not decide which client runs.
#
# The command runs WITHOUT a lease, unchanged, when
#   - RUNQUOTA_CI_LEASE is 0: the workflow opted the step out (one notice);
#   - the program is `repro`: Reprobuild leases its own actions, and does so
#     from the host even inside a leased tree, so a lease around it would
#     count the same work twice (no notice: this is the design);
#   - MCL_RUNQUOTA_CLIENT is unset or not executable: setup-dev-env found no
#     daemon that answered (one notice).
# When the client is there but the daemon refuses it at the step's time
# (EACCES, a daemon that went away), `runquota jobserver` itself prints one
# warning and runs the command unleased (RUNQUOTA_STRICT=1 makes it refuse).
#
# Exit status: the command's, as `runquota jobserver` passes it on.
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "dev-exec-lease: no command given" >&2
  exit 2
fi

program="${1##*/}"

if [ "${RUNQUOTA_CI_LEASE:-1}" = 0 ]; then
  echo "dev-exec: RUNQUOTA_CI_LEASE=0: running ${program} without a RunQuota lease" >&2
  exec "$@"
fi

case "$program" in
repro | repro.exe) exec "$@" ;;
esac

client="${MCL_RUNQUOTA_CLIENT:-}"
if [ -z "$client" ] || [ ! -x "$client" ]; then
  echo "dev-exec: no RunQuota daemon answered when setup-dev-env ran; running ${program} without a lease" >&2
  exec "$@"
fi

# The stats key names the step's work stably across runs: the repository, the
# program and its first word when that is a plain sub-command (`just test`,
# `cargo build`), not an option or a path.
repo="${GITHUB_REPOSITORY:-}"
repo="${repo##*/}"
[ -n "$repo" ] || repo="local"
key="ci/${repo}/${program}"
if [ "$#" -gt 1 ]; then
  first="$2"
  case "$first" in
  "" | -* | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-]*) ;;
  *) [ "${#first}" -gt 64 ] || key="${key} ${first}" ;;
  esac
fi

exec "$client" jobserver --stats-key "$key" -- "$@"

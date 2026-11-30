#!/usr/bin/env bash
#
# dev-exec-lease.sh — run one dev-exec command under a RunQuota CI lease,
# when the workflow has opted in.
#
# The dev-exec wrappers of setup-dev-env (nix and reprobuild flavors, POSIX)
# install this script beside themselves as `dev-exec-lease` and run every
# command through it, INSIDE the development environment (after `nix develop
# --command`, or inside `repro exec`). When leasing is on it runs
#
#   <client> jobserver --width 1:<cpus> --stats-key <key> -- CMD...
#
# `runquota jobserver` holds one lease on the host's RunQuota daemon while the
# command runs and serves the command a GNU make jobserver of the granted
# width (MAKEFLAGS / CARGO_MAKEFLAGS), so make and cargo stay within the
# grant, and the daemon learns the step's memory under the stats key. The
# lease lands in the job's session group and, where the host serves one, the
# `ci` reservation class, because the export step of setup-dev-env exported
# RUNQUOTA_SESSION and RUNQUOTA_SOCKET (the class socket) for the job.
#
# OPT-IN. Leasing is on when RUNQUOTA_CI_LEASE=1 (workflow, job or step
# `env:`), or when it is unset and the action's `runquota-lease-steps` input
# was true (the export step then exports MCL_RUNQUOTA_LEASE_STEPS=true).
# RUNQUOTA_CI_LEASE=0 is an explicit off that wins over the input. Off, the
# command is run directly and nothing is printed.
#
# Why inside the environment, not around it: `nix develop` realises the dev
# shell through the nix-daemon, whose builds RunQuota admits on their own
# (its build hook). A lease held around `nix develop` would count that work a
# second time. The client is an absolute path, so the environment's PATH does
# not decide which client runs.
#
# Even when leasing is on, the command runs WITHOUT a lease when
#   - the program is `repro`: Reprobuild leases its own actions, and does so
#     from the host even inside a leased tree, so a lease around it would
#     count the same work twice (no notice: this is the design);
#   - MCL_RUNQUOTA_CLIENT is unset or not executable: setup-dev-env found no
#     daemon that answered (one notice);
#   - the daemon cannot grant even one slot (one notice; see below);
#   - the daemon refuses the client at the step's time (EACCES, a daemon
#     that went away): `runquota jobserver` itself warns once and runs the
#     command unleased.
# RunQuota never fails a step: the only exception is RUNQUOTA_STRICT, which
# a workflow sets to ask for exactly that.
#
# THE REQUEST. The width range is 1 to the host's logical CPUs (the
# jobserver's own default stops at 8). The jobserver reserves memory for the
# preferred width (512 MiB a slot unless the daemon has learned more), so on
# a host whose budget cannot hold the full range the request is refused
# outright. It is then asked again at width 1, and if that is refused too the
# command runs unleased with a notice. A refused request starts nothing, so
# whether the command started is told by a marker the command's first
# process (this script, re-entered) writes before it execs the command.
#
# THE STATS KEY is what the daemon learns a step's memory and duration under,
# and what a memory cap is computed from:
#   ci/<repo>/<workflow>/<job>/<program>[ <first word>] <argv hash>
# The workflow and job keep different steps of one repository apart; the
# argv hash (CRC-32 of the whole command line) keeps apart steps that run the
# same program with different arguments (`bash -c ...`).
#
# THE MEMORY CAP. A launch with an explicit stats key defaults to a KILLING
# memory cap where cgroup placement is on (twice the largest successful
# peak). A step's memory is not a property of its command line alone (the
# same `make test` grows with the tree), so dev-exec leases run with
# RUNQUOTA_MEMORY_CAP=advisory unless the workflow chose a mode: a breach is
# reported, never killed.
#
# LEFTOVERS. The jobserver ends with its command, and it also ends processes
# the command left running in its tree (a `nohup server &`). A step that
# starts a service for later steps must not be leased (RUNQUOTA_CI_LEASE=0)
# or must start it outside the tree (`setsid -f`).
#
# Exit status: the command's.
set -euo pipefail

# Re-entered as the command's first process: record that it started.
if [ "${1:-}" = --mcl-lease-started ]; then
  : >"$2"
  shift 2
  exec "$@"
fi

if [ "$#" -eq 0 ]; then
  echo "dev-exec-lease: no command given" >&2
  exit 2
fi

program="${1##*/}"

case "${RUNQUOTA_CI_LEASE:-}" in
0) exec "$@" ;;
1) ;;
"") [ "${MCL_RUNQUOTA_LEASE_STEPS:-}" = true ] || exec "$@" ;;
*)
  echo "dev-exec: RUNQUOTA_CI_LEASE must be 0 or 1, got '${RUNQUOTA_CI_LEASE}'; running ${program} without a RunQuota lease" >&2
  exec "$@"
  ;;
esac

case "$program" in
repro | repro.exe) exec "$@" ;;
esac

client="${MCL_RUNQUOTA_CLIENT:-}"
if [ -z "$client" ] || [ ! -x "$client" ]; then
  echo "dev-exec: no RunQuota daemon answered when setup-dev-env ran; running ${program} without a lease" >&2
  exec "$@"
fi

# key_part TEXT: TEXT as one key component: bytes outside [A-Za-z0-9._-]
# become `_` (byte-wise), at most 64 bytes.
key_part() {
  local LC_ALL=C v
  v="${1//[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]/_}"
  printf '%s' "${v:0:64}"
}
repo="${GITHUB_REPOSITORY:-}"
repo="$(key_part "${repo##*/}")"
workflow="$(key_part "${GITHUB_WORKFLOW:-}")"
job="$(key_part "${GITHUB_JOB:-}")"
key="ci/${repo:-local}/${workflow:-_}/${job:-_}/${program}"
if [ "$#" -gt 1 ]; then
  first="$2"
  case "$first" in
  "" | -* | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-]*) ;;
  *) [ "${#first}" -gt 64 ] || key="${key} ${first}" ;;
  esac
fi
read -r crc _ <<EOF_CKSUM
$(printf '%s\0' "$@" | cksum)
EOF_CKSUM
key="${key} $(printf '%08x' "$crc")"

cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
case "$cpus" in
"" | *[!0123456789]* | 0) cpus=1 ;;
esac

if [ -z "${RUNQUOTA_MEMORY_CAP:-}" ]; then
  export RUNQUOTA_MEMORY_CAP=advisory
fi

marker_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/dev-exec-lease.XXXXXX")"
marker="$marker_dir/started"
self="${BASH_SOURCE[0]}"
child=""
forward() {
  [ -z "$child" ] || kill -"$1" "$child" 2>/dev/null || true
}
trap 'forward TERM' TERM
trap 'forward INT' INT
trap 'forward HUP' HUP

# run_leased WIDTH: run the command under a jobserver lease of WIDTH (a
# range or one value); leaves its status in $status. Started in the
# background so that a signal to this script reaches it; `<&0` keeps the
# step's standard input, which a background job would otherwise lose.
run_leased() {
  status=0
  "$client" jobserver --width "$1" --stats-key "$key" -- \
    "$self" --mcl-lease-started "$marker" "${command[@]}" <&0 &
  child=$!
  while :; do
    if wait "$child"; then status=0; else status=$?; fi
    # A trapped signal interrupts `wait` with a status above 128 while the
    # child still runs: wait again.
    kill -0 "$child" 2>/dev/null || break
  done
  child=""
}

finish() {
  rm -rf "$marker_dir"
  exit "$1"
}

strict=false
case "${RUNQUOTA_STRICT:-}" in "" | 0) ;; *) strict=true ;; esac

command=("$@")
run_leased "1:${cpus}"
[ ! -e "$marker" ] || finish "$status"
[ "$strict" = false ] || finish "$status"
if [ "$cpus" -gt 1 ]; then
  run_leased 1
  [ ! -e "$marker" ] || finish "$status"
fi
echo "dev-exec: RunQuota granted no lease (see above); running ${program} without a lease" >&2
trap - TERM INT HUP
rm -rf "$marker_dir"
exec "${command[@]}"

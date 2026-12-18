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
# WHEN. Leasing is on when RUNQUOTA_CI_LEASE=1 (workflow, job or step
# `env:`), or when it is unset and the action's `runquota-lease-steps` input
# was true (the export step then exports MCL_RUNQUOTA_LEASE_STEPS=true; it
# does so for a self-hosted runner by default once action.yml's
# MCL_DEFAULT_LEASE_SELF_HOSTED switch is true, which it is not yet).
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
#   - setup-dev-env found no daemon that answered (no MCL_RUNQUOTA_CLIENT and
#     no MCL_RUNQUOTA_PIN_FILE; one notice per job, through a marker in
#     RUNNER_TEMP);
#   - the client cannot be realised (one notice per job). With no client at
#     hand, the first leased step of a job realises the pinned one from
#     MCL_RUNQUOTA_PIN_FILE (runquota-pin-client.sh, up to minutes on a cold
#     Nix cache) and the later steps reuse it; a job that leases nothing never
#     realises it;
#   - the daemon cannot grant even one slot (one notice; see below);
#   - the jobserver cannot start the command (one notice naming the cause);
#   - no temporary directory can be made to watch the lease (one notice);
#   - the daemon refuses the client at the step's time (EACCES, a daemon
#     that went away): `runquota jobserver` itself warns once and runs the
#     command unleased.
# RunQuota never fails a step: the only exception is RUNQUOTA_STRICT, which
# a workflow sets to ask for exactly that.
#
# THE REQUEST. The width range is 1 to the host's logical CPUs (the
# jobserver's own default stops at 8). The daemon grants the widest width in
# that range whose memory it can hold (512 MiB a slot unless it has learned
# more), and the jobserver itself retries at narrower widths against a daemon
# too old to grant ranges. So one request is enough. When even one slot does
# not fit, the request is refused and the command runs unleased with a
# notice. A
# refused request starts nothing, so whether the command started is told by a
# marker the command's first process (this script, re-entered) writes before
# it execs the command; without the marker, the jobserver's exit status tells
# a refusal (1) from a command it could not start (126, 127).
#
# SIGNALS. SIGTERM, SIGINT, SIGHUP and SIGQUIT sent to this script are
# recorded and passed to the jobserver. The jobserver (runquota 41718e4)
# forwards SIGTERM and SIGHUP to the command, but not SIGINT or SIGQUIT: the
# command runs in the jobserver's own process group, and a keyboard signal
# sent to that group (a terminal's ^C, a runner cancelling the step) reaches
# the command directly, so the jobserver does not send a second one. A
# SIGINT sent to this script's pid alone therefore does not interrupt the
# command. A step cancelled while its lease is still queued, or between two
# attempts, ends there: the command is not started, and this script dies by
# the signal it received. When the command ran and died by that signal, this
# script dies by it too; a command that caught it and exited on its own has
# its exit status passed on. The command runs with SIGINT and SIGQUIT at
# their defaults (unless the step itself started with them ignored), not
# ignored as bash leaves them for a background job.
#
# THE STATS KEY is what the daemon learns a step's memory and duration under,
# and what a memory cap is computed from:
#   ci/<repo>/<workflow>/<job>/<program>[ <first word>] <argv hash>
# The workflow and job keep different steps of one repository apart; the
# argv hash (CRC-32 of the whole command line) keeps apart steps that run the
# same program with different arguments (`bash -c ...`).
#
# THE MEMORY CAP. Where cgroup placement is on, a launch's learned cap only
# warns, but a tree that passes the memory free when its lease was granted
# is killed (runquota 138a0806). A step's memory is not a property of its
# command line alone (the same `make test` grows with the tree), and a CI
# step that is killed fails its job, so dev-exec leases run with
# RUNQUOTA_MEMORY_CAP=advisory unless the workflow chose a mode: a breach is
# reported, never killed. See runquota's usage guide, "Memory caps".
#
# LEFTOVERS. The jobserver ends with its command, and it also ends processes
# the command left running in its tree (a `nohup server &`). A step that
# starts a service for later steps must not be leased (RUNQUOTA_CI_LEASE=0)
# or must start it outside the tree (`setsid -f`).
#
# Exit status: the command's, or death by the signal that cancelled the step.
set -euo pipefail

# Re-entered as the command's first process, inside the lease: claim the step
# and run the command. Only a re-entry this script started is honoured: it
# passes the claim's path in MCL_DEV_EXEC_LEASE_MARKER as well as on the
# command line, so `dev-exec --mcl-lease-started PATH ...` typed by anyone
# else creates nothing and runs nothing. The claim is a directory: mkdir is
# atomic, and the lease-wait watchdog (run_leased) makes the same claim when
# the lease does not come in time. Whichever is first decides; a re-entry
# that loses runs nothing.
if [ "${1:-}" = --mcl-lease-started ]; then
  if [ "$#" -lt 3 ] || [ -z "${MCL_DEV_EXEC_LEASE_MARKER:-}" ] || [ "$MCL_DEV_EXEC_LEASE_MARKER" != "$2" ]; then
    echo "dev-exec-lease: --mcl-lease-started is internal to dev-exec's lease" >&2
    exit 2
  fi
  unset MCL_DEV_EXEC_LEASE_MARKER
  mkdir "$2" 2>/dev/null || exit 75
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

# notice_once KEY TEXT: TEXT on stderr once per job, not for every step:
# RUNNER_TEMP is the job's own. Without it, every time.
notice_once() {
  local noticed="${RUNNER_TEMP:-}/dev-exec-lease.${1}-noticed"
  if [ -z "${RUNNER_TEMP:-}" ] || [ ! -e "$noticed" ]; then
    echo "dev-exec: ${2}" >&2
    [ -z "${RUNNER_TEMP:-}" ] || : >"$noticed" 2>/dev/null || true
  fi
}

# Signals. A signal to this script is recorded and forwarded to the process
# it waits for: the pin client while the client is being realised, the
# jobserver (which forwards it to the command) once the step is leased. A step
# cancelled before its command started ends there: nothing is retried or run
# unleased. Installed before anything is started, so no child outlives a
# cancelled step.
child=""
caught=""
marker_dir=""
lock_held=""
forward() {
  caught="$1"
  [ -z "$child" ] || kill -"$1" "$child" 2>/dev/null || true
}
trap 'forward TERM' TERM
trap 'forward INT' INT
trap 'forward HUP' HUP
trap 'forward QUIT' QUIT

# die_by SIGNAL: end this script by SIGNAL itself, so that its caller sees a
# death by that signal, not an exit status that merely looks like one
# (https://www.cons.org/cracauer/sigint.html).
die_by() {
  [ -z "$marker_dir" ] || rm -rf "$marker_dir"
  if [ -n "$lock_held" ]; then
    # This step was realising the job's client and is being cancelled (its
    # own timeout, or the job's): record "no client" for the job, so the
    # later leased steps run unleased at once instead of each paying the
    # fetch again. Only a kill this script cannot trap leaves no record; a
    # later step then finds the lock stale and fetches once more.
    printf '\n' >"${lock_held%.lock}" 2>/dev/null || true
    rm -f "$lock_held/pid"
    rmdir "$lock_held" 2>/dev/null || true
  fi
  trap - "$1"
  if [ "$1" = QUIT ]; then
    # bash keeps SIGQUIT ignored in itself even with no trap, so it cannot die
    # by one it sends itself, and neither can a `sh -c` that is bash (NixOS,
    # macOS). The external kill(1), exec'd in this pid, has the default
    # disposition (this script trapped QUIT, so it did not inherit it
    # ignored) and sends the signal to itself: the step dies by SIGQUIT. If
    # kill(1) cannot be found, bash exits 127; never 0.
    exec kill -s QUIT "$$"
  fi
  kill -"$1" "$$"
  # Only reached if the signal is ignored in this process.
  exit $((128 + $(kill -l "$1")))
}

# wait_child: wait for $child, whose status is left in $status; a trapped
# signal interrupts `wait` while the child still runs, so wait again.
wait_child() {
  status=0
  while :; do
    if wait "$child"; then status=0; else status=$?; fi
    kill -0 "$child" 2>/dev/null || break
  done
  child=""
}

# run_pin_client: realise the pinned client with runquota-pin-client.sh
# (installed beside this script), in the background so that a signal reaches
# it; leaves the path, or nothing, in $pin_path.
run_pin_client() {
  local out
  pin_path=""
  out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/dev-exec-lease.pin.XXXXXX")" || return 0
  # The subshell undoes the SIGINT and SIGQUIT that bash ignores for a
  # background job, so the pin client can trap them and end nix with it.
  (
    trap - INT QUIT
    exec "$(dirname "${BASH_SOURCE[0]}")/dev-exec-runquota-client" "$MCL_RUNQUOTA_PIN_FILE"
  ) >"$out" &
  child=$!
  [ -z "$caught" ] || kill -"$caught" "$child" 2>/dev/null || true
  wait_child
  if [ -n "$caught" ]; then
    rm -f "$out"
    die_by "$caught"
  fi
  [ "$status" != 0 ] || IFS= read -r pin_path <"$out" || true
  rm -f "$out"
}

# start_time_of PID: the process's start time, read so that no step's
# environment changes it: on Linux the kernel's start tick, field 22 of
# /proc/<pid>/stat (counted after the last `)`, since the command name in
# field 2 may hold spaces and parentheses); elsewhere `ps -o lstart=` in UTC
# and the C locale (ps prints it in the caller's TZ and locale). Nothing when
# neither can say. The holder's record and the waiter's check both use it.
start_time_of() {
  local stat fields
  if [ -r "/proc/$1/stat" ]; then
    IFS= read -r stat <"/proc/$1/stat" 2>/dev/null || stat=""
    if [ -n "$stat" ]; then
      read -r -a fields <<<"${stat##*) }"
      # Fields 3.. follow the name: field 22 is the 20th of them.
      printf '%s\n' "${fields[19]:-}"
      return 0
    fi
  fi
  LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null || true
}

# holder_alive PID START: is the lock's holder still the process it recorded?
# Alive when PID exists and, when a start time was recorded and can be read
# now, that time matches: a pid the kernel has reused for another process
# does not keep a lock alive.
holder_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  [ -n "$2" ] || return 0
  local now
  now="$(start_time_of "$1")"
  [ -z "$now" ] || [ "$now" = "$2" ]
}

# provision_client: the client of the Reprobuild pin, realised once per job,
# at the first step that is leased. The answer, a path or empty for a failure,
# is kept in RUNNER_TEMP for the job's later steps, so a failure is not
# retried at every step either. Steps that start together are serialised by a
# lock directory in RUNNER_TEMP (mkdir is atomic everywhere; macOS has no
# flock(1)), local to this job: the first realises the client, the others wait
# for its answer. The holder writes its pid and start time into the lock; a
# waiter that finds that process gone (a step killed outright, which no trap
# sees) takes the stale lock over and realises the client itself. Waiting is bounded by the pin bound
# (MCL_RUNQUOTA_PIN_TIMEOUT, 300 s); after it the step runs unleased. Leaves
# the path, or nothing, in $client, and sets $fresh=true in the step that
# realised it.
provision_client() {
  local cache="${RUNNER_TEMP:-}/dev-exec-lease.client"
  local lock="${RUNNER_TEMP:-}/dev-exec-lease.client.lock"
  local holder started
  local bound="${MCL_RUNQUOTA_PIN_TIMEOUT:-300}" deadline
  case "$bound" in "" | *[!0123456789]*) bound=300 ;; esac
  deadline=$((SECONDS + bound))
  client=""
  fresh=false
  waited_out=false
  if [ -z "${RUNNER_TEMP:-}" ]; then
    run_pin_client
    client="$pin_path"
    fresh=true
    return 0
  fi
  while :; do
    if [ -e "$cache" ]; then
      IFS= read -r client <"$cache" || true
      return 0
    fi
    if mkdir "$lock" 2>/dev/null; then
      lock_held="$lock"
      { printf '%s\n' "$$"; start_time_of "$$"; } >"$lock/pid" 2>/dev/null || true
      if [ ! -e "$cache" ]; then
        run_pin_client
        client="$pin_path"
        fresh=true
        printf '%s\n' "$client" >"$cache.$$" 2>/dev/null && mv -f "$cache.$$" "$cache" 2>/dev/null || true
      fi
      rm -f "$lock/pid"
      rmdir "$lock" 2>/dev/null || true
      lock_held=""
      [ "$fresh" = true ] && return 0
      continue
    fi
    [ -z "$caught" ] || die_by "$caught"
    # The holder, as it recorded itself: its pid and that process's start
    # time. Gone, or a pid now naming another process (a different start
    # time), means its step was killed outright: the lock is stale. It is
    # taken over by renaming it, which only one waiter can do; the others
    # find it gone and try mkdir again.
    holder=""
    started=""
    { IFS= read -r holder && IFS= read -r started; } <"$lock/pid" 2>/dev/null || true
    case "$holder" in
    "" | *[!0123456789]*) ;;
    *)
      if ! holder_alive "$holder" "$started"; then
        if mv "$lock" "$lock.stale.$$" 2>/dev/null; then
          rm -rf "$lock.stale.$$"
        fi
        continue
      fi
      ;;
    esac
    if [ "$SECONDS" -ge "$deadline" ]; then
      client=""
      waited_out=true
      return 0
    fi
    sleep 0.2
  done
}

# bounded SECONDS COMMAND...: COMMAND, ended after SECONDS (TERM, then KILL two
# seconds later); its status, or 124 when it was ended. coreutils `timeout`
# where there is one, else a watchdog that holds none of the command's output
# open (a stock macOS runner). The same helper as the export step's.
bounded() {
  local secs="$1" pid watchdog rc
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 2 "$secs" "$@"
    return
  fi
  "$@" &
  pid=$!
  (
    sleep "$secs"
    kill -TERM "$pid" 2>/dev/null || exit 0
    sleep 2
    kill -KILL "$pid" 2>/dev/null || true
  ) </dev/null >/dev/null 2>&1 &
  watchdog=$!
  rc=0
  wait "$pid" || rc=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  case "$rc" in 143 | 137) rc=124 ;; esac
  return "$rc"
}

# print_host_id: the host id of the daemon the job leases from, once, from the
# client this step realised. The export step names it in its endpoint line
# when a client is at hand there; with none, this is where the job's log gets
# it. Same rule as the export step: only a plain [A-Za-z0-9._-] token, at most
# 128 bytes, the first `"host_id":` of `runquota status --json`.
print_host_id() {
  local json rest id
  json="$(bounded 10 "$client" status --json 2>/dev/null)" || return 0
  rest="${json#*\"host_id\":}"
  [ "$rest" != "$json" ] || return 0
  rest="${rest#"${rest%%[! ]*}"}"
  case "$rest" in \"*) rest="${rest#\"}" ;; *) return 0 ;; esac
  case "$rest" in *\"*) id="${rest%%\"*}" ;; *) return 0 ;; esac
  case "$id" in
  "" | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 0 ;;
  esac
  [ "${#id}" -le 128 ] || return 0
  echo "dev-exec: runquota endpoint: ${RUNQUOTA_SOCKET:-the default endpoint} host_id=${id}" >&2
}

client="${MCL_RUNQUOTA_CLIENT:-}"
if [ -z "$client" ] && [ -n "${MCL_RUNQUOTA_PIN_FILE:-}" ]; then
  provision_client
  if [ -z "$client" ] || [ ! -x "$client" ]; then
    if [ "$waited_out" = true ]; then
      echo "dev-exec: another step of this job is still realising the RunQuota client after the ${MCL_RUNQUOTA_PIN_TIMEOUT:-300} s bound; running ${program} without a lease" >&2
      trap - TERM INT HUP QUIT
      exec "$@"
    fi
    notice_once no-client "the RunQuota client could not be realised (see the first leased step); running ${program} without a lease"
    trap - TERM INT HUP QUIT
    exec "$@"
  fi
  # The export step found, with no client to ask, only a socket that accepts
  # a connection (decision `hint`), and exported no endpoint. Ask it now with
  # this client: lease there only if the daemon answers, and give the leased
  # command that endpoint; otherwise run unleased.
  if [ -z "${RUNQUOTA_SOCKET:-}" ] && [ -n "${MCL_RUNQUOTA_ENDPOINT_HINT:-}" ]; then
    if RUNQUOTA_SOCKET="$MCL_RUNQUOTA_ENDPOINT_HINT" bounded 10 "$client" status >/dev/null 2>&1; then
      export RUNQUOTA_SOCKET="$MCL_RUNQUOTA_ENDPOINT_HINT"
    else
      notice_once hint-refused "the RunQuota socket ${MCL_RUNQUOTA_ENDPOINT_HINT} accepted a connection when setup-dev-env ran, but its daemon does not answer this client; running ${program} without a lease"
      trap - TERM INT HUP QUIT
      exec "$@"
    fi
  fi
  [ "$fresh" != true ] || print_host_id
fi
if [ -z "$client" ] || [ ! -x "$client" ]; then
  trap - TERM INT HUP QUIT
  if [ "${MCL_RUNQUOTA_UNPROBED:-}" = true ]; then
    notice_once unprobed "could not tell whether a RunQuota daemon answers (no runquota client, and no python3 or perl to probe with); running ${program} without a lease"
  else
    notice_once no-daemon "no RunQuota daemon answered when setup-dev-env ran; running ${program} without a lease"
  fi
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
# The first argument names the step only when it looks like a subcommand or
# a target (`make test`, `cargo build`, `just lint`): a short lowercase word.
# Anything else (mixed case, a long string, a path) could be a credential, and
# the key is stored on the shared host and shown to its other users; the
# CRC-32 below still tells such steps apart.
if [ "$#" -gt 1 ]; then
  first="$2"
  case "$first" in
  [abcdefghijklmnopqrstuvwxyz]*)
    case "$first" in
    *[!abcdefghijklmnopqrstuvwxyz0123456789._:-]*) ;;
    *) [ "${#first}" -gt 24 ] || key="${key} ${first}" ;;
    esac
    ;;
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

# unleased REASON: run the command without a lease, saying why.
unleased() {
  echo "dev-exec: ${1}; running ${program} without a lease" >&2
  trap - TERM INT HUP QUIT
  [ -z "${marker_dir:-}" ] || rm -rf "$marker_dir"
  exec "${command[@]}"
}

command=("$@")
marker_dir=""
if ! marker_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/dev-exec-lease.XXXXXX" 2>/dev/null)"; then
  marker_dir=""
  unleased "cannot create a temporary directory in ${RUNNER_TEMP:-${TMPDIR:-/tmp}} to watch the lease"
fi
marker="$marker_dir/started"
self="${BASH_SOURCE[0]}"

finish() {
  rm -rf "$marker_dir"
  exit "$1"
}

# run_leased WIDTH: run the command under a jobserver lease of WIDTH (a
# range); leaves its status in $status. In the background, so that this
# script can forward signals while it waits; `<&0` keeps the step's standard
# input, which a background job would otherwise lose, and the subshell undoes
# the SIGINT and SIGQUIT that bash ignores for a background job, so the
# command keeps its keyboard signals.
#
# THE LEASE WAIT is bounded by MCL_RUNQUOTA_LEASE_WAIT seconds (default 600):
# the jobserver queues for a grant with no deadline of its own, and a daemon
# that never grants must not hold the step until its timeout. A watchdog
# claims the step (the same mkdir the command's first process makes) when the
# command has not started by then, and stops the jobserver: the command then
# runs unleased. A grant that arrives at the same moment loses the claim, so
# the command never starts twice and is never signalled.
run_leased() {
  local watchdog
  # A signal caught before the attempt cancels the step before anything
  # starts.
  [ -z "$caught" ] || die_by "$caught"
  status=0
  (
    trap - INT QUIT
    export MCL_DEV_EXEC_LEASE_MARKER="$marker"
    exec "$client" jobserver --width "$1" --stats-key "$key" -- \
      "$self" --mcl-lease-started "$marker" "${command[@]}"
  ) <&0 &
  child=$!
  # A signal that arrived after the check above but before `child` was set
  # found no child to forward to: forward it now.
  [ -z "$caught" ] || kill -"$caught" "$child" 2>/dev/null || true
  (
    end=$((SECONDS + lease_wait))
    while [ "$SECONDS" -lt "$end" ]; do
      sleep 1
      [ ! -e "$marker" ] || exit 0
      kill -0 "$child" 2>/dev/null || exit 0
    done
    if mkdir "$marker" 2>/dev/null; then
      : >"$marker_dir/expired"
      kill -TERM "$child" 2>/dev/null || true
    fi
  ) </dev/null >/dev/null 2>&1 &
  watchdog=$!
  while :; do
    if wait "$child"; then status=0; else status=$?; fi
    # A trapped signal interrupts `wait` with a status above 128 while the
    # child still runs: wait again.
    kill -0 "$child" 2>/dev/null || break
  done
  child=""
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
}

strict=false
case "${RUNQUOTA_STRICT:-}" in "" | 0) ;; *) strict=true ;; esac
lease_wait="${MCL_RUNQUOTA_LEASE_WAIT:-600}"
case "$lease_wait" in "" | *[!0123456789]* | 0) lease_wait=600 ;; esac

run_leased "1:${cpus}"
if [ -e "$marker_dir/expired" ]; then
  # The watchdog claimed the step: no lease came within the bound.
  [ -z "$caught" ] || die_by "$caught"
  [ "$strict" = false ] || finish 1
  unleased "no RunQuota lease was granted within ${lease_wait} s (MCL_RUNQUOTA_LEASE_WAIT)"
fi
if [ -e "$marker" ]; then
  # The command ran. Die by a signal that both reached this script and
  # ended the command (the cooperative exit): a command that caught the
  # signal and exited on its own has its own status passed on.
  if [ -n "$caught" ] && [ "$status" = $((128 + $(kill -l "$caught"))) ]; then
    die_by "$caught"
  fi
  finish "$status"
fi
# The command did not start. Cancelled: end now, by that signal.
[ -z "$caught" ] || die_by "$caught"
case "$status" in
1)
  # No lease could be had, not even one slot.
  [ "$strict" = false ] || finish "$status"
  unleased "RunQuota granted no lease (see above)"
  ;;
126 | 127)
  unleased "runquota jobserver could not start the command (exit ${status}, see above)"
  ;;
*)
  unleased "runquota jobserver ended with status ${status} before starting the command"
  ;;
esac

#!/usr/bin/env bash
#
# export-runquota-endpoint.sh — make the steps after setup-dev-env draw on the
# HOST's RunQuota daemon.
#
# RunQuota admits builds against one budget per machine. That only works if
# every build on the machine talks to the same daemon: a job step that starts a
# private daemon of its own (a build script, a test runner) gives itself a whole
# budget, and two concurrent jobs together overrun the runner. `repro` finds the
# host's daemon by itself, but a script that calls the `runquota` client, or
# starts a daemon when it finds none, needs to be told where it is. This step
# tells the rest of the job: when a daemon answers on the host's rendezvous, it
# exports RUNQUOTA_SOCKET for the later steps.
#
# CI CLASS. Where the host reserves capacity for CI, its daemon serves the
# reservation class `ci` on its own socket, `class-ci.sock` in the directory of
# the shared endpoint; who may claim the class is decided by that socket's
# permissions. For the host's endpoint and the input's, the `class-ci.sock`
# beside it is asked first, on its own (an account may be allowed on the
# class socket and not on the shared one): when it answers, the step exports
# THAT socket as RUNQUOTA_SOCKET, so every lease the job takes carries the
# class. When it does not answer (no such class on this host, or this account
# may not connect to it), the shared socket is exported when it answers.
#
# SESSION GROUP. The step names one RunQuota session group per job:
#   RUNQUOTA_SESSION=ci/<owner>/<repo>/<run_id>.<run_attempt>/<job>[/<suffix>]
#   RUNQUOTA_SESSION_PRIORITY=normal
# from GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT and GITHUB_JOB,
# and the `runquota-session-suffix` input (MCL_RUNQUOTA_SESSION_SUFFIX): the
# legs of a matrix job share GITHUB_JOB, and a composite action cannot read
# the `strategy` or `matrix` contexts, so a caller passes e.g.
# `${{ strategy.job-index }}` to give each leg a group of its own. So
# the job's leases are grouped together and scheduled below interactive work
# (whose default priority is `high`). A group name is at most 128 bytes: every
# byte outside [A-Za-z0-9._/-] becomes `_`, and a longer name keeps its first
# 119 bytes followed by `~` and the CRC-32 of the whole name in 8 hex digits
# (POSIX `cksum`). A RUNQUOTA_SESSION the workflow already set is left alone,
# and so is its RUNQUOTA_SESSION_PRIORITY. Outside GitHub Actions (any of the
# four variables empty) nothing is exported. The group does not depend on a
# daemon: with none, `repro` registers with the user's shared daemon under it.
#
# THE CLIENT. Asking whether a daemon answers needs the `runquota` client. It
# is, in order: MCL_RUNQUOTA_BIN; RUNQUOTA_BIN (exported by setup-reprobuild's
# source build, the client built beside the installed repro); the client of
# this repository's Reprobuild pin, realised with
#   nix build --inputs-from <pins/reprobuild.json's flake> runquota-src#default
# (the same store path the pinned repro package runs, substituted from the
# binary cache) when `nix` is on PATH and some endpoint accepts a connection
# (checked with python3 or perl, without sending a request; a socket nothing
# listens on does not pay for the download), bounded by
# MCL_RUNQUOTA_PIN_TIMEOUT seconds (default 180) and kept alive for the job
# by a GC root in RUNNER_TEMP; else `runquota` on PATH. A host's NixOS module installs no client for the runner
# accounts, so without the pin route the step reported `stale` on hosts whose
# daemon answered. When the chosen endpoint answers, the client's path is
# exported as MCL_RUNQUOTA_CLIENT, which dev-exec uses to lease each step
# when leasing is on: the `runquota-lease-steps` input
# (MCL_RUNQUOTA_LEASE_STEPS_INPUT) true exports MCL_RUNQUOTA_LEASE_STEPS=true,
# and so does leaving it empty on a self-hosted runner (MCL_RUNNER_ENVIRONMENT)
# once the MCL_DEFAULT_LEASE_SELF_HOSTED switch in action.yml is true; see
# dev-exec-lease.sh.
#
# DECISION is one of:
#   caller   — RUNQUOTA_SOCKET was already set; untouched.
#   input    — the `runquota-socket` input names an endpoint; exported as given
#              (an operator's explicit choice), with a warning when nothing
#              answers there.
#   host     — a daemon answers on the host rendezvous socket; exported.
#   windows  — nothing to export: the host's endpoint is a fixed named pipe,
#              which every client uses by default.
#   absent   — no host daemon found. Nothing is exported and the job does NOT
#              fail: `repro` then adopts, or starts, the invoking user's shared
#              per-user daemon on its own, which is the supported fallback on
#              a runner with no RunQuota service. Not an error, and not
#              silent: the decision is always printed.
#   stale    — a socket is there but nothing answers (or no `runquota` client
#              could be found to ask). Nothing is exported, for the same
#              reason: pointing every later step at an endpoint that does not
#              answer would turn a working fallback into a failure.
#
# "Answers" means `runquota status` succeeds on that socket. A socket file alone
# is not an answer: it outlives a daemon that was killed.
#
# HOST IDENTITY. A CI job record is joined to RunQuota's observation rows by the
# host id and the session id (reprobuild-pm spec/Build-Engine-And-Scheduler.md,
# "Naming the host and the session in a CI job log"). When the endpoint chosen
# (caller, input, host, or the Windows default pipe) answers
# `runquota status --json` with a `host_id`, the endpoint line ends in
# ` host_id=<id>` and the id is written to the `runquota-host-id` output. An
# unknown id prints nothing, and an id with any character outside
# [A-Za-z0-9._-] is treated as unknown, because the line and the output are
# parsed downstream. The step also exports REPRO_ANNOUNCE_RUNQUOTA_SESSION=1 on
# every path, so `repro` prints `runquota: session_id=<id>` on stderr for each
# RunQuota session it registers in the later steps.
#
# PORTABILITY. bash 3.2 (GitHub's macOS images) and Git Bash on Windows; no
# awk/sed/grep. `cksum` (POSIX) only for an over-long session name, and `nix`
# only on the pin route.
#
# INPUTS arrive as environment variables set by the action's `env:` block:
#   MCL_RUNQUOTA_SOCKET_INPUT   the `runquota-socket` input (may be empty)
#   MCL_RUNQUOTA_HOST_SOCKETS   space-separated rendezvous sockets to try;
#                               default /run/runquota/runquotad.sock (Linux) or
#                               /var/run/runquota/runquotad.sock (macOS). Set by
#                               the contract suite, which must not use /run.
#   MCL_RUNQUOTA_BIN            the `runquota` client; default: see THE CLIENT.
#   MCL_RUNQUOTA_PIN_FILE       the pin set read by the pin route; default
#                               ../pins/default.nix beside this script. Empty
#                               turns the pin route off (the contract suite
#                               does, except in its own pin-route case).
#   GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_JOB
#                               the job's identity, set by the runner.
# Outputs: `runquota-endpoint`, `runquota-endpoint-source` (the DECISION),
# `runquota-endpoint-class` (`ci` when the class socket was chosen, else
# empty), `runquota-host-id` (empty when unknown) and `runquota-session` (the
# group in force for the later steps, empty when none) to $GITHUB_OUTPUT;
# RUNQUOTA_SOCKET and MCL_RUNQUOTA_CLIENT to $GITHUB_ENV as described above,
# RUNQUOTA_SESSION and RUNQUOTA_SESSION_PRIORITY when the step names the group,
# REPRO_ANNOUNCE_RUNQUOTA_SESSION=1 always; and one endpoint line and one
# session line to the log and $GITHUB_STEP_SUMMARY on every path.
set -euo pipefail

INPUT="${MCL_RUNQUOTA_SOCKET_INPUT-}"
# The input is written into $GITHUB_ENV and $GITHUB_OUTPUT as `NAME=value`
# lines. A newline (or CR) in it would start a second line there, i.e. let the
# value inject another variable into every later step. Refuse it outright.
case "$INPUT" in
*$'\n'* | *$'\r'*)
  echo "::error::setup-dev-env: runquota-socket must be a single line" >&2
  exit 1
  ;;
esac
case "$(uname -s)" in
Darwin) DEFAULT_SOCKETS="/var/run/runquota/runquotad.sock" ;;
MINGW* | MSYS* | CYGWIN* | Windows_NT) DEFAULT_SOCKETS="" ;;
*) DEFAULT_SOCKETS="/run/runquota/runquotad.sock" ;;
esac
CANDIDATES="${MCL_RUNQUOTA_HOST_SOCKETS-$DEFAULT_SOCKETS}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN_FILE="${MCL_RUNQUOTA_PIN_FILE-$SCRIPT_DIR/../pins/default.nix}"
PIN_TIMEOUT="${MCL_RUNQUOTA_PIN_TIMEOUT:-180}"
case "$PIN_TIMEOUT" in "" | *[!0123456789]*) PIN_TIMEOUT=180 ;; esac
# The reservation class whose socket the job claims when the host serves one.
CI_CLASS="ci"

# bounded DEADLINE OUT ERR CMD...: run CMD with stdout to OUT and stderr to
# ERR, ended when SECONDS reaches DEADLINE: SIGTERM to CMD itself, then
# SIGKILL after 5 seconds. Polled, because macOS has no `timeout`. Status:
# CMD's, or 124 on timeout.
bounded() {
  local deadline="$1" out="$2" err="$3" pid grace
  shift 3
  "$@" >"$out" 2>"$err" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      # TERM first, so nix can tidy up; KILL a process that ignores it.
      kill "$pid" 2>/dev/null || true
      grace=$((SECONDS + 5))
      while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$grace" ]; do
        sleep 0.2
      done
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    # A fifth of a second: fractional `sleep` is accepted by GNU coreutils
    # and by macOS's BSD sleep alike.
    sleep 0.2
  done
  wait "$pid"
}

# pinned_client: print the path of the `runquota` client of this repository's
# Reprobuild pin, realising it with nix; fail (printing a notice on stderr)
# when that is not possible. `--inputs-from` resolves `runquota-src` to the
# input the pinned Reprobuild revision locks, with that lock's `follows`, so
# the store path is the one the pinned repro package was built with and the
# binary cache already holds.
pinned_client() {
  [ -n "$PIN_FILE" ] && [ -f "$PIN_FILE" ] || return 1
  command -v nix >/dev/null 2>&1 || return 1
  local err out ref deadline=$((SECONDS + PIN_TIMEOUT)) rc=0
  local features="nix-command flakes"
  local link_args
  err="$(mktemp "${TMPDIR:-/tmp}/mcl-runquota-pin.XXXXXX")" || return 1
  out="${err}.out"
  # A GC root for the job: a shared host's collector must not take the client
  # while later steps run it. The runner empties RUNNER_TEMP at the job's end,
  # which releases the root.
  if [ -n "${RUNNER_TEMP:-}" ]; then
    link_args=(--out-link "${RUNNER_TEMP}/mcl-runquota-client")
  else
    link_args=(--no-link)
  fi
  # Bounded as a whole: a cache miss or a hung fetch must not hold the job.
  if bounded "$deadline" "$out" "$err" nix --extra-experimental-features "$features" \
    eval --raw --file "$PIN_FILE" reprobuild.flakeRef; then
    IFS= read -r ref <"$out" || true
    bounded "$deadline" "$out" "$err" nix --extra-experimental-features "$features" \
      build "${link_args[@]}" --print-out-paths --inputs-from "$ref" 'runquota-src#default' || rc=$?
  else
    rc=$?
  fi
  local last="" line path=""
  if [ "$rc" = 0 ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$path" ] || path="$line"
    done <"$out"
    rm -f "$err" "$out"
    if [ -n "$path" ] && [ -x "$path/bin/runquota" ]; then
      printf '%s' "$path/bin/runquota"
      return 0
    fi
    echo "setup-dev-env: the pinned RunQuota package at ${path} has no bin/runquota" >&2
    return 1
  fi
  if [ "$rc" = 124 ]; then
    rm -f "$err" "$out"
    echo "setup-dev-env: realising the pinned RunQuota client did not finish within ${PIN_TIMEOUT}s; continuing without it" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] && last="$line"
  done <"$err"
  rm -f "$err" "$out"
  echo "setup-dev-env: could not realise the pinned RunQuota client: ${last}" >&2
  return 1
}

# class_socket_beside ENDPOINT: the socket of class $CI_CLASS that a daemon
# serving ENDPOINT creates: the endpoint's last path component replaced.
class_socket_beside() {
  case "$1" in
  */*) printf '%s/class-%s.sock' "${1%/*}" "$CI_CLASS" ;;
  *) printf 'class-%s.sock' "$CI_CLASS" ;;
  esac
}

# connects SOCKET: 0 when something accepts a connection there, 1 when the
# connection is refused (a socket a killed daemon left behind, or one this
# account may not use), 2 when this cannot be told (no python3 or perl).
# Only a connect: no request is sent. It decides whether realising the pinned
# client is worth its download, never whether a daemon answers.
connects() {
  [ -S "$1" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(5)
try:
    s.connect(sys.argv[1])
except OSError:
    sys.exit(1)
' "$1" 2>/dev/null
    return $?
  fi
  if command -v perl >/dev/null 2>&1; then
    perl -MSocket -e 'socket(my $s, PF_UNIX, SOCK_STREAM, 0) or exit 2;
      connect($s, pack_sockaddr_un($ARGV[0])) or exit 1; exit 0' "$1" 2>/dev/null
    return $?
  fi
  return 2
}

# Is there an endpoint that accepts connections? Only then is the pin route
# worth its download.
NEED_CLIENT=false
for sock in ${RUNQUOTA_SOCKET:-} $INPUT $CANDIDATES; do
  for candidate in "$sock" "$(class_socket_beside "$sock")"; do
    if connects "$candidate"; then
      NEED_CLIENT=true
    elif [ "$?" = 2 ]; then
      NEED_CLIENT=true
    fi
  done
done

CLI=""
CLI_FROM=""
if [ -n "${MCL_RUNQUOTA_BIN:-}" ]; then
  CLI="$MCL_RUNQUOTA_BIN"
  CLI_FROM="MCL_RUNQUOTA_BIN"
elif [ -n "${RUNQUOTA_BIN:-}" ] && [ -x "${RUNQUOTA_BIN}" ]; then
  CLI="$RUNQUOTA_BIN"
  CLI_FROM="RUNQUOTA_BIN"
fi
if [ -z "$CLI" ] && [ "$NEED_CLIENT" = true ]; then
  if CLI="$(pinned_client)"; then
    CLI_FROM="the Reprobuild pin"
  else
    CLI=""
  fi
fi
if [ -z "$CLI" ]; then
  CLI="$(command -v runquota 2>/dev/null || true)"
  [ -z "$CLI" ] || CLI_FROM="PATH"
fi

# answers SOCKET: does a daemon answer `status` there?
answers() {
  [ -n "$CLI" ] && [ -x "$CLI" ] || return 1
  RUNQUOTA_SOCKET="$1" "$CLI" status >/dev/null 2>&1
}


# host_id_of [SOCKET]: print the `host_id` the daemon reports, or nothing when
# it reports none (`null`, an older daemon with no such member, no answer) or
# one that is not a safe token. Empty SOCKET asks the client's default endpoint
# (the Windows named pipe).
#
# `runquota status --json` prints one JSON object whose members are the
# daemon's, with `host_id` the first member after the wire counters, so the
# first `"host_id":` in the text is the daemon's own. Parsed with parameter
# expansion only (no awk/sed/grep, no jq on a stock runner).
host_id_of() {
  [ -n "$CLI" ] && [ -x "$CLI" ] || return 0
  local json rest id
  if [ -n "$1" ]; then
    json="$(RUNQUOTA_SOCKET="$1" "$CLI" status --json 2>/dev/null)" || return 0
  else
    # Only on the `windows` path, where RUNQUOTA_SOCKET is not set (it would
    # have been the `caller` decision).
    json="$("$CLI" status --json 2>/dev/null)" || return 0
  fi
  rest="${json#*\"host_id\":}"
  [ "$rest" != "$json" ] || return 0
  # Tolerate whitespace after the colon, from a pretty-printing client.
  rest="${rest#"${rest%%[! ]*}"}"
  case "$rest" in
  \"*) rest="${rest#\"}" ;;
  *) return 0 ;; # null, or not a string
  esac
  case "$rest" in
  *\"*) id="${rest%%\"*}" ;;
  *) return 0 ;; # unterminated
  esac
  # An escaped quote (\") leaves a backslash in `id`, which the set refuses.
  # The set is spelled out rather than as ranges, whose meaning depends on
  # the locale.
  case "$id" in
  "" | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 0 ;;
  esac
  [ "${#id}" -le 128 ] || return 0
  printf '%s' "$id"
}

DECISION=""
ENDPOINT=""
REASON=""
# Whether a daemon answered on ENDPOINT: only then can dev-exec lease a step.
ANSWERED=false
CLASS=""

# probe SOCKET: ask the socket of class $CI_CLASS beside SOCKET first, on its
# own: its permissions are separate from the shared socket's, so an account
# may be allowed on one and not the other. Sets ENDPOINT, CLASS and NOTE and
# returns 0 when one of the two answers; the class socket wins.
probe() {
  local class_sock
  class_sock="$(class_socket_beside "$1")"
  NOTE=""
  if [ "$class_sock" != "$1" ] && [ -S "$class_sock" ]; then
    if answers "$class_sock"; then
      take_class "$1" "$class_sock"
      return 0
    fi
    NOTE="; its class socket ${class_sock} does not answer this account, so the shared socket is used"
  fi
  ENDPOINT="$1"
  answers "$1"
}
# take_class SHARED CLASS_SOCKET: the job's leases claim the class.
take_class() {
  ENDPOINT="$2"
  CLASS="$CI_CLASS"
  NOTE="; its class socket ${2} answers this account, so the job's leases claim class ${CI_CLASS}"
}

# The class is taken only on an endpoint this step chooses (input or host),
# never the caller's, and a class socket is exported only when it answered.
if [ -n "${RUNQUOTA_SOCKET:-}" ]; then
  DECISION="caller"
  ENDPOINT="$RUNQUOTA_SOCKET"
  REASON="RUNQUOTA_SOCKET was already set to ${RUNQUOTA_SOCKET} before this action ran; leaving it alone"
  if answers "$ENDPOINT"; then ANSWERED=true; fi
elif [ -n "$INPUT" ]; then
  DECISION="input"
  if probe "$INPUT"; then
    ANSWERED=true
    REASON="runquota-socket names ${INPUT}, and a daemon answers there${NOTE}"
  else
    ENDPOINT="$INPUT"
    CLASS=""
    REASON="runquota-socket names ${INPUT}; nothing answers there yet (or no runquota client was found), exporting it as given"
    echo "::warning::setup-dev-env: runquota-socket ${INPUT} did not answer a status request" >&2
  fi
elif [ -z "$CANDIDATES" ]; then
  DECISION="windows"
  REASON="the host's RunQuota endpoint on this platform is a fixed named pipe that clients use by default; nothing to export"
else
  DECISION="absent"
  REASON="no RunQuota service socket at: ${CANDIDATES}; repro will adopt or start the user's shared daemon"
  for sock in $CANDIDATES; do
    [ -S "$sock" ] || [ -S "$(class_socket_beside "$sock")" ] || continue
    if probe "$sock"; then
      DECISION="host"
      ANSWERED=true
      REASON="the host's RunQuota daemon answers on ${sock}${NOTE}"
      break
    fi
    DECISION="stale"
    ENDPOINT=""
    REASON="${sock} exists but no daemon answers there (or no runquota client was found); not exporting it"
  done
fi
if [ -n "$CLI_FROM" ] && [ "$NEED_CLIENT" = true ]; then
  REASON="${REASON} (client from ${CLI_FROM})"
fi

HOST_ID=""
case "$DECISION" in
caller | input | host) HOST_ID="$(host_id_of "$ENDPOINT")" ;;
windows) HOST_ID="$(host_id_of "")" ;;
esac
HOST_ID_SUFFIX=""
if [ -n "$HOST_ID" ]; then
  HOST_ID_SUFFIX=" host_id=${HOST_ID}"
fi

echo "setup-dev-env: runquota endpoint: ${DECISION}: ${REASON}${HOST_ID_SUFFIX}"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "- RunQuota endpoint: \`${DECISION}\` — ${REASON}" >>"$GITHUB_STEP_SUMMARY"
fi

EXPORTED=""
case "$DECISION" in
input | host) EXPORTED="$ENDPOINT" ;;
esac
if [ -n "$EXPORTED" ] && [ -n "${GITHUB_ENV:-}" ]; then
  echo "RUNQUOTA_SOCKET=${EXPORTED}" >>"$GITHUB_ENV"
fi
# dev-exec leases a step only through a client that has reached the daemon in
# force. A client path with a newline would inject a variable: never exported.
case "$CLI" in
*$'\n'* | *$'\r'*) ANSWERED=false ;;
esac
if [ "$ANSWERED" = true ] && [ -n "${GITHUB_ENV:-}" ]; then
  echo "MCL_RUNQUOTA_CLIENT=${CLI}" >>"$GITHUB_ENV"
fi
# Whether dev-exec leases the job's steps (dev-exec-lease.sh): the input
# decides for the job; RUNQUOTA_CI_LEASE in a step's or job's env still
# decides first.
# Empty (the input's default) means off, except on a self-hosted runner
# when MCL_DEFAULT_LEASE_SELF_HOSTED is true (MCL_RUNNER_ENVIRONMENT is the
# runner context's `environment`). action.yml sets that switch, false for
# now: leasing every step by default waits for RunQuota to let a nested
# client draw from its step's lease and an idle step give width back.
lease_steps="${MCL_RUNQUOTA_LEASE_STEPS_INPUT:-}"
if [ -z "$lease_steps" ]; then
  lease_steps=false
  if [ "${MCL_DEFAULT_LEASE_SELF_HOSTED:-false}" = true ] &&
    [ "${MCL_RUNNER_ENVIRONMENT:-}" = self-hosted ]; then
    lease_steps=true
  fi
fi
case "$lease_steps" in
true)
  [ -z "${GITHUB_ENV:-}" ] || echo "MCL_RUNQUOTA_LEASE_STEPS=true" >>"$GITHUB_ENV"
  ;;
false) ;;
*) echo "::warning::setup-dev-env: runquota-lease-steps must be true or false, got '${MCL_RUNQUOTA_LEASE_STEPS_INPUT}'; dev-exec steps are not leased" >&2 ;;
esac
if [ -n "${GITHUB_ENV:-}" ]; then
  # Every path: with no host daemon `repro` registers with the user's shared
  # daemon, and its session ids are joined the same way.
  echo "REPRO_ANNOUNCE_RUNQUOTA_SESSION=1" >>"$GITHUB_ENV"
fi

# ---- The job's session group ---------------------------------------------

# group_safe TEXT: TEXT with every byte outside [A-Za-z0-9._/-] replaced by
# `_`. Byte-wise (LC_ALL=C), so the result is ASCII and can be cut anywhere;
# the set is spelled out rather than given as ranges, whose meaning depends on
# the locale.
group_safe() {
  local LC_ALL=C
  printf '%s' "${1//[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._\/-]/_}"
}

# group_name: the job's group, at most 128 bytes, or nothing when the job's
# identity is incomplete.
group_name() {
  local repo="${GITHUB_REPOSITORY:-}" run="${GITHUB_RUN_ID:-}"
  local attempt="${GITHUB_RUN_ATTEMPT:-}" job="${GITHUB_JOB:-}"
  [ -n "$repo" ] && [ -n "$run" ] && [ -n "$attempt" ] && [ -n "$job" ] || return 0
  local name crc rest
  local suffix="${MCL_RUNQUOTA_SESSION_SUFFIX:-}"
  name="$(group_safe "ci/${repo}/${run}.${attempt}/${job}${suffix:+/$suffix}")"
  if [ "${#name}" -gt 128 ]; then
    read -r crc rest <<EOF_CKSUM
$(printf '%s' "$name" | cksum)
EOF_CKSUM
    name="${name:0:119}~$(printf '%08x' "$crc")"
  fi
  printf '%s' "$name"
}

SESSION=""
if [ -n "${RUNQUOTA_SESSION:-}" ]; then
  SESSION="$RUNQUOTA_SESSION"
  SESSION_LINE="kept: RUNQUOTA_SESSION was already set to ${RUNQUOTA_SESSION} before this action ran"
else
  SESSION="$(group_name)"
  if [ -n "$SESSION" ]; then
    PRIORITY="${RUNQUOTA_SESSION_PRIORITY:-}"
    if [ -n "${GITHUB_ENV:-}" ]; then
      echo "RUNQUOTA_SESSION=${SESSION}" >>"$GITHUB_ENV"
      if [ -z "$PRIORITY" ]; then
        PRIORITY="normal"
        echo "RUNQUOTA_SESSION_PRIORITY=${PRIORITY}" >>"$GITHUB_ENV"
      fi
    fi
    SESSION_LINE="job: ${SESSION} (priority ${PRIORITY:-normal})"
  else
    SESSION_LINE="none: not a GitHub Actions job (GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT or GITHUB_JOB is empty)"
  fi
fi
# A preset value is printed as given; one with a line break cannot reach the
# outputs file safely, so the output is left empty for it.
case "$SESSION" in
*$'\n'* | *$'\r'*) SESSION="" ;;
esac
echo "setup-dev-env: runquota session: ${SESSION_LINE}"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "- RunQuota session group: ${SESSION_LINE}" >>"$GITHUB_STEP_SUMMARY"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "runquota-endpoint=${EXPORTED}"
    echo "runquota-endpoint-source=${DECISION}"
    echo "runquota-endpoint-class=${CLASS}"
    echo "runquota-host-id=${HOST_ID}"
    echo "runquota-session=${SESSION}"
  } >>"$GITHUB_OUTPUT"
fi
exit 0

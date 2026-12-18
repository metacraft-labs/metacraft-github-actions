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
# THE CLIENT. The step asks whether a daemon answers with the `runquota`
# client when one is at hand: MCL_RUNQUOTA_BIN; RUNQUOTA_BIN (exported by
# setup-reprobuild's source build, the client built beside the installed
# repro); else `runquota` on PATH. "Answers" is then `runquota status`
# succeeding on the socket, bounded by MCL_RUNQUOTA_PROBE_TIMEOUT seconds
# (default 10), as every call to the daemon here is. With no client at hand,
# a connection is tried (with python3 or perl, no request sent). A socket a
# stopped daemon left behind, or one this account may not use, refuses it. A
# connection accepted is NOT an answer: the daemon may still refuse this
# account's requests, and an exported RUNQUOTA_SOCKET would point every later
# `repro` at it. So on the host path the endpoint is then not exported:
# decision `hint`, with MCL_RUNQUOTA_ENDPOINT_HINT for dev-exec, which asks it
# with the client it realises and leases only when it answers. An endpoint
# the workflow named (the input, or RUNQUOTA_SOCKET already set) is kept as
# named either way. The step never realises a client itself: a host's NixOS module
# installs none for the runner accounts, and realising the pinned one costs up
# to minutes on a cold Nix cache, which a job that leases nothing must not
# pay. When the chosen endpoint answers, the step exports the client's path as
# MCL_RUNQUOTA_CLIENT when it has one, and otherwise MCL_RUNQUOTA_PIN_FILE (this
# repository's pin set), from which dev-exec realises the pinned client at
# the first step it leases (dev-exec-lease.sh, runquota-pin-client.sh).
# Leasing is on when the `runquota-lease-steps` input
# (MCL_RUNQUOTA_LEASE_STEPS_INPUT) is true, which exports
# MCL_RUNQUOTA_LEASE_STEPS=true, and so does leaving it empty on a
# self-hosted runner (MCL_RUNNER_ENVIRONMENT) once the
# MCL_DEFAULT_LEASE_SELF_HOSTED switch in action.yml is true.
#
# DECISION is one of:
#   caller   — RUNQUOTA_SOCKET was already set; untouched.
#   input    — the `runquota-socket` input names an endpoint; exported as given
#              (an operator's explicit choice), with a warning when nothing
#              answers there.
#   host     — a daemon answers on the host rendezvous socket; exported.
#   hint     — with no client at hand, the host socket accepts a connection;
#              not exported. MCL_RUNQUOTA_ENDPOINT_HINT and the pin file are,
#              for dev-exec to ask it with the pinned client.
#   windows  — nothing to export: the host's endpoint is a fixed named pipe,
#              which every client uses by default.
#   absent   — no host daemon found. Nothing is exported and the job does NOT
#              fail: `repro` then adopts, or starts, the invoking user's shared
#              per-user daemon on its own, which is the supported fallback on
#              a runner with no RunQuota service. Not an error, and not
#              silent: the decision is always printed.
#   stale    — a socket is there but nothing answers (or, with no client and
#              neither python3 nor perl, whether it answers cannot be told).
#              Nothing is exported, for the same
#              reason: pointing every later step at an endpoint that does not
#              answer would turn a working fallback into a failure.
#
# "Answers" is defined under THE CLIENT. A socket file alone is not an answer:
# it outlives a daemon that was killed.
#
# HOST IDENTITY. A CI job record is joined to RunQuota's observation rows by the
# host id and the session id, so the job's log names both. When the endpoint
# chosen (caller, input, host, or the Windows default pipe) answers
# `runquota status --json` with a `host_id`, the endpoint line ends in
# ` host_id=<id>` and the id is written to the `runquota-host-id` output. An
# unknown id prints nothing, and an id with any character outside
# [A-Za-z0-9._-] is treated as unknown, because the line and the output are
# parsed downstream. The step also exports REPRO_ANNOUNCE_RUNQUOTA_SESSION=1 on
# every path, so `repro` prints `runquota: session_id=<id>` on stderr for each
# RunQuota session it registers in the later steps.
#
# PORTABILITY. bash 3.2 (GitHub's macOS images) and Git Bash on Windows; no
# awk/sed/grep. `cksum` (POSIX) only for an over-long session name; python3
# or perl only to test a connection when no client is at hand.
#
# INPUTS arrive as environment variables set by the action's `env:` block:
#   MCL_RUNQUOTA_SOCKET_INPUT   the `runquota-socket` input (may be empty)
#   MCL_RUNQUOTA_HOST_SOCKETS   space-separated rendezvous sockets to try;
#                               default /run/runquota/runquotad.sock (Linux) or
#                               /var/run/runquota/runquotad.sock (macOS). Set by
#                               the contract suite, which must not use /run.
#   MCL_RUNQUOTA_BIN            the `runquota` client; default: see THE CLIENT.
#   MCL_RUNQUOTA_PIN_FILE       the pin set exported for dev-exec's pin route;
#                               default ../pins/default.nix beside this script.
#                               Empty exports none.
#   GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_JOB
#                               the job's identity, set by the runner.
# Outputs: `runquota-endpoint`, `runquota-endpoint-source` (the DECISION),
# `runquota-endpoint-class` (`ci` when the class socket was chosen, else
# empty), `runquota-host-id` (empty when unknown) and `runquota-session` (the
# group in force for the later steps, empty when none) to $GITHUB_OUTPUT;
# RUNQUOTA_SOCKET, and MCL_RUNQUOTA_CLIENT or MCL_RUNQUOTA_PIN_FILE, to
# $GITHUB_ENV as described above,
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
if [ -n "$PIN_FILE" ] && [ -f "$PIN_FILE" ]; then
  PIN_FILE="$(cd "$(dirname "$PIN_FILE")" && pwd)/$(basename "$PIN_FILE")"
else
  PIN_FILE=""
fi
# The reservation class whose socket the job claims when the host serves one.
CI_CLASS="ci"

# Every call to the daemon is bounded: this step runs in every job, and a
# daemon that accepts a connection and then never answers must not hang it.
PROBE_TIMEOUT="${MCL_RUNQUOTA_PROBE_TIMEOUT:-10}"
case "$PROBE_TIMEOUT" in "" | *[!0123456789]* | 0) PROBE_TIMEOUT=10 ;; esac

# bounded SECONDS COMMAND...: COMMAND, ended after SECONDS (TERM, then KILL two
# seconds later); its status, or 124 when it was ended. coreutils `timeout`
# where there is one; elsewhere (a stock macOS runner) a watchdog. The
# watchdog writes nothing and holds none of the command's output open, so a
# caller that captures the output with $(...) is not kept waiting for it.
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
  # A command the watchdog ended reports the signal; say "timed out" as
  # timeout(1) does.
  case "$rc" in 143 | 137) rc=124 ;; esac
  return "$rc"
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
# Only a connect: no request is sent. With no client at hand, it is the
# answer (see THE CLIENT).
connects() {
  [ -S "$1" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    bounded "$PROBE_TIMEOUT" python3 -I -c '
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
    bounded "$PROBE_TIMEOUT" perl -MSocket -e 'socket(my $s, PF_UNIX, SOCK_STREAM, 0) or exit 2;
      connect($s, pack_sockaddr_un($ARGV[0])) or exit 1; exit 0' "$1" 2>/dev/null
    return $?
  fi
  return 2
}

CLI=""
CLI_FROM=""
if [ -n "${MCL_RUNQUOTA_BIN:-}" ]; then
  CLI="$MCL_RUNQUOTA_BIN"
  CLI_FROM="MCL_RUNQUOTA_BIN"
elif [ -n "${RUNQUOTA_BIN:-}" ] && [ -x "${RUNQUOTA_BIN}" ]; then
  CLI="$RUNQUOTA_BIN"
  CLI_FROM="RUNQUOTA_BIN"
fi
if [ -z "$CLI" ]; then
  CLI="$(command -v runquota 2>/dev/null || true)"
  [ -z "$CLI" ] || CLI_FROM="PATH"
fi

# answers SOCKET: 0 when a daemon answers `runquota status` there (a client
# at hand); with none, 3 when something accepts a connection there, which is
# not an answer (a daemon may still refuse this account's requests), 1 when
# nothing does, 2 when it cannot be told (see THE CLIENT).
answers() {
  if [ -n "$CLI" ] && [ -x "$CLI" ]; then
    RUNQUOTA_SOCKET="$1" bounded "$PROBE_TIMEOUT" "$CLI" status >/dev/null 2>&1
    return
  fi
  local rc=0
  connects "$1" || rc=$?
  [ "$rc" != 0 ] || return 3
  return "$rc"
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
    json="$(RUNQUOTA_SOCKET="$1" bounded "$PROBE_TIMEOUT" "$CLI" status --json 2>/dev/null)" || return 0
  else
    # Only on the `windows` path, where RUNQUOTA_SOCKET is not set (it would
    # have been the `caller` decision).
    json="$(bounded "$PROBE_TIMEOUT" "$CLI" status --json 2>/dev/null)" || return 0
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

# Whether an answer can be had at all: with no client at hand and neither
# python3 nor perl to test a connection with, it cannot, and the job's log
# must say that rather than that no daemon answered.
UNPROBED=false
if { [ -z "$CLI" ] || [ ! -x "$CLI" ]; } && ! command -v python3 >/dev/null 2>&1 &&
  ! command -v perl >/dev/null 2>&1; then
  UNPROBED=true
fi
UNPROBED_TEXT="with no runquota client and neither python3 nor perl here, whether a daemon answers cannot be told"

DECISION=""
ENDPOINT=""
REASON=""
HINT=""
# Whether a daemon answered on ENDPOINT: only then can dev-exec lease a step.
ANSWERED=false
CLASS=""

# probe SOCKET: ask the socket of class $CI_CLASS beside SOCKET first, on its
# own: its permissions are separate from the shared socket's, so an account
# may be allowed on one and not the other. Sets ENDPOINT, CLASS and NOTE and
# returns as `answers` does for the one chosen: the class socket wins when it
# answers (0) or, with no client, accepts a connection (3).
probe() {
  local class_sock rc
  class_sock="$(class_socket_beside "$1")"
  NOTE=""
  if [ "$class_sock" != "$1" ] && [ -S "$class_sock" ]; then
    rc=0
    answers "$class_sock" || rc=$?
    case "$rc" in
    0 | 3)
      take_class "$1" "$class_sock"
      return "$rc"
      ;;
    esac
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
  # The caller chose the endpoint, as with the input: a connection accepted
  # is enough to give dev-exec a client for it.
  rc=0
  answers "$ENDPOINT" || rc=$?
  if [ "$rc" = 0 ] || [ "$rc" = 3 ]; then ANSWERED=true; fi
elif [ -n "$INPUT" ]; then
  DECISION="input"
  rc=0
  probe "$INPUT" || rc=$?
  if [ "$rc" = 0 ] || [ "$rc" = 3 ]; then
    # The workflow named this endpoint: it is exported as given, and a
    # connection accepted is reason enough to give dev-exec a client for it.
    ANSWERED=true
    REASON="runquota-socket names ${INPUT}, and a daemon answers there${NOTE}"
  else
    ENDPOINT="$INPUT"
    CLASS=""
    if [ "$UNPROBED" = true ]; then
      REASON="runquota-socket names ${INPUT}; ${UNPROBED_TEXT}, exporting it as given"
    else
      REASON="runquota-socket names ${INPUT}; nothing answers there yet, exporting it as given"
    fi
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
    rc=0
    probe "$sock" || rc=$?
    if [ "$rc" = 0 ]; then
      DECISION="host"
      ANSWERED=true
      REASON="the host's RunQuota daemon answers on ${sock}${NOTE}"
      break
    fi
    if [ "$rc" = 3 ]; then
      # Only a connection accepted: not exported, since every later `repro`
      # would be pointed at an endpoint that may refuse its requests. dev-exec
      # asks it with the client it realises, and leases only if it answers.
      DECISION="hint"
      HINT="$ENDPOINT"
      ENDPOINT=""
      CLASS=""
      REASON="${HINT} accepts a connection, but with no runquota client here that is not an answer; not exporting it (dev-exec asks it with the pinned client)"
      break
    fi
    DECISION="stale"
    ENDPOINT=""
    if [ "$UNPROBED" = true ]; then
      REASON="${sock} exists, but ${UNPROBED_TEXT}; not exporting it"
    else
      REASON="${sock} exists but no daemon answers there; not exporting it"
    fi
  done
fi
if [ "$ANSWERED" = true ]; then
  if [ -n "$CLI" ] && [ -x "$CLI" ]; then
    REASON="${REASON} (asked with the client from ${CLI_FROM})"
  else
    REASON="${REASON} (no client at hand: a connection was accepted)"
  fi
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
case "$PIN_FILE" in
*$'\n'* | *$'\r'*) PIN_FILE="" ;;
esac
case "$HINT" in
*$'\n'* | *$'\r'*) HINT="" ;;
esac
if [ -n "$HINT" ] && [ -n "$PIN_FILE" ] && [ -n "${GITHUB_ENV:-}" ]; then
  echo "MCL_RUNQUOTA_ENDPOINT_HINT=${HINT}" >>"$GITHUB_ENV"
  echo "MCL_RUNQUOTA_PIN_FILE=${PIN_FILE}" >>"$GITHUB_ENV"
fi
if [ "$ANSWERED" = true ] && [ -n "${GITHUB_ENV:-}" ]; then
  if [ -n "$CLI" ] && [ -x "$CLI" ]; then
    echo "MCL_RUNQUOTA_CLIENT=${CLI}" >>"$GITHUB_ENV"
  elif [ -n "$PIN_FILE" ]; then
    # dev-exec realises the pinned client at the first step it leases.
    echo "MCL_RUNQUOTA_PIN_FILE=${PIN_FILE}" >>"$GITHUB_ENV"
  fi
fi
# dev-exec's notice then says that it could not tell, not that no daemon
# answered.
case "$DECISION" in
caller | input | stale)
  if [ "$UNPROBED" = true ] && [ "$ANSWERED" != true ] && [ -n "${GITHUB_ENV:-}" ]; then
    echo "MCL_RUNQUOTA_UNPROBED=true" >>"$GITHUB_ENV"
  fi
  ;;
esac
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
*)
  # The value is not echoed: a line break in it would start a workflow
  # command of its own.
  echo "::warning::setup-dev-env: runquota-lease-steps must be true or false; dev-exec steps are not leased" >&2
  ;;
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

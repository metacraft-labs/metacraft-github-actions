#!/usr/bin/env bash
#
# export-runquota-endpoint-step-test.sh — contract suite for
# export-runquota-endpoint.sh.
#
# WHAT IS BEING GUARDED
# ---------------------
# Later steps of a job must draw on the HOST's RunQuota daemon, not start a
# private one. The script exports RUNQUOTA_SOCKET when a daemon answers on the
# host's rendezvous socket, and must NEVER fail the job: on a runner with no
# RunQuota service it exports nothing and `repro` falls back to the user's
# shared daemon. Pointing every later step at a socket that does not answer
# would turn that working fallback into a failure, so a stale socket file (the
# leftover of a killed daemon) must not be exported either.
#
# Cases (rendezvous paths are overridden into a scratch directory; the real
# /run is neither read nor written):
#   1. a daemon answers            -> exported, source `host`
#   2. no socket at all            -> nothing exported, exit 0, source `absent`
#   3. a socket file, nobody home  -> nothing exported, exit 0, source `stale`
#   4. no runquota client on PATH  -> nothing exported (cannot verify), exit 0
#   5. a caller's RUNQUOTA_SOCKET  -> left alone, source `caller`
#   6. the runquota-socket input   -> exported as given, source `input`
#   7. no rendezvous candidates (Windows) -> nothing exported, source `windows`
#  10. the endpoint reports a host id -> ` host_id=<id>` on the endpoint line,
#      `runquota-host-id` output, REPRO_ANNOUNCE_RUNQUOTA_SESSION=1 exported
#  11. no host id (`null`, or an older daemon with no member) -> nothing printed
#  12. an id outside [A-Za-z0-9._-] -> treated as unknown
#  13. no endpoint -> announcement still exported
#  14. Windows named pipe -> the default endpoint's host id is printed
#  15. a GitHub job -> RUNQUOTA_SESSION=ci/<owner>/<repo>/<run>.<attempt>/<job>
#      and RUNQUOTA_SESSION_PRIORITY=normal exported, `runquota-session` output
#  16. a workflow's own RUNQUOTA_SESSION (and priority) -> left alone
#  17. a workflow's own priority only -> the group is named, the priority kept
#  18. a name over 128 bytes -> 119 bytes, `~`, 8 hex digits of its CRC-32;
#      bytes outside [A-Za-z0-9._/-] -> `_`
#  19. not a GitHub job -> no group exported
#  20. `class-ci.sock` beside the host socket answers -> it is exported,
#      `runquota-endpoint-class=ci`; paired with a mutant that never takes it
#  21. it exists but does not answer -> the shared socket is exported
#  22. a caller's RUNQUOTA_SOCKET -> never redirected to a class socket
#  23. MCL_RUNQUOTA_CLIENT is exported exactly when the endpoint answered
#  24. RUNQUOTA_BIN (a source-built repro's client) is used when no
#      MCL_RUNQUOTA_BIN is given and nothing is on PATH
#  27. a client path with a line break is never exported (it would inject a
#      variable); paired with a mutant without the guard
#  28. the group is sanitised byte-wise under a UTF-8 locale too; paired with
#      a mutant without the C locale
#  29. `runquota-session-suffix` is appended as /<suffix>, sanitised
#  30. leasing dev-exec steps (MCL_RUNQUOTA_LEASE_STEPS=true): the
#      `runquota-lease-steps` input, when set, decides (true or false); left
#      empty, it is off, except on a self-hosted runner with the
#      MCL_DEFAULT_LEASE_SELF_HOSTED switch true; anything else warns and
#      turns nothing on
#  33. this account may use class-ci.sock but not the shared socket -> the
#      class socket is probed on its own and exported (host and input)
#  37. a socket nothing listens on, with python3 at hand: the line says no
#      daemon answers, and MCL_RUNQUOTA_UNPROBED is not exported
#  36. action.yml: the export step's env maps MCL_RUNNER_ENVIRONMENT to
#      `${{ runner.environment }}` and ships MCL_DEFAULT_LEASE_SELF_HOSTED as
#      "false", and every MCL_* variable of that env block is one the script
#      reads (a deleted or misspelt mapping fails here); with the shipped
#      switch a self-hosted runner's steps are not leased
#  38. what the job's exported environment allows, against a real daemon
#      with a `ci` class: the agent's group cannot be joined from the class
#      socket, and `config set` cannot change a host file the job cannot
#      write (with a control that a writable one does change)
#  39. a listener that accepts and never answers: every probe ends within
#      MCL_RUNQUOTA_PROBE_TIMEOUT and nothing is exported
# and every case prints its decision to the log and the job summary.
# plus, when the real `runquota` and `runquotad` are available, case 1 again
# against a real daemon on any OS with unix sockets (Linux, macOS), and
# against a real daemon serving a `ci` class: the
# class socket is chosen, and a lease taken with the exported environment
# lands in the job's group with class `ci` (reported SKIPPED, never as a
# pass, when they are not). With no client at hand, the step answers by a
# connection against the real daemon, exports the pin file for dev-exec, and
# never runs nix (case 31; 31b a stale socket; 35 neither python3 nor perl:
# nothing exported). A stub `nix` that records its calls stands first on PATH
# there, and in the control-flow cases of runquota-pin-client.sh, the pin
# route dev-exec runs at the first leased step: a build that does not finish
# within MCL_RUNQUOTA_PIN_TIMEOUT is abandoned (32), one that ignores SIGTERM
# is killed after a short grace (34). Where `nix` is on PATH, case 26 runs the
# real route on an empty HOME (a cold Nix cache) with the shipped 300 s bound
# (SKIPPED otherwise). MCL_TEST_RUNQUOTA_BIN / MCL_TEST_RUNQUOTAD_BIN choose
# the real binaries; the default is the ones on PATH.
# The real-daemon cases are reported SKIPPED, never as a pass, when a binary
# is missing (the skip names which, and where it was looked for) and on
# Windows, where runquotad listens on a named pipe instead.
# export-runquota-endpoint-step-portability-test.sh runs this suite on an
# emulated macOS.
#
# The client in cases 1-6 is a stub whose `status` succeeds only while a marker
# file named after the socket exists: the suite must run on a stock runner that
# has no RunQuota. A stub proves the script's logic; the real-daemon case is
# what proves the script and the real client agree.
#
# NEGATIVE CONTROL: the stale-socket case is paired with a MUTANT of the shipped
# script whose `answers` check always succeeds, and the suite requires that case
# to FAIL against the mutant. `mutate` aborts when the line it is told to
# replace is not there, so a control that silently stopped mutating cannot pass.
#
# Needs python3 (to bind a real unix socket) and no network.
# Run:  bash setup-dev-env/export-runquota-endpoint-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/export-runquota-endpoint.sh"
PIN_CLIENT="${HERE}/runquota-pin-client.sh"
TMP="$(mktemp -d)"
daemon_pid=""
cleanup() {
  # Stop only the daemon started here, only while the PID still names a process
  # under this suite's directory; never by name. The command line is asked of
  # `ps -o command= -p` (procps on Linux, BSD ps on macOS), not read from
  # /proc, which macOS does not have: there a /proc test was always false and
  # a cancelled run left the daemon running. `-ww`: no truncation to a width.
  if [ -n "$daemon_pid" ] && kill -0 "$daemon_pid" 2>/dev/null; then
    case "$(ps -ww -o command= -p "$daemon_pid" 2>/dev/null)" in
    *"$TMP/"*)
      kill "$daemon_pid" 2>/dev/null || true
      wait "$daemon_pid" 2>/dev/null || true
      ;;
    esac
  fi
  rm -rf "${TMP:?}"
}
trap cleanup EXIT

failures=0
skips=0
pass() { printf 'ok   %s\n' "$1"; }
fail() {
  printf 'FAIL %s\n' "$1"
  failures=$((failures + 1))
}
skip() {
  printf 'SKIP %s\n' "$1"
  skips=$((skips + 1))
}

command -v python3 >/dev/null || {
  echo "FAIL python3 is required" >&2
  exit 1
}

# A unix socket FILE that nobody listens on: bound, then closed. This is what a
# killed daemon leaves behind.
make_socket_file() {
  python3 - "$1" <<'PY'
import os, socket, sys
path = sys.argv[1]
s = socket.socket(socket.AF_UNIX)
s.bind(path)
s.close()
assert os.path.exists(path)
PY
}

# The stub client: `status` succeeds while "$RUNQUOTA_SOCKET.alive" exists.
STUB_DIR="$TMP/stubbin"
mkdir -p "$STUB_DIR"
# `status --json` prints "$RUNQUOTA_SOCKET.json" when that file exists: the
# daemon's status object as the real client prints it, with or without a
# `host_id`. With no RUNQUOTA_SOCKET (the Windows named pipe) the stub answers
# for MCL_STUB_DEFAULT_ENDPOINT, the endpoint a client uses by default.
cat >"$STUB_DIR/runquota" <<'EOS'
#!/usr/bin/env bash
sock="${RUNQUOTA_SOCKET:-${MCL_STUB_DEFAULT_ENDPOINT:-/nonexistent}}"
[ "${1:-}" = status ] && [ -e "$sock.alive" ] || exit 1
if [ "${2:-}" = --json ] && [ -e "$sock.json" ]; then
  cat "$sock.json"
fi
EOS
chmod +x "$STUB_DIR/runquota"

# run_step SCRIPT CASE_DIR [VAR=value ...]: run the script in an empty
# environment of its own; leaves $status, and the files env/out/log in CASE_DIR.
run_step() {
  local script="$1" dir="$2"
  shift 2
  mkdir -p "$dir"
  : >"$dir/env"
  : >"$dir/out"
  : >"$dir/summary"
  status=0
  # No pin file is exported unless a case names one.
  env -i PATH="$PATH" HOME="$dir" GITHUB_ENV="$dir/env" GITHUB_OUTPUT="$dir/out" \
    GITHUB_STEP_SUMMARY="$dir/summary" MCL_RUNQUOTA_PIN_FILE= "$@" bash "$script" >"$dir/log" 2>&1 || status=$?
}
exported() { cat "$1/env"; }
# Only the RUNQUOTA_SOCKET line: the step always exports
# REPRO_ANNOUNCE_RUNQUOTA_SESSION as well, which says nothing about the endpoint.
exported_socket() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in RUNQUOTA_SOCKET=*) printf '%s\n' "$line" ;; esac
  done <"$1/env"
}

mutate() { # mutate <out> <exact line to replace> <replacement>
  local out="$1" from="$2" to="$3" line found=0
  : >"$out"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$from" ]; then
      printf '%s\n' "$to" >>"$out"
      found=1
    else
      printf '%s\n' "$line" >>"$out"
    fi
  done <"$SCRIPT"
  [ "$found" = 1 ] || {
    echo "mutate: the line to replace is not in $SCRIPT: $from" >&2
    exit 1
  }
}

sockdir="$TMP/run"
mkdir -p "$sockdir"
SOCK="$sockdir/runquotad.sock"

# 2. No socket at all.
run_step "$SCRIPT" "$TMP/c2" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH"
if [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c2")" ] && grep -q '^runquota-endpoint-source=absent$' "$TMP/c2/out"; then
  pass "no socket: nothing exported, job not failed, source absent"
else
  fail "no socket: status=$status env='$(exported_socket "$TMP/c2")' $(cat "$TMP/c2/log")"
fi

# 3. A socket file nobody answers on.
make_socket_file "$SOCK"
run_step "$SCRIPT" "$TMP/c3" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH"
if [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c3")" ] && grep -q '^runquota-endpoint-source=stale$' "$TMP/c3/out"; then
  pass "stale socket: nothing exported, job not failed, source stale"
else
  fail "stale socket: status=$status env='$(exported_socket "$TMP/c3")' $(cat "$TMP/c3/log")"
fi

# 3m. The control: a script that treats any socket file as an answer exports it.
mutate "$TMP/mutant.sh" '    RUNQUOTA_SOCKET="$1" bounded "$PROBE_TIMEOUT" "$CLI" status >/dev/null 2>&1' '    true'
run_step "$TMP/mutant.sh" "$TMP/c3m" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH" MCL_RUNQUOTA_BIN="$STUB_DIR/runquota"
if [ -n "$(exported_socket "$TMP/c3m")" ]; then
  pass "control: without the answer check the stale socket IS exported (case 3 is a real test)"
else
  fail "control: the mutant without the answer check still passed case 3"
fi

# 1. A daemon answers.
: >"$SOCK.alive"
run_step "$SCRIPT" "$TMP/c1" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH"
if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c1")" = "RUNQUOTA_SOCKET=$SOCK" ] &&
  grep -q '^runquota-endpoint-source=host$' "$TMP/c1/out" && grep -q "^runquota-endpoint=$SOCK\$" "$TMP/c1/out"; then
  pass "a daemon answers: RUNQUOTA_SOCKET exported to the job, source host"
else
  fail "a daemon answers: status=$status env='$(exported_socket "$TMP/c1")' $(cat "$TMP/c1/log")"
fi
grep -q 'setup-dev-env: runquota endpoint: host' "$TMP/c1/log" && [ -s "$TMP/c1/summary" ] &&
  pass "the decision is printed and summarised" || fail "the decision was not printed to the log and summary"

# 4. The client is not available: cannot verify, so nothing is exported.
run_step "$SCRIPT" "$TMP/c4" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" MCL_RUNQUOTA_BIN="$TMP/no-such-client"
if [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c4")" ]; then
  pass "no client: an unverifiable socket is not exported, job not failed"
else
  fail "no client: status=$status env='$(exported_socket "$TMP/c4")' $(cat "$TMP/c4/log")"
fi

# 5. A caller's own RUNQUOTA_SOCKET is left alone.
run_step "$SCRIPT" "$TMP/c5" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH" RUNQUOTA_SOCKET="$TMP/mine.sock"
if [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c5")" ] && grep -q '^runquota-endpoint-source=caller$' "$TMP/c5/out"; then
  pass "a caller's RUNQUOTA_SOCKET is left alone"
else
  fail "caller's socket: status=$status env='$(exported_socket "$TMP/c5")' $(cat "$TMP/c5/log")"
fi

# 6. The input names an endpoint: exported as given, even before it answers.
run_step "$SCRIPT" "$TMP/c6" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH" MCL_RUNQUOTA_SOCKET_INPUT="$TMP/chosen.sock"
if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c6")" = "RUNQUOTA_SOCKET=$TMP/chosen.sock" ] &&
  grep -q '^runquota-endpoint-source=input$' "$TMP/c6/out" && grep -q '::warning::' "$TMP/c6/log"; then
  pass "the runquota-socket input is exported as given, with a warning when nothing answers"
else
  fail "input: status=$status env='$(exported_socket "$TMP/c6")' $(cat "$TMP/c6/log")"
fi

# 6b. A multi-line input would inject a second variable into $GITHUB_ENV: refused.
run_step "$SCRIPT" "$TMP/c6b" MCL_RUNQUOTA_HOST_SOCKETS="$SOCK" PATH="$STUB_DIR:$PATH" \
  MCL_RUNQUOTA_SOCKET_INPUT=$'/x.sock\nEVIL=1'
if [ "$status" != 0 ] && [ -z "$(exported_socket "$TMP/c6b")" ] && [ ! -s "$TMP/c6b/out" ]; then
  pass "a multi-line runquota-socket input is refused and writes nothing"
else
  fail "newline input: status=$status env='$(exported_socket "$TMP/c6b")'"
fi

# 7. Windows-style platform: no candidates means nothing to export.
run_step "$SCRIPT" "$TMP/c7" MCL_RUNQUOTA_HOST_SOCKETS= PATH="$STUB_DIR:$PATH"
if [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c7")" ] && grep -q '^runquota-endpoint-source=windows$' "$TMP/c7/out"; then
  pass "no rendezvous candidates (Windows named pipe): nothing to export, job not failed"
else
  fail "no candidates: status=$status $(cat "$TMP/c7/log")"
fi

# 10. The endpoint names its host: `host_id=<id>` on the endpoint line and the
#     `runquota-host-id` output, and REPRO_ANNOUNCE_RUNQUOTA_SESSION=1 for the
#     later steps, so a job record joins the observation rows by host and
#     session. The stub prints the daemon's status object as the real client
#     does: its members at the top level, `enforcement` and `measurement`
#     beside them.
HID_SOCK="$sockdir/hid.sock"
make_socket_file "$HID_SOCK"
: >"$HID_SOCK.alive"
status_json() { # status_json <host_id member text>
  printf '{"active_sessions":0,"active_leases":0,"total_granted":3,"total_finished":3,%s"total_rejected":0,"capacity":{"cpu_budget_milli":4000},"enforcement":{"os":"linux"},"measurement":{"os":"linux"}}\n' "$1"
}
endpoint_line() { # the one endpoint line of a case's log
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "setup-dev-env: runquota endpoint: "*) printf '%s\n' "$line" ;; esac
  done <"$1/log"
}
has_line() { # has_line <file> <exact line>
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    [ "$line" = "$2" ] && return 0
  done <"$1"
  return 1
}

status_json '"host_id":"rqh-01HZX9.a_b-c",' >"$HID_SOCK.json"
run_step "$SCRIPT" "$TMP/c10" MCL_RUNQUOTA_HOST_SOCKETS="$HID_SOCK" PATH="$STUB_DIR:$PATH"
c10_line="$(endpoint_line "$TMP/c10")"
case "$c10_line" in
"setup-dev-env: runquota endpoint: host: "*" host_id=rqh-01HZX9.a_b-c") c10_ok=1 ;;
*) c10_ok=0 ;;
esac
if [ "$status" = 0 ] && [ "$c10_ok" = 1 ] &&
  has_line "$TMP/c10/out" "runquota-host-id=rqh-01HZX9.a_b-c" &&
  has_line "$TMP/c10/env" "REPRO_ANNOUNCE_RUNQUOTA_SESSION=1" &&
  has_line "$TMP/c10/env" "RUNQUOTA_SOCKET=$HID_SOCK"; then
  pass "a daemon with a host id: host_id= on the endpoint line, runquota-host-id output, session announcement exported"
else
  fail "host id: status=$status line='$c10_line' out='$(cat "$TMP/c10/out")' env='$(exported "$TMP/c10")'"
fi

# 11. A daemon without one (capture off answers `null`; an older daemon has no
#     member at all): nothing printed for it, an empty output, and the session
#     announcement still exported.
for variant in null missing; do
  case "$variant" in
  null) status_json '"host_id":null,' >"$HID_SOCK.json" ;;
  missing) status_json '' >"$HID_SOCK.json" ;;
  esac
  run_step "$SCRIPT" "$TMP/c11$variant" MCL_RUNQUOTA_HOST_SOCKETS="$HID_SOCK" PATH="$STUB_DIR:$PATH"
  line="$(endpoint_line "$TMP/c11$variant")"
  case "$line" in *host_id=*) printed=1 ;; *) printed=0 ;; esac
  if [ "$status" = 0 ] && [ "$printed" = 0 ] && [ -n "$line" ] &&
    has_line "$TMP/c11$variant/out" "runquota-host-id=" &&
    has_line "$TMP/c11$variant/env" "REPRO_ANNOUNCE_RUNQUOTA_SESSION=1"; then
    pass "a daemon with no host id ($variant): nothing printed, empty output, announcement exported"
  else
    fail "no host id ($variant): status=$status line='$line' out='$(cat "$TMP/c11$variant/out")' env='$(exported "$TMP/c11$variant")'"
  fi
done

# 12. An id outside [A-Za-z0-9._-] is treated as unknown: the endpoint line and
#     the output are parsed downstream, so a space, a quote escape or a shell
#     metacharacter must not reach them.
for unsafe in 'rqh-a b' 'rqh-a\"b' 'rqh-$(id)' 'rqh-a;b' ''; do
  status_json "\"host_id\":\"$unsafe\"," >"$HID_SOCK.json"
  run_step "$SCRIPT" "$TMP/c12" MCL_RUNQUOTA_HOST_SOCKETS="$HID_SOCK" PATH="$STUB_DIR:$PATH"
  line="$(endpoint_line "$TMP/c12")"
  case "$line" in *host_id=*) printed=1 ;; *) printed=0 ;; esac
  if [ "$status" = 0 ] && [ "$printed" = 0 ] && has_line "$TMP/c12/out" "runquota-host-id=" &&
    has_line "$TMP/c12/env" "REPRO_ANNOUNCE_RUNQUOTA_SESSION=1"; then
    pass "an unsafe host id ('$unsafe') is treated as unknown"
  else
    fail "unsafe host id ('$unsafe'): status=$status line='$line' out='$(cat "$TMP/c12/out")'"
  fi
done

# 12m. The control: without the character check, the unsafe id reaches the line.
mutate "$TMP/mutant-id.sh" '  "" | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 0 ;;' '  "") return 0 ;;'
status_json '"host_id":"rqh-a;b",' >"$HID_SOCK.json"
run_step "$TMP/mutant-id.sh" "$TMP/c12m" MCL_RUNQUOTA_HOST_SOCKETS="$HID_SOCK" PATH="$STUB_DIR:$PATH"
case "$(endpoint_line "$TMP/c12m")" in
*" host_id=rqh-a;b") pass "control: without the character check the unsafe id IS printed (case 12 is a real test)" ;;
*) fail "control: the mutant without the character check still passed case 12" ;;
esac

# 13. No endpoint at all: no host id, and the announcement is exported anyway
#     (repro then registers with the user's shared daemon, whose sessions are
#     joined the same way).
if has_line "$TMP/c2/env" "REPRO_ANNOUNCE_RUNQUOTA_SESSION=1" && has_line "$TMP/c2/out" "runquota-host-id="; then
  pass "no endpoint: announcement exported, empty runquota-host-id"
else
  fail "no endpoint: out='$(cat "$TMP/c2/out")' env='$(exported "$TMP/c2")'"
fi

# 14. The Windows named pipe: the endpoint is the client's default, so the host
#     id is asked of it with no RUNQUOTA_SOCKET.
status_json '"host_id":"rqh-win",' >"$HID_SOCK.json"
run_step "$SCRIPT" "$TMP/c14" MCL_RUNQUOTA_HOST_SOCKETS= PATH="$STUB_DIR:$PATH" MCL_STUB_DEFAULT_ENDPOINT="$HID_SOCK"
c14_line="$(endpoint_line "$TMP/c14")"
case "$c14_line" in *" host_id=rqh-win") c14_ok=1 ;; *) c14_ok=0 ;; esac
if [ "$status" = 0 ] && [ "$c14_ok" = 1 ] && has_line "$TMP/c14/out" "runquota-host-id=rqh-win" &&
  [ -z "$(exported_socket "$TMP/c14")" ]; then
  pass "Windows named pipe: the default endpoint's host id is printed, nothing exported as the socket"
else
  fail "windows host id: status=$status line='$c14_line' out='$(cat "$TMP/c14/out")'"
fi

value_of() { # value_of <file> <NAME>: the value of the last NAME= line, or nothing
  local line v=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) v="${line#"$2"=}" ;; esac
  done <"$1"
  printf '%s' "$v"
}
has_name() { # has_name <file> <NAME>: is there any NAME= line?
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) return 0 ;; esac
  done <"$1"
  return 1
}
JOB=(GITHUB_REPOSITORY=metacraft-labs/codetracer GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=3 GITHUB_JOB=build-linux)
WANT_GROUP="ci/metacraft-labs/codetracer/4242.3/build-linux"

# 15. The job's group and priority.
run_step "$SCRIPT" "$TMP/c15" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" "${JOB[@]}"
if [ "$status" = 0 ] && [ "$(value_of "$TMP/c15/env" RUNQUOTA_SESSION)" = "$WANT_GROUP" ] &&
  [ "$(value_of "$TMP/c15/env" RUNQUOTA_SESSION_PRIORITY)" = normal ] &&
  [ "$(value_of "$TMP/c15/out" runquota-session)" = "$WANT_GROUP" ] &&
  has_line "$TMP/c15/log" "setup-dev-env: runquota session: job: $WANT_GROUP (priority normal)"; then
  pass "a GitHub job: its group ci/<owner>/<repo>/<run>.<attempt>/<job> and priority normal are exported"
else
  fail "job group: status=$status env='$(exported "$TMP/c15")' log='$(cat "$TMP/c15/log")'"
fi

# 16. The workflow named the group itself: left alone, with its priority.
run_step "$SCRIPT" "$TMP/c16" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" "${JOB[@]}" \
  RUNQUOTA_SESSION=release/nightly RUNQUOTA_SESSION_PRIORITY=low
if [ "$status" = 0 ] && ! has_name "$TMP/c16/env" RUNQUOTA_SESSION &&
  ! has_name "$TMP/c16/env" RUNQUOTA_SESSION_PRIORITY &&
  [ "$(value_of "$TMP/c16/out" runquota-session)" = release/nightly ]; then
  pass "a workflow's own RUNQUOTA_SESSION and priority are left alone"
else
  fail "preset group: status=$status env='$(exported "$TMP/c16")' out='$(cat "$TMP/c16/out")'"
fi

# 17. Only the priority was set: the group is named, the priority kept.
run_step "$SCRIPT" "$TMP/c17" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" "${JOB[@]}" \
  RUNQUOTA_SESSION_PRIORITY=low
if [ "$status" = 0 ] && [ "$(value_of "$TMP/c17/env" RUNQUOTA_SESSION)" = "$WANT_GROUP" ] &&
  ! has_name "$TMP/c17/env" RUNQUOTA_SESSION_PRIORITY &&
  has_line "$TMP/c17/log" "setup-dev-env: runquota session: job: $WANT_GROUP (priority low)"; then
  pass "a workflow's own priority is kept when the step names the group"
else
  fail "preset priority: status=$status env='$(exported "$TMP/c17")'"
fi

# 18. Over 128 bytes: the first 119 bytes, `~` and the CRC-32 of the whole
#     (sanitised) name. Bytes outside the set (a space, a UTF-8 letter) are `_`.
long_repo="o/r$(printf 'x%.0s' $(seq 1 140))"
run_step "$SCRIPT" "$TMP/c18" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
  GITHUB_REPOSITORY="$long_repo" GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=j
full="ci/${long_repo}/1.1/j"
read -r crc _ <<EOF_CRC
$(printf '%s' "$full" | cksum)
EOF_CRC
want_long="${full:0:119}~$(printf '%08x' "$crc")"
got_long="$(value_of "$TMP/c18/env" RUNQUOTA_SESSION)"
run_step "$SCRIPT" "$TMP/c18b" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
  GITHUB_REPOSITORY="o/a b" GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=$'t\xc3\xa9st'
if [ "$status" = 0 ] && [ "$got_long" = "$want_long" ] && [ "${#got_long}" -eq 128 ] &&
  [ "$(value_of "$TMP/c18b/env" RUNQUOTA_SESSION)" = "ci/o/a_b/1.1/t__st" ]; then
  pass "an over-long group is cut to 128 bytes with a CRC suffix; unsafe bytes become _"
else
  fail "long group: got='$got_long' (${#got_long}) want='$want_long' sanitised='$(value_of "$TMP/c18b/env" RUNQUOTA_SESSION)'"
fi

# 19. Not a GitHub job: no group.
run_step "$SCRIPT" "$TMP/c19" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" GITHUB_REPOSITORY=o/r
if [ "$status" = 0 ] && ! has_name "$TMP/c19/env" RUNQUOTA_SESSION && has_line "$TMP/c19/out" "runquota-session="; then
  pass "outside a GitHub job no group is exported"
else
  fail "no job: env='$(exported "$TMP/c19")'"
fi

# 20. The host serves class `ci`, and this account may claim it.
csdir="$TMP/csrun"
mkdir -p "$csdir"
CS_SOCK="$csdir/runquotad.sock"
CI_SOCK="$csdir/class-ci.sock"
make_socket_file "$CS_SOCK"
make_socket_file "$CI_SOCK"
: >"$CS_SOCK.alive"
: >"$CI_SOCK.alive"
run_step "$SCRIPT" "$TMP/c20" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" PATH="$STUB_DIR:$PATH"
if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c20")" = "RUNQUOTA_SOCKET=$CI_SOCK" ] &&
  has_line "$TMP/c20/out" "runquota-endpoint-class=ci" && has_line "$TMP/c20/out" "runquota-endpoint=$CI_SOCK" &&
  has_line "$TMP/c20/out" "runquota-endpoint-source=host"; then
  pass "class-ci.sock beside the host socket answers: it is exported, class ci"
else
  fail "class socket: status=$status env='$(exported_socket "$TMP/c20")' out='$(cat "$TMP/c20/out")'"
fi
# The same with the input naming the shared socket.
run_step "$SCRIPT" "$TMP/c20i" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" MCL_RUNQUOTA_SOCKET_INPUT="$CS_SOCK"
if [ "$(exported_socket "$TMP/c20i")" = "RUNQUOTA_SOCKET=$CI_SOCK" ]; then
  pass "class-ci.sock beside the input's socket answers: it is exported"
else
  fail "class socket (input): env='$(exported_socket "$TMP/c20i")'"
fi

# 20m. The control: a script that never switches to the class socket fails 20.
mutate "$TMP/mutant-class.sh" '  ENDPOINT="$2"' '  :'
run_step "$TMP/mutant-class.sh" "$TMP/c20m" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" PATH="$STUB_DIR:$PATH"
if [ "$(exported_socket "$TMP/c20m")" != "RUNQUOTA_SOCKET=$CI_SOCK" ]; then
  pass "control: without the switch the class socket is NOT exported (case 20 is a real test)"
else
  fail "control: the mutant without the class switch still passed case 20"
fi

# 21. The class socket is there but refuses this account (or nothing listens).
rm -f "$CI_SOCK.alive"
run_step "$SCRIPT" "$TMP/c21" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" PATH="$STUB_DIR:$PATH"
if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c21")" = "RUNQUOTA_SOCKET=$CS_SOCK" ] &&
  has_line "$TMP/c21/out" "runquota-endpoint-class="; then
  pass "a class socket that does not answer: the shared socket is exported"
else
  fail "silent class socket: env='$(exported_socket "$TMP/c21")' out='$(cat "$TMP/c21/out")'"
fi
: >"$CI_SOCK.alive"

# 22. A caller's own socket is never redirected.
run_step "$SCRIPT" "$TMP/c22" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" RUNQUOTA_SOCKET="$CS_SOCK"
if [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c22")" ] && has_line "$TMP/c22/out" "runquota-endpoint-class="; then
  pass "a caller's RUNQUOTA_SOCKET is not redirected to its class socket"
else
  fail "caller + class: env='$(exported_socket "$TMP/c22")'"
fi

# 23. MCL_RUNQUOTA_CLIENT names the client exactly when the endpoint answered:
#     host (c20), a caller's answering socket (c22); not stale (c3), absent
#     (c2), nor an input that does not answer (c6).
if [ "$(value_of "$TMP/c20/env" MCL_RUNQUOTA_CLIENT)" = "$STUB_DIR/runquota" ] &&
  [ "$(value_of "$TMP/c22/env" MCL_RUNQUOTA_CLIENT)" = "$STUB_DIR/runquota" ] &&
  ! has_name "$TMP/c3/env" MCL_RUNQUOTA_CLIENT && ! has_name "$TMP/c2/env" MCL_RUNQUOTA_CLIENT &&
  ! has_name "$TMP/c6/env" MCL_RUNQUOTA_CLIENT; then
  pass "MCL_RUNQUOTA_CLIENT is exported exactly when the endpoint answered"
else
  fail "client export: c20='$(value_of "$TMP/c20/env" MCL_RUNQUOTA_CLIENT)' c22='$(value_of "$TMP/c22/env" MCL_RUNQUOTA_CLIENT)'"
fi

# 24. A source-built repro exports RUNQUOTA_BIN; with nothing on PATH it is
#     the client that asks.
run_step "$SCRIPT" "$TMP/c24" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" RUNQUOTA_BIN="$STUB_DIR/runquota"
if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c24")" = "RUNQUOTA_SOCKET=$CI_SOCK" ] &&
  [ "$(value_of "$TMP/c24/env" MCL_RUNQUOTA_CLIENT)" = "$STUB_DIR/runquota" ]; then
  pass "RUNQUOTA_BIN is the client when MCL_RUNQUOTA_BIN is not given"
else
  fail "RUNQUOTA_BIN: env='$(exported "$TMP/c24")' log='$(cat "$TMP/c24/log")'"
fi

# 27. A client path with a line break: it answers, but MCL_RUNQUOTA_CLIENT
#     would put a second line into $GITHUB_ENV.
nl_dir="$TMP/client"$'\n'"EVIL=1"
mkdir -p "$nl_dir"
cp "$STUB_DIR/runquota" "$nl_dir/runquota"
run_step "$SCRIPT" "$TMP/c27" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" MCL_RUNQUOTA_BIN="$nl_dir/runquota"
if [ "$status" = 0 ] && ! has_name "$TMP/c27/env" MCL_RUNQUOTA_CLIENT && ! has_name "$TMP/c27/env" EVIL; then
  pass "a client path with a line break is not exported"
else
  fail "newline client: env='$(exported "$TMP/c27")'"
fi
mutate "$TMP/mutant-nl.sh" "*\$'\\n'* | *\$'\\r'*) ANSWERED=false ;;" '*XXXX*) ANSWERED=false ;;'
run_step "$TMP/mutant-nl.sh" "$TMP/c27m" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" MCL_RUNQUOTA_BIN="$nl_dir/runquota"
if has_name "$TMP/c27m/env" EVIL; then
  pass "control: without the guard the line break injects a variable (case 27 is a real test)"
else
  fail "control: the mutant without the newline guard still passed case 27"
fi

# 28. A UTF-8 locale: `é` is one character there, two bytes in C. The group
#     must be the same byte-wise result.
run_step "$SCRIPT" "$TMP/c28" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
  LC_ALL=C.UTF-8 GITHUB_REPOSITORY="o/a b" GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=$'t\xc3\xa9st'
utf8_len="$(env -i LC_ALL=C.UTF-8 bash -c 'x=$'"'"'\xc3\xa9'"'"'; printf %s "${#x}"')"
if [ "$utf8_len" != 1 ]; then
  skip "C.UTF-8 is not a UTF-8 locale for bash here: case 28 not run"
elif [ "$(value_of "$TMP/c28/env" RUNQUOTA_SESSION)" = "ci/o/a_b/1.1/t__st" ]; then
  pass "under a UTF-8 locale the group is still sanitised byte-wise"
  mutate "$TMP/mutant-locale.sh" '  local LC_ALL=C' '  :'
  run_step "$TMP/mutant-locale.sh" "$TMP/c28m" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
    LC_ALL=C.UTF-8 GITHUB_REPOSITORY="o/a b" GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=$'t\xc3\xa9st'
  if [ "$(value_of "$TMP/c28m/env" RUNQUOTA_SESSION)" != "ci/o/a_b/1.1/t__st" ]; then
    pass "control: without the C locale the UTF-8 group differs (case 28 is a real test)"
  else
    fail "control: the mutant without the C locale still passed case 28"
  fi
else
  fail "UTF-8 locale: got '$(value_of "$TMP/c28/env" RUNQUOTA_SESSION)'"
fi

# 29. The matrix leg's suffix.
run_step "$SCRIPT" "$TMP/c29" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" "${JOB[@]}" \
  MCL_RUNQUOTA_SESSION_SUFFIX="3 x"
if [ "$(value_of "$TMP/c29/env" RUNQUOTA_SESSION)" = "$WANT_GROUP/3_x" ]; then
  pass "runquota-session-suffix is appended as /<suffix>, sanitised"
else
  fail "suffix: got '$(value_of "$TMP/c29/env" RUNQUOTA_SESSION)'"
fi

# 30. Leasing dev-exec steps. Each variant is input|runner|switch|want: the
#     input decides when it is set; left empty, leasing is on only on a
#     self-hosted runner with the switch true; anything else warns and turns
#     nothing on.
lease_input_ok=1
lease_input_seen=""
for variant in "|self-hosted|true|true" "|github-hosted|true|" "|self-hosted|false|" "|self-hosted||" \
  "||true|" "true|github-hosted||true" "false|self-hosted|true|" "true|self-hosted|false|true" \
  "yes|self-hosted|true|warn"; do
  input="${variant%%|*}"
  rest="${variant#*|}"
  runner_env="${rest%%|*}"
  rest="${rest#*|}"
  switch="${rest%%|*}"
  want="${rest#*|}"
  run_step "$SCRIPT" "$TMP/c30" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
    MCL_RUNQUOTA_LEASE_STEPS_INPUT="$input" MCL_RUNNER_ENVIRONMENT="$runner_env" \
    MCL_DEFAULT_LEASE_SELF_HOSTED="$switch"
  case "$want" in
  true) has_line "$TMP/c30/env" "MCL_RUNQUOTA_LEASE_STEPS=true" || lease_input_ok=0 ;;
  warn) { ! has_name "$TMP/c30/env" MCL_RUNQUOTA_LEASE_STEPS && grep -q '::warning::' "$TMP/c30/log"; } || lease_input_ok=0 ;;
  *) ! has_name "$TMP/c30/env" MCL_RUNQUOTA_LEASE_STEPS || lease_input_ok=0 ;;
  esac
  [ "$status" = 0 ] || lease_input_ok=0
  [ "$lease_input_ok" = 1 ] || { lease_input_seen="$variant"; break; }
done
if [ "$lease_input_ok" = 1 ]; then
  pass "leasing steps: off when the input is empty, unless self-hosted with the switch on; the input overrides; anything else warns"
else
  fail "lease-steps default ($lease_input_seen): env='$(exported "$TMP/c30")' log='$(cat "$TMP/c30/log")'"
fi

# 33. The shared socket refuses this account (no `.alive` marker for it), its
#     class socket does not.
rm -f "$CS_SOCK.alive"
: >"$CI_SOCK.alive"
run_step "$SCRIPT" "$TMP/c33" MCL_RUNQUOTA_HOST_SOCKETS="$CS_SOCK" PATH="$STUB_DIR:$PATH"
run_step "$SCRIPT" "$TMP/c33i" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
  MCL_RUNQUOTA_SOCKET_INPUT="$CS_SOCK"
if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c33")" = "RUNQUOTA_SOCKET=$CI_SOCK" ] &&
  has_line "$TMP/c33/out" "runquota-endpoint-source=host" && has_line "$TMP/c33/out" "runquota-endpoint-class=ci" &&
  [ "$(value_of "$TMP/c33/env" MCL_RUNQUOTA_CLIENT)" = "$STUB_DIR/runquota" ] &&
  [ "$(exported_socket "$TMP/c33i")" = "RUNQUOTA_SOCKET=$CI_SOCK" ]; then
  pass "only class-ci.sock answers this account: it is probed on its own and exported"
else
  fail "class socket alone: env='$(exported "$TMP/c33")' out='$(cat "$TMP/c33/out")' input env='$(exported_socket "$TMP/c33i")'"
fi
: >"$CS_SOCK.alive"

# 36. The step's env block in action.yml, read from the file.
if python3 -I - "$HERE/action.yml" "$SCRIPT" <<'PY' >"$TMP/c36.log" 2>&1
import re, sys
action, script = open(sys.argv[1]).read(), open(sys.argv[2]).read()
step = action.split("    - name: Export the host RunQuota endpoint\n", 1)[1]
step = step.split("\n    - name: ", 1)[0]
env_block = step.split("      env:\n", 1)[1].split("      run:", 1)[0]
env = dict(re.findall(r"^        ([A-Z_]+): (.*)$", env_block, re.M))
assert env.get("MCL_RUNNER_ENVIRONMENT") == "${{ runner.environment }}", env
assert env.get("MCL_DEFAULT_LEASE_SELF_HOSTED") == '"false"', env
for name in env:
    assert re.search(r"\$\{" + name + r"[:}-]", script), "the script never reads " + name
print("ok", sorted(env))
PY
then
  pass "action.yml maps MCL_RUNNER_ENVIRONMENT to runner.environment, ships the self-hosted switch off, and the script reads every MCL_* it is given"
else
  fail "action.yml env block: $(cat "$TMP/c36.log")"
fi
# The shipped default, as a job sees it: a self-hosted runner, the input left
# empty, the switch as action.yml sets it -> no step is leased.
shipped="$(sed -n 's/^        MCL_DEFAULT_LEASE_SELF_HOSTED: "\(.*\)"$/\1/p' "$HERE/action.yml")"
run_step "$SCRIPT" "$TMP/c36b" MCL_RUNQUOTA_HOST_SOCKETS="$TMP/none.sock" PATH="$STUB_DIR:$PATH" \
  MCL_RUNNER_ENVIRONMENT=self-hosted MCL_DEFAULT_LEASE_SELF_HOSTED="$shipped"
if [ "$shipped" = false ] && [ "$status" = 0 ] && ! has_name "$TMP/c36b/env" MCL_RUNQUOTA_LEASE_STEPS; then
  pass "the shipped default: a self-hosted runner's steps are not leased"
else
  fail "shipped default: switch='$shipped' env='$(exported "$TMP/c36b")'"
fi

# Real daemon, when the real binaries are here. The case binds a unix socket,
# which Linux and macOS both have; only Windows, where runquotad listens on a
# named pipe, lacks what it tests. A skip says which prerequisite is missing.
rq_cli="${MCL_TEST_RUNQUOTA_BIN:-$(command -v runquota || true)}"
rq_daemon="${MCL_TEST_RUNQUOTAD_BIN:-$(command -v runquotad || true)}"
real_gap=""
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN* | Windows_NT)
  real_gap="Windows: runquotad listens on a named pipe there, not on the unix socket these cases bind"
  ;;
*)
  if [ -z "$rq_cli" ] || [ ! -x "$rq_cli" ]; then
    real_gap="no runquota client: ${rq_cli:-not on PATH} (MCL_TEST_RUNQUOTA_BIN or PATH)"
  elif [ -z "$rq_daemon" ] || [ ! -x "$rq_daemon" ]; then
    real_gap="no runquotad: ${rq_daemon:-not on PATH} (MCL_TEST_RUNQUOTAD_BIN or PATH)"
  fi
  ;;
esac
if [ -z "$real_gap" ]; then
  real="$TMP/real"
  mkdir -m 700 "$real"
  # The suite owns this daemon and its directory, so both it and the client
  # use runquota's private endpoint scope (the invoking uid, 0700/0600). The
  # default host scope would apply the host's rendezvous policy instead: on a
  # host with a `runquota` system account it demands that account as the
  # owner and refuses this directory. run_step clears the environment, so the
  # scope is passed to each client call.
  RUNQUOTA_ENDPOINT_SCOPE=private "$rq_daemon" --socket "$real/runquotad.sock" --host-config "$real/host.toml" \
    --host-identity-file "$real/host-id" --estimate-db "$real/est.sqlite" --no-write-stats \
    --ambient-sample-interval-millis 0 --memory-pressure-source unavailable \
    --cpu-milli 2000 --memory-bytes 2147483648 >"$real/daemon.log" 2>&1 &
  daemon_pid="$!"
  for _ in $(seq 1 200); do
    grep -q "runquotad listening" "$real/daemon.log" 2>/dev/null && break
    sleep 0.05
  done
  run_step "$SCRIPT" "$TMP/c8" MCL_RUNQUOTA_HOST_SOCKETS="$real/runquotad.sock" MCL_RUNQUOTA_BIN="$rq_cli" \
    RUNQUOTA_ENDPOINT_SCOPE=private
  if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c8")" = "RUNQUOTA_SOCKET=$real/runquotad.sock" ]; then
    pass "real runquota client and daemon: the live socket is exported"
    c8_line="$(endpoint_line "$TMP/c8")"
    case "$c8_line" in *host_id=*) c8_printed=1 ;; *) c8_printed=0 ;; esac
    if [ "$c8_printed" = 0 ] && has_line "$TMP/c8/out" "runquota-host-id=" &&
      has_line "$TMP/c8/env" "REPRO_ANNOUNCE_RUNQUOTA_SESSION=1"; then
      pass "real daemon with capture off: no host_id printed, announcement exported"
    else
      fail "real daemon host id: line='$c8_line' out='$(cat "$TMP/c8/out")'"
    fi
  else
    fail "real daemon: status=$status env='$(exported_socket "$TMP/c8")' $(cat "$TMP/c8/log")"
  fi
  # The same socket after the daemon is killed hard: the file stays, nobody answers.
  kill -KILL "$daemon_pid" 2>/dev/null
  wait "$daemon_pid" 2>/dev/null
  daemon_pid=""
  run_step "$SCRIPT" "$TMP/c9" MCL_RUNQUOTA_HOST_SOCKETS="$real/runquotad.sock" MCL_RUNQUOTA_BIN="$rq_cli" \
    RUNQUOTA_ENDPOINT_SCOPE=private
  if [ -S "$real/runquotad.sock" ] && [ "$status" = 0 ] && [ -z "$(exported_socket "$TMP/c9")" ]; then
    pass "real runquota client: the socket a killed daemon left behind is not exported"
  else
    fail "real stale: socket-present=$([ -S "$real/runquotad.sock" ] && echo yes || echo no) status=$status env='$(exported_socket "$TMP/c9")'"
  fi

  # A real daemon serving the `ci` class: the step picks its socket, and a
  # lease taken with the exported environment lands in the job's group, in
  # class ci.
  realc="$TMP/rc"
  mkdir -m 700 "$realc"
  printf 'schema = "runquota.host-config.v1"\n[reservation.ci]\n' >"$realc/host.toml"
  RUNQUOTA_ENDPOINT_SCOPE=private "$rq_daemon" --socket "$realc/runquotad.sock" --host-config "$realc/host.toml" \
    --host-identity-file "$realc/host-id" --estimate-db "$realc/est.sqlite" --no-write-stats \
    --ambient-sample-interval-millis 0 --memory-pressure-source unavailable \
    --cpu-milli 2000 --memory-bytes 2147483648 >"$realc/daemon.log" 2>&1 &
  daemon_pid="$!"
  for _ in $(seq 1 200); do
    [ -S "$realc/class-ci.sock" ] && break
    sleep 0.05
  done
  run_step "$SCRIPT" "$TMP/c25" MCL_RUNQUOTA_HOST_SOCKETS="$realc/runquotad.sock" MCL_RUNQUOTA_BIN="$rq_cli" \
    RUNQUOTA_ENDPOINT_SCOPE=private "${JOB[@]}"
  if [ "$status" = 0 ] && [ "$(exported_socket "$TMP/c25")" = "RUNQUOTA_SOCKET=$realc/class-ci.sock" ] &&
    has_line "$TMP/c25/out" "runquota-endpoint-class=ci"; then
    pass "real daemon with a ci class: class-ci.sock is exported"
  else
    fail "real class socket: status=$status env='$(exported "$TMP/c25")' log='$(cat "$TMP/c25/log")' daemon='$(cat "$realc/daemon.log")'"
  fi
  # A lease held under the exported environment; the daemon's status is read
  # from inside the leased command.
  env -i PATH="$PATH" HOME="$TMP/c25" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_MEMORY_CAP=none \
    RUNQUOTA_SOCKET="$(value_of "$TMP/c25/env" RUNQUOTA_SOCKET)" \
    RUNQUOTA_SESSION="$(value_of "$TMP/c25/env" RUNQUOTA_SESSION)" \
    RUNQUOTA_SESSION_PRIORITY="$(value_of "$TMP/c25/env" RUNQUOTA_SESSION_PRIORITY)" \
    "$rq_cli" acquire --cpu 1000 --mem 64MiB -- "$rq_cli" status --json >"$TMP/c25/status.json" 2>"$TMP/c25/acquire.log"
  if python3 -I -c '
import json, sys
status = json.load(open(sys.argv[1]))
groups = [g for g in status.get("session_groups", []) if g.get("name") == sys.argv[2]]
assert groups and groups[0].get("class") == "ci", status.get("session_groups")
assert groups[0].get("priority") == "normal", groups[0]
' "$TMP/c25/status.json" "$WANT_GROUP" 2>"$TMP/c25/check.log"; then
    pass "real daemon: a lease under the exported environment is in the job's group, class ci, priority normal"
  else
    fail "real class lease: $(cat "$TMP/c25/acquire.log" "$TMP/c25/check.log")"
  fi

  # The export step never realises a client: with no client at hand it
  # answers by a connection and exports the pin file for dev-exec. A stub nix
  # that records its calls and fails stands first on PATH; it must not run.
  nix_stub="$TMP/nixstub"
  mkdir -p "$nix_stub"
  cat >"$nix_stub/nix" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$NIX_STUB_LOG"
case " $* " in
*" eval "*) printf 'github:o/r/0000000000000000000000000000000000000000' ;;
*" build "*)
  printf '%s\n' "$$" >"$NIX_STUB_LOG.pid"
  [ -z "${NIX_STUB_IGNORE_TERM:-}" ] || trap '' TERM
  exec sleep "${NIX_STUB_SLEEP:-600}"
  ;;
*) exit 97 ;;
esac
EOS
  chmod +x "$nix_stub/nix"
  for tool in bash mktemp dirname basename uname rm cksum python3 sleep; do
    [ -e "$nix_stub/$tool" ] || ln -s "$(command -v "$tool")" "$nix_stub/$tool"
  done
  # 31. A live daemon, no client: a connection is accepted, which is not an
  #     answer. Decision `hint`: RUNQUOTA_SOCKET is NOT exported; the class
  #     socket is the hint and the pin file is exported for dev-exec, which
  #     asks it with the client it realises. nix never runs.
  : >"$TMP/nix-export.log"
  run_step "$SCRIPT" "$TMP/c31" MCL_RUNQUOTA_HOST_SOCKETS="$realc/runquotad.sock" \
    MCL_RUNQUOTA_PIN_FILE="$HERE/../pins/default.nix" PATH="$nix_stub" NIX_STUB_LOG="$TMP/nix-export.log"
  pin_abs="$(cd "$HERE/../pins" && pwd)/default.nix"
  if [ "$status" = 0 ] && [ ! -s "$TMP/nix-export.log" ] &&
    [ -z "$(exported_socket "$TMP/c31")" ] && has_line "$TMP/c31/out" "runquota-endpoint-source=hint" &&
    [ "$(value_of "$TMP/c31/env" MCL_RUNQUOTA_ENDPOINT_HINT)" = "$realc/class-ci.sock" ] &&
    [ "$(value_of "$TMP/c31/env" MCL_RUNQUOTA_PIN_FILE)" = "$pin_abs" ] &&
    ! has_name "$TMP/c31/env" MCL_RUNQUOTA_CLIENT; then
    pass "no client at hand: a connection accepted is only a hint; RUNQUOTA_SOCKET not exported, the hint and pin file are, nix never runs"
  else
    fail "no-client answer: nix calls='$(cat "$TMP/nix-export.log")' env='$(exported "$TMP/c31")' log='$(cat "$TMP/c31/log")'"
  fi
  # 31b. A socket nothing listens on, no client: stale, nothing exported,
  #      nix never run.
  stale_sock="$TMP/stale-run/runquotad.sock"
  mkdir -p "$TMP/stale-run"
  make_socket_file "$stale_sock"
  run_step "$SCRIPT" "$TMP/c31b" MCL_RUNQUOTA_HOST_SOCKETS="$stale_sock" \
    MCL_RUNQUOTA_PIN_FILE="$HERE/../pins/default.nix" PATH="$nix_stub" NIX_STUB_LOG="$TMP/nix-export.log"
  if [ "$status" = 0 ] && [ ! -s "$TMP/nix-export.log" ] && has_line "$TMP/c31b/out" "runquota-endpoint-source=stale" &&
    ! has_name "$TMP/c31b/env" MCL_RUNQUOTA_PIN_FILE; then
    pass "no client at hand: a socket nothing listens on is stale; nothing exported, nix never runs"
  else
    fail "no-client stale: nix calls='$(cat "$TMP/nix-export.log")' env='$(exported "$TMP/c31b")'"
  fi
  # 37. With python3, a stale socket is known not to answer.
  if [ "$status" = 0 ] && ! has_name "$TMP/c31b/env" MCL_RUNQUOTA_UNPROBED &&
    grep -q "no daemon answers there" "$TMP/c31b/log"; then
    pass "a stale socket with python3 at hand: no daemon answers, nothing about not being able to tell"
  else
    fail "stale with a probe: env='$(exported "$TMP/c31b")' log='$(cat "$TMP/c31b/log")'"
  fi
  # 35. Neither python3 nor perl and no client: whether the daemon answers
  #     cannot be told, so nothing is exported (as before there was a
  #     connection test), and nix is not run.
  nox_bin="$TMP/noprobe"
  mkdir -p "$nox_bin"
  for tool in bash mktemp dirname basename uname rm cksum sleep; do
    ln -s "$(command -v "$tool")" "$nox_bin/$tool"
  done
  ln -s "$nix_stub/nix" "$nox_bin/nix"
  run_step "$SCRIPT" "$TMP/c35" MCL_RUNQUOTA_HOST_SOCKETS="$realc/runquotad.sock" \
    MCL_RUNQUOTA_PIN_FILE="$HERE/../pins/default.nix" PATH="$nox_bin" NIX_STUB_LOG="$TMP/nix-export.log"
  if [ "$status" = 0 ] && [ ! -s "$TMP/nix-export.log" ] && [ -z "$(exported_socket "$TMP/c35")" ] &&
    has_line "$TMP/c35/out" "runquota-endpoint-source=stale" &&
    has_line "$TMP/c35/env" "MCL_RUNQUOTA_UNPROBED=true" &&
    grep -q "whether a daemon answers cannot be told" "$TMP/c35/log" &&
    ! grep -q "no daemon answers there" "$TMP/c35/log"; then
    pass "no client, neither python3 nor perl: says it cannot tell, nothing exported, nix never runs"
  else
    fail "no probe: nix calls='$(cat "$TMP/nix-export.log")' env='$(exported "$TMP/c35")' log='$(cat "$TMP/c35/log")'"
  fi

  # 38. What the exported environment lets job code do. The job's code
  #     runs with what this step exports, so it may do anything the daemon
  #     allows its connection. The exported variables add no reach of their
  #     own: on a fleet host the rendezvous directory's group decides who
  #     connects. A daemon here with a `ci` class and a host file the job
  #     cannot write, as on a provisioned host (there it is a Nix store link
  #     under /etc, and `config set` refuses it outright). An agent holds a
  #     lease in its own group on the shared socket.
  #     a. A job that names the agent's group is refused on its class socket.
  #     b. `config set` cannot change the host file, and `config reload`
  #        leaves the budget as it was.
  #     c. CONTROL: the same `config set` on a writable file does change the
  #        budget, so b would fail if the job could write it.
  #     Owner checks between uids (another uid's group, lease or pool) need
  #     a second kernel uid and are covered by runquota's own suite:
  #     tests/integration/t_session_group_admission (update_refused_for_other_uid,
  #     a real second uid in a user namespace), t_lease_session_ownership,
  #     t_class_sockets and libs/runquota_daemon/tests/t_declared_pools_are_scoped_to_their_owner.
  conf="$TMP/rconf"
  mkdir -m 700 "$conf"
  mkdir "$conf/etc"
  printf 'schema = "runquota.host-config.v1"\n[machine]\ncpu_milli = 2000\nmemory_bytes = 2147483648\n[reservation.ci]\n' >"$conf/etc/host.toml"
  chmod 0444 "$conf/etc/host.toml"
  chmod 0555 "$conf/etc"
  RUNQUOTA_ENDPOINT_SCOPE=private "$rq_daemon" --socket "$conf/runquotad.sock" --host-config "$conf/etc/host.toml" \
    --host-identity-file "$conf/host-id" --estimate-db "$conf/est.sqlite" --no-write-stats \
    --ambient-sample-interval-millis 0 --memory-pressure-source unavailable >"$conf/daemon.log" 2>&1 &
  conf_pid="$!"
  for _ in $(seq 1 200); do
    [ -S "$conf/class-ci.sock" ] && break
    sleep 0.05
  done
  run_step "$SCRIPT" "$TMP/c38" MCL_RUNQUOTA_HOST_SOCKETS="$conf/runquotad.sock" MCL_RUNQUOTA_BIN="$rq_cli" \
    RUNQUOTA_ENDPOINT_SCOPE=private "${JOB[@]}"
  job_env() { # job_env CMD...: CMD with the job's exported environment
    env -i PATH="$PATH" HOME="$TMP/c38" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_MEMORY_CAP=none \
      RUNQUOTA_SOCKET="$(value_of "$TMP/c38/env" RUNQUOTA_SOCKET)" \
      RUNQUOTA_SESSION="$(value_of "$TMP/c38/env" RUNQUOTA_SESSION)" "$@"
  }
  budget_of() {
    job_env "$rq_cli" status --json 2>/dev/null | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["budget"]["cpu_milli"])' 2>/dev/null
  }
  env -i PATH="$PATH" HOME="$TMP/c38" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_MEMORY_CAP=none \
    RUNQUOTA_SOCKET="$conf/runquotad.sock" RUNQUOTA_SESSION=agent/w1 \
    "$rq_cli" acquire --cpu 500 --mem 64MiB -- sleep 30 >/dev/null 2>&1 &
  agent_pid="$!"
  for _ in $(seq 1 100); do
    job_env "$rq_cli" status --json 2>/dev/null | grep -q '"agent/w1"' && break
    sleep 0.05
  done
  # a.
  job_env RUNQUOTA_SESSION=agent/w1 "$rq_cli" acquire --cpu 500 --mem 64MiB -- true >"$TMP/c38/join.out" 2>&1
  join_status=$?
  if [ "$(value_of "$TMP/c38/env" RUNQUOTA_SOCKET)" = "$conf/class-ci.sock" ] && [ "$join_status" != 0 ] &&
    grep -q "has no class" "$TMP/c38/join.out"; then
    pass "job environment: the agent's group cannot be joined from the job's class socket"
  else
    fail "job joined the agent's group: status=$join_status env='$(exported "$TMP/c38")' out='$(cat "$TMP/c38/join.out")'"
  fi
  # b. Root (or a user namespace's root, as in the emulated macOS) writes a
  #    read-only file anyway, so b and its control need an account that
  #    cannot, as a runner's cannot.
  if [ -w "$conf/etc/host.toml" ]; then
    skip "case 38b and its control: this account can write a read-only host file (root)"
  else
  before="$(budget_of)"
  job_env "$rq_cli" config set machine.cpu_milli 999 --file "$conf/etc/host.toml" >"$TMP/c38/set.out" 2>&1
  set_status=$?
  job_env "$rq_cli" config reload >/dev/null 2>&1 || true
  after="$(budget_of)"
  if [ "$before" = 2000 ] && [ "$set_status" != 0 ] && [ "$after" = 2000 ]; then
    pass "job environment: config set cannot change a host file the job cannot write, and a reload changes nothing"
  else
    fail "job changed the host budget: before=$before set=$set_status after=$after out='$(cat "$TMP/c38/set.out")'"
  fi
  # c.
  chmod 0755 "$conf/etc"
  chmod 0644 "$conf/etc/host.toml"
  job_env "$rq_cli" config set machine.cpu_milli 999 --file "$conf/etc/host.toml" >/dev/null 2>&1
  if [ "$(budget_of)" = 999 ]; then
    pass "control: with a writable host file the same config set does change the budget (case 38b is a real test)"
  else
    fail "control: config set on a writable file did not change the budget: $(budget_of)"
  fi
  fi
  kill "$agent_pid" "$conf_pid" 2>/dev/null
  wait "$agent_pid" "$conf_pid" 2>/dev/null

  # 39. Every call to the daemon is bounded (MCL_RUNQUOTA_PROBE_TIMEOUT). A
  #     listener that accepts connections and never answers, as a wedged
  #     daemon does, with a 2 s bound:
  #     a. the host path with a client: not exported (stale), in seconds;
  #     b. RUNQUOTA_SOCKET already set to it, with a client: the step ends in
  #        seconds and leaves it alone;
  #     c. the host path with no client: only a hint (case 31's rule).
  silent="$TMP/silent-run/runquotad.sock"
  mkdir -p "$TMP/silent-run"
  python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen(16)
held = []
while True:
    held.append(s.accept()[0])
' "$silent" >/dev/null 2>&1 &
  silent_pid="$!"
  for _ in $(seq 1 100); do
    [ -S "$silent" ] && break
    sleep 0.05
  done
  started=$SECONDS
  run_step "$SCRIPT" "$TMP/c39a" MCL_RUNQUOTA_HOST_SOCKETS="$silent" MCL_RUNQUOTA_BIN="$rq_cli" \
    MCL_RUNQUOTA_PROBE_TIMEOUT=2 RUNQUOTA_ENDPOINT_SCOPE=private
  took_a=$((SECONDS - started)) status_a=$status
  started=$SECONDS
  run_step "$SCRIPT" "$TMP/c39b" RUNQUOTA_SOCKET="$silent" MCL_RUNQUOTA_BIN="$rq_cli" \
    MCL_RUNQUOTA_PROBE_TIMEOUT=2 RUNQUOTA_ENDPOINT_SCOPE=private
  took_b=$((SECONDS - started)) status_b=$status
  run_step "$SCRIPT" "$TMP/c39c" MCL_RUNQUOTA_HOST_SOCKETS="$silent" \
    MCL_RUNQUOTA_PIN_FILE="$HERE/../pins/default.nix" MCL_RUNQUOTA_PROBE_TIMEOUT=2 PATH="$nix_stub"
  status_c=$status
  if [ "$status_a" = 0 ] && [ "$took_a" -le 12 ] && [ -z "$(exported_socket "$TMP/c39a")" ] &&
    has_line "$TMP/c39a/out" "runquota-endpoint-source=stale" &&
    [ "$status_b" = 0 ] && [ "$took_b" -le 12 ] && [ -z "$(exported_socket "$TMP/c39b")" ] &&
    [ "$status_c" = 0 ] && has_line "$TMP/c39c/out" "runquota-endpoint-source=hint" &&
    [ -z "$(exported_socket "$TMP/c39c")" ]; then
    pass "a daemon that accepts and never answers: every probe ends within its bound (${took_a}s, ${took_b}s), nothing exported"
  else
    fail "silent daemon: a=$status_a/${took_a}s '$(cat "$TMP/c39a/log")' b=$status_b/${took_b}s c=$status_c env_c='$(exported "$TMP/c39c")'"
  fi
  kill "$silent_pid" 2>/dev/null
  wait "$silent_pid" 2>/dev/null

  # runquota-pin-client.sh, the pin route dev-exec runs at the first leased
  # step. Its control flow with the stub nix:
  # 32. a build that does not finish within the bound is abandoned;
  : >"$TMP/nix-hang.log"
  started=$SECONDS
  status=0
  env -i PATH="$nix_stub" HOME="$TMP" NIX_STUB_LOG="$TMP/nix-hang.log" MCL_RUNQUOTA_PIN_TIMEOUT=2 \
    bash "$PIN_CLIENT" "$HERE/../pins/default.nix" >"$TMP/c32.out" 2>"$TMP/c32.err" || status=$?
  took=$((SECONDS - started))
  if [ "$status" = 1 ] && [ "$took" -lt 30 ] && grep -q ' build ' "$TMP/nix-hang.log" &&
    grep -q 'did not finish within 2s' "$TMP/c32.err" && [ ! -s "$TMP/c32.out" ]; then
    pass "pin client: a build that does not finish within the bound is abandoned (${took}s)"
  else
    fail "pin client timeout: status=$status took=${took}s calls='$(cat "$TMP/nix-hang.log")' err='$(cat "$TMP/c32.err")'"
  fi
  # 34. one that ignores SIGTERM is killed after the grace period (the stub
  #     would sleep 30 s).
  : >"$TMP/nix-deaf.log"
  started=$SECONDS
  status=0
  env -i PATH="$nix_stub" HOME="$TMP" NIX_STUB_LOG="$TMP/nix-deaf.log" MCL_RUNQUOTA_PIN_TIMEOUT=2 \
    NIX_STUB_IGNORE_TERM=1 NIX_STUB_SLEEP=30 \
    bash "$PIN_CLIENT" "$HERE/../pins/default.nix" >"$TMP/c34.out" 2>"$TMP/c34.err" || status=$?
  took=$((SECONDS - started))
  deaf_pid="$(cat "$TMP/nix-deaf.log.pid" 2>/dev/null)"
  if [ "$status" = 1 ] && [ "$took" -lt 15 ] && [ -n "$deaf_pid" ] && ! kill -0 "$deaf_pid" 2>/dev/null; then
    pass "pin client: a build that ignores SIGTERM is killed after the grace period (${took}s)"
  else
    fail "pin client deaf build: status=$status took=${took}s pid=$deaf_pid err='$(cat "$TMP/c34.err")'"
  fi
  # 26. The real route, on an empty HOME (a cold Nix fetch cache, as on a
  #     fresh runner) and its shipped 300 s bound: the pinned client, kept by
  #     a GC root in RUNNER_TEMP.
  if command -v nix >/dev/null 2>&1; then
    pin_bin="$TMP/pinbin"
    mkdir -p "$pin_bin" "$TMP/c26-home" "$TMP/c26-runner-temp"
    for tool in nix bash mktemp dirname rm sleep; do
      ln -s "$(command -v "$tool")" "$pin_bin/$tool"
    done
    status=0
    started=$SECONDS
    env -i PATH="$pin_bin" HOME="$TMP/c26-home" RUNNER_TEMP="$TMP/c26-runner-temp" \
      bash "$PIN_CLIENT" "$HERE/../pins/default.nix" >"$TMP/c26.out" 2>"$TMP/c26.err" || status=$?
    took=$((SECONDS - started))
    pinned="$(cat "$TMP/c26.out")"
    case "$pinned" in /nix/store/*-runquota-*/bin/runquota) pin_shape=1 ;; *) pin_shape=0 ;; esac
    if [ "$status" = 0 ] && [ "$pin_shape" = 1 ] && [ -x "$pinned" ] &&
      [ "$(readlink "$TMP/c26-runner-temp/mcl-runquota-client")/bin/runquota" = "$pinned" ]; then
      pass "pin client: the pinned runquota client is realised on a cold cache in ${took}s, kept by a GC root ($pinned)"
    else
      fail "pin client: status=$status took=${took}s out='$pinned' err='$(cat "$TMP/c26.err")'"
    fi
  else
    skip "nix is not on PATH: the real pin route was not run"
  fi
  kill "$daemon_pid" 2>/dev/null
  wait "$daemon_pid" 2>/dev/null
  daemon_pid=""
else
  skip "cases against a real daemon not run: $real_gap"
fi

echo
if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s), $skips skipped"
  exit 1
fi
echo "all cases passed ($skips skipped)"

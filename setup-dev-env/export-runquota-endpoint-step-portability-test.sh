#!/usr/bin/env bash
#
# export-runquota-endpoint-step-portability-test.sh — the contract suite of
# export-runquota-endpoint.sh (export-runquota-endpoint-step-test.sh) on an
# OS that is not Linux.
#
# WHAT IS BEING GUARDED
# ---------------------
# The suite starts a real `runquotad` for its real-daemon case. Two things in
# it were Linux-only although the mechanism they test is not:
#   * the real-daemon case ran only when `uname -s` said Linux, so on macOS,
#     with both binaries on PATH, it was reported SKIPPED "not available (or
#     not Linux)" and never ran, although the unix socket and the client it
#     exercises are POSIX and pass there;
#   * the EXIT trap stopped the daemon only when `/proc/<pid>/cmdline` named the
#     suite's directory. macOS has no `/proc`, so a run that ended before the
#     case's own `kill -KILL` (a cancelled job) left the daemon running.
# A case is skipped only when the OS lacks what it tests (Windows, where
# runquotad listens on a named pipe), and a skip names the prerequisite that
# is missing.
#
# THE EMULATED OS. On Linux the suite runs in a user and mount namespace
# (`unshare -Urm`) whose `/proc` is an empty tmpfs, with `uname -s` answering
# Darwin. macOS still has a working `ps` (BSD ps asks the kernel through
# sysctl), and procps `ps` cannot work without `/proc`, so `ps` is a stub that
# answers `ps [-ww] -o command= -p <pid>` from the real `/proc`, bind-mounted
# out of sight before the mask. That stub is the one fake, justified because
# it stands in for the OS's own process listing, which is not under test. The
# `runquota` and `runquotad` the suite starts are the real binaries, given the
# real `/proc` back in a nested mount namespace: the Nim runtime reads
# `/proc/self/exe`, where on macOS it uses the OS's own call.
#
# Cases:
#   0. The emulation holds: no /proc/self, uname is Darwin, the stub ps names a
#      live process.
#   1. On "Darwin" with both binaries, the real-daemon cases run and pass, and
#      nothing is skipped.
#   2. Cancelled (SIGTERM) while its real daemon runs, the suite stops it.
#   3. A runquotad that is not there: the case is skipped, and the skip names
#      runquotad and where it was looked for.
#   4. Windows (`uname -s` MINGW64_NT-…): skipped, naming the named pipe.
# Cases 0-2 need the real binaries and unprivileged user namespaces on Linux;
# where either is missing they are reported SKIPPED with that reason. Cases 3
# and 4 need neither and always run.
#
# Falsifying mutations: restoring the `uname -s = Linux` clause fails case 1
# ("1 skipped"); restoring the `/proc/$daemon_pid/cmdline` test fails case 2
# ("left running").
#
# Run:  bash setup-dev-env/export-runquota-endpoint-step-portability-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="${HERE}/export-runquota-endpoint-step-test.sh"
TMP="$(mktemp -d)"

# leftovers <needle>: PIDs of processes whose command line contains <needle>,
# other than this shell and the `ps` asked. Run outside any emulation, so `ps`
# is the OS's own.
leftovers() {
  local pid command
  ps -ww -axo pid=,command= | while read -r pid command; do
    [ "$pid" = "$$" ] && continue
    case "$command" in
    "ps -ww -axo"*) continue ;;
    *"$1"*) echo "$pid" ;;
    esac
  done
}
cleanup() {
  # A suite that did not stop its daemon leaves it here; stop every process
  # naming this test's directory, which only processes started under it do.
  local pid
  for pid in $(leftovers "$TMP/"); do kill -KILL "$pid" 2>/dev/null || true; done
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

rq_cli="${MCL_TEST_RUNQUOTA_BIN:-$(command -v runquota || true)}"
rq_daemon="${MCL_TEST_RUNQUOTAD_BIN:-$(command -v runquotad || true)}"

# Why cases 0-2 cannot run here, or empty when they can.
emulation_gap=""
if [ "$(uname -s)" != Linux ]; then
  emulation_gap="the OS emulation needs Linux namespaces (on $(uname -s) run export-runquota-endpoint-step-test.sh itself)"
elif [ -z "$rq_cli" ] || [ ! -x "$rq_cli" ]; then
  emulation_gap="no runquota client (${rq_cli:-not on PATH})"
elif [ -z "$rq_daemon" ] || [ ! -x "$rq_daemon" ]; then
  emulation_gap="no runquotad (${rq_daemon:-not on PATH})"
elif ! unshare -Urm true 2>/dev/null; then
  emulation_gap="unshare -Urm failed: unprivileged user namespaces are unavailable"
fi

# The emulation's PATH overlay (stub ps and uname, wrapped binaries) and the
# real /proc's mount point inside it.
emu="$TMP/emu-bin"
realproc="$TMP/realproc"
mkdir -p "$emu" "$realproc"

if [ -z "$emulation_gap" ]; then
  unshare_bin="$(command -v unshare)"
  # The util-linux `mount` beside `unshare`, not a setuid wrapper earlier on
  # PATH (NixOS's /run/wrappers/bin/mount): the wrapper reads /proc/self/exe,
  # so it cannot run once /proc is hidden.
  mount_bin="$(dirname "$(readlink -f "$unshare_bin")")/mount"
  [ -x "$mount_bin" ] || mount_bin="$(command -v mount)"
  cat >"$emu/ps" <<EOF
#!/usr/bin/env bash
pid=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
  -p) pid="\$2"; shift 2 ;;
  -ww | -o | command=) shift ;;
  -o*) shift ;;
  *) echo "stub ps: unsupported argument \$1" >&2; exit 2 ;;
  esac
done
[ -n "\$pid" ] && [ -r "$realproc/\$pid/cmdline" ] || exit 1
tr '\0' ' ' <"$realproc/\$pid/cmdline"
echo
EOF
  printf '#!/usr/bin/env bash\necho Darwin\n' >"$emu/uname"
  # real_proc_wrapper <out> <binary>: <binary> with the real /proc back. With
  # CANCEL_PIDFILE set, it also sends SIGTERM to the PID in that file once the
  # --socket it was given exists (the first time only).
  real_proc_wrapper() {
    cat >"$1" <<EOF
#!/usr/bin/env bash
sock=""
prev=""
for a in "\$@"; do [ "\$prev" = --socket ] && sock="\$a"; prev="\$a"; done
if [ -n "\$sock" ] && [ -n "\${CANCEL_PIDFILE:-}" ] && [ -f "\$CANCEL_PIDFILE" ]; then
  target="\$(cat "\$CANCEL_PIDFILE")"
  rm -f "\$CANCEL_PIDFILE"
  (
    for _ in \$(seq 1 400); do [ -S "\$sock" ] && break; sleep 0.05; done
    # Record that the daemon was up when the suite was cancelled: a
    # cancellation before it started would leave nothing to stop and pass for
    # the wrong reason.
    [ -S "\$sock" ] && : >"\$CANCEL_PIDFILE.daemon-up"
    kill -TERM "\$target" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
fi
exec "$unshare_bin" -m --propagation private -- bash -c '"$mount_bin" --rbind "\$0" /proc && exec "\$@"' \\
  "$realproc" "$2" "\$@"
EOF
    chmod +x "$1"
  }
  real_proc_wrapper "$emu/runquotad-wrapped" "$rq_daemon"
  real_proc_wrapper "$emu/runquota-wrapped" "$rq_cli"
  # Nix, for the suite's pin-route case (26), gets the same treatment. Like
  # the RunQuota binaries, `nix` locates itself through /proc/self/exe on
  # Linux, where on macOS it uses the OS's own call. So the emulation hides
  # /proc from the scripts under test, not from the real tools they run.
  nix_bin="$(command -v nix || true)"
  [ -z "$nix_bin" ] || real_proc_wrapper "$emu/nix" "$nix_bin"
  chmod +x "$emu/ps" "$emu/uname"
fi

# as_macos <dir> <command...>: <command> in the emulated OS, with TMPDIR <dir>
# and the wrapped real binaries; leaves $status and <dir>.out. With
# CANCEL_PIDFILE in the environment, the command's PID is written there.
as_macos() {
  local dir="$1" pid
  shift
  mkdir -p "$dir"
  status=0
  # `unshare` execs bash, which execs the command: one PID throughout.
  env TMPDIR="$dir" PATH="$emu:$PATH" MCL_TEST_RUNQUOTA_BIN="$emu/runquota-wrapped" \
    MCL_TEST_RUNQUOTAD_BIN="$emu/runquotad-wrapped" \
    unshare -Urm -- bash -c 'mount --rbind /proc "$0" && mount -t tmpfs none /proc && exec "$@"' \
    "$realproc" "$@" >"$dir.out" 2>&1 &
  pid="$!"
  if [ -n "${CANCEL_PIDFILE:-}" ]; then echo "$pid" >"$CANCEL_PIDFILE"; fi
  wait "$pid" || status=$?
}

# nothing_left <dir>: true when no process names <dir>/ (a moment allowed for
# a stray to exit).
nothing_left() {
  for _ in $(seq 1 20); do
    [ -z "$(leftovers "$1/")" ] && return 0
    sleep 0.1
  done
  return 1
}

if [ -n "$emulation_gap" ]; then
  skip "cases 0-2 (the suite on an emulated macOS): $emulation_gap"
else
  # 0. The emulation is what it claims to be.
  as_macos "$TMP/c0" bash -c '
    [ ! -e /proc/self ] || { echo "/proc is visible"; exit 1; }
    [ "$(uname -s)" = Darwin ] || { echo "uname is not Darwin"; exit 1; }
    sleep 30 & p=$!
    case "$(ps -ww -o command= -p "$p")" in "sleep 30"*) ;; *) echo "stub ps does not name a live process"; exit 1 ;; esac
    kill "$p"
    ps -o command= -p 999999999 && { echo "stub ps names a process that does not exist"; exit 1; }
    exit 0'
  if [ "$status" = 0 ]; then
    pass "emulated macOS: no /proc, uname Darwin, ps names live processes"
  else
    fail "the emulated OS is not what this test needs: $(cat "$TMP/c0.out")"
  fi

  # 1. The real-daemon cases run on "Darwin", and pass.
  as_macos "$TMP/c1" bash "$SUITE"
  if [ "$status" = 0 ] && grep -q '^ok   real runquota client and daemon: the live socket is exported$' "$TMP/c1.out" &&
    grep -q '^ok   real runquota client: the socket a killed daemon left behind is not exported$' "$TMP/c1.out" &&
    { grep -q '^all cases passed (0 skipped)$' "$TMP/c1.out" ||
      { grep -q '^all cases passed (1 skipped)$' "$TMP/c1.out" &&
        [ "$(grep -c '^SKIP' "$TMP/c1.out")" = 1 ] &&
        grep -q '^SKIP case 38b and its control: this account can write a read-only host file (root)$' "$TMP/c1.out"; }; }; then
    # The one skip allowed: case 38b, which the emulation's namespace root
    # cannot run (it writes a read-only file anyway).
    pass "emulated macOS: the real-daemon cases run and pass, nothing skipped but case 38b (namespace root)"
  else
    fail "emulated macOS: status=$status $(grep -E '^(SKIP|FAIL|all cases|[0-9]+ failure)' "$TMP/c1.out")"
  fi
  nothing_left "$TMP/c1" || fail "emulated macOS: the suite, run to the end, left a process behind"

  # 2. Cancelled while its real daemon runs.
  CANCEL_PIDFILE="$TMP/c2.cancel" as_macos "$TMP/c2" bash "$SUITE"
  if [ -f "$TMP/c2.cancel" ]; then
    fail "cancelled: the suite never started its real daemon: $(tail -5 "$TMP/c2.out")"
  elif [ ! -f "$TMP/c2.cancel.daemon-up" ]; then
    fail "cancelled: the suite was cancelled before its real daemon's socket existed: $(tail -5 "$TMP/c2.out")"
  elif [ "$status" != 143 ]; then
    fail "cancelled: the suite was not ended by the SIGTERM (status $status)"
  elif nothing_left "$TMP/c2"; then
    pass "emulated macOS, cancelled while the real daemon runs: the daemon is stopped"
  else
    fail "emulated macOS, cancelled: the suite's runquotad was left running: $(leftovers "$TMP/c2/" | tr '\n' ' ')"
  fi
fi

# 3. A runquotad that is not there: skipped, naming it. A client that exists
#    is given, so the daemon is the one missing prerequisite.
printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/fake-runquota"
chmod +x "$TMP/fake-runquota"
mkdir -p "$TMP/c3"
status=0
env TMPDIR="$TMP/c3" MCL_TEST_RUNQUOTA_BIN="$TMP/fake-runquota" MCL_TEST_RUNQUOTAD_BIN="$TMP/no-such-runquotad" \
  bash "$SUITE" >"$TMP/c3.out" 2>&1 || status=$?
skip_line="$(grep '^SKIP ' "$TMP/c3.out")"
case "$skip_line" in
*"runquotad"*"$TMP/no-such-runquotad"*)
  case "$skip_line" in
  *Linux*) fail "a missing runquotad: the skip still blames the OS: $skip_line" ;;
  *)
    if [ "$status" = 0 ] && grep -q '^all cases passed (1 skipped)$' "$TMP/c3.out"; then
      pass "a missing runquotad: skipped, naming runquotad and where it was looked for"
    else
      fail "a missing runquotad: status=$status $(tail -1 "$TMP/c3.out")"
    fi
    ;;
  esac
  ;;
*) fail "a missing runquotad: the skip does not name it: '${skip_line}'" ;;
esac

# 4. Windows: runquotad listens on a named pipe, so the unix-socket cases are
#    skipped there, and the skip says so.
mkdir -p "$TMP/winbin" "$TMP/c4"
printf '#!/usr/bin/env bash\necho MINGW64_NT-10.0-26100\n' >"$TMP/winbin/uname"
chmod +x "$TMP/winbin/uname"
status=0
env TMPDIR="$TMP/c4" PATH="$TMP/winbin:$PATH" MCL_TEST_RUNQUOTA_BIN="$TMP/fake-runquota" \
  MCL_TEST_RUNQUOTAD_BIN="$TMP/fake-runquota" bash "$SUITE" >"$TMP/c4.out" 2>&1 || status=$?
skip_line="$(grep '^SKIP ' "$TMP/c4.out")"
case "$skip_line" in
*"named pipe"*)
  if [ "$status" = 0 ]; then
    pass "Windows: skipped, naming the named pipe"
  else
    fail "Windows: status=$status $(tail -1 "$TMP/c4.out")"
  fi
  ;;
*) fail "Windows: the skip does not give the reason: '${skip_line}'" ;;
esac

echo
if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s), $skips skipped"
  exit 1
fi
echo "all cases passed ($skips skipped)"

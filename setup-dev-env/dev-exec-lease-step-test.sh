#!/usr/bin/env bash
#
# dev-exec-lease-step-test.sh — contract suite for the RunQuota CI lease that
# dev-exec takes for each step when a workflow opts in (dev-exec-lease.sh,
# installed by the two POSIX "Install dev-exec wrapper" steps of action.yml).
#
# WHAT IS BEING GUARDED
# ---------------------
# Opted in, a CI step's command must hold a lease on the host's RunQuota
# daemon while it runs, in the job's session group and, where the host serves
# one, the `ci` reservation class. RunQuota must never fail the step: where no
# lease can be had the command still runs, unleased and saying so. Not opted
# in, nothing changes. Each case drives the real chain: the shipped export
# step (export-runquota-endpoint.sh) against a real private `runquotad`
# serving a `ci` class, then the wrapper the action's own install step
# generates, then the real `runquota jobserver`, then a real `make` recipe
# that reads the daemon's state from inside the lease.
#
# Cases:
#   0. not opted in -> the command runs directly: no lease, no notice
#  0a. the self-hosted default switch (MCL_DEFAULT_LEASE_SELF_HOSTED): on ->
#      a self-hosted runner with the input left empty is leased, a
#      GitHub-hosted one is not, and the input false or RUNQUOTA_CI_LEASE=0
#      opts out; off (the shipped default) -> a self-hosted runner is not
#      leased
#   1. nix flavor, RUNQUOTA_CI_LEASE=1: `dev-exec make probe` holds a lease
#      with stats key ci/<repo>/<workflow>/<job>/make probe <argv crc>, in
#      group ci/<owner>/<repo>/<run>.<attempt>/<job>, class ci, width up to
#      the host's CPUs, and make receives the jobserver (MAKEFLAGS)
#   2. reprobuild flavor, opted in through the `runquota-lease-steps` input:
#      the same through `repro exec`
#   3. the command's exit status passes through the lease
#   4. no daemon when setup-dev-env ran -> unleased, with a one-line notice
#   5. RUNQUOTA_CI_LEASE=0 wins over the input -> unleased, silently
#   6. the daemon refuses the client at the step's time -> the jobserver warns
#      and the command runs unleased
#   7. a `repro` command is never wrapped (Reprobuild leases its own actions)
#   8. a 2 GiB budget that cannot hold the full width range -> leased at the
#      widest width whose 512 MiB slots it holds (the daemon fits the range);
#      a budget below one slot's memory -> unleased with a notice, exit status
#      kept
#   9. the memory cap: a step that passes the memory free when its lease was
#      granted is reported and NOT killed (the cap is advisory); needs a
#      delegated cgroup v2 subtree with the memory controller, SKIPPED (with
#      the reason) without one
#   M1. MUTANT: the nix wrapper running the command directly must FAIL case 1
#   M2. MUTANT: the helper without RUNQUOTA_MEMORY_CAP=advisory must FAIL
#       case 9 (the step is stopped)
#  10. cancelled while its lease is queued (TERM to dev-exec while the only
#      slot is held) -> the command never runs, and dev-exec dies by SIGTERM
#  10b. a lease that does not come within MCL_RUNQUOTA_LEASE_WAIT -> the
#      command runs once, unleased, with a notice and its own exit status
#  M5. MUTANT: a watchdog that never claims the step must FAIL case 10b
#  11. the leased command's SIGINT and SIGQUIT are not ignored, and an INT
#      sent to the step's process group reaches the command's handler
#  12. standard input reaches the leased command (`echo hello | dev-exec cat`)
#  13. RUNQUOTA_STRICT=1 and no lease -> the step fails (status 1) and the
#      command does not run
#  14. the lease helper cannot be re-entered (exec fails) -> the real cause is
#      reported, not "no lease", and the command still runs
#  15. no temporary directory can be made for the marker -> the command runs
#      unleased, with a notice
#  4b. no daemon: the notice is printed once per job (RUNNER_TEMP), not for
#      every step
#  16. a signal that lands after the traps are set and before the attempt
#      (a test copy of the helper, with a seam the shipped one does not have,
#      delivers it there) -> the command never runs and dev-exec dies by it
#  17. no client at hand (only the pin file, as the export step leaves it
#      when nothing but a connection answered): a job that leases nothing
#      never runs the pin route; a job with two leased steps runs it once and
#      both steps hold a lease
#  17d. the export step's hint (a socket it could only connect to): the first
#      leased step asks it with the realised client and leases there
#  17e. a hint that accepts and never answers -> unleased, with a notice,
#      within the probe's bound
#  18b. after a fetch cancelled by a signal, the job's next leased step runs
#      unleased without fetching again
#  22. `dev-exec-lease --mcl-lease-started PATH CMD` without dev-exec's own
#      marker creates nothing and runs nothing
#  17c. the step that realises the client prints the daemon's host id once;
#       the job's later steps do not
#  18. a TERM, INT or QUIT while the client is being realised ends the pin
#      route with the step: dev-exec (started with default dispositions) dies
#      by that signal within the pin client's grace, no `nix build` remains,
#      and no answer is cached
#  19. two first steps of one job started together realise the client once
#      (a lock directory in RUNNER_TEMP), and both hold a lease
#  20. no client and nothing to probe with -> the notice says it could not
#      tell whether a daemon answers, not that none answered
#  21. a lock left by a step that was killed outright (its pid gone) does not
#      block the next step: it is removed, and that step realises the client;
#      a lock whose holder is alive is waited for at most the pin bound, then
#      the step runs unleased, with a notice; a recorded pid that now names
#      another process (a different start time) is stale too (21c); a
#      holder and a waiter whose TZ and locale differ still agree that the
#      holder is alive: one realisation (21d)
#   M4. MUTANT: run_leased without its check of a signal already caught (and
#       without the forward right after it starts the jobserver) must FAIL
#       case 16
#
# STAND-INS, AND WHY. `nix` and `repro` are replaced by stubs that implement
# only `nix develop ... --command CMD...` and `repro exec ROOT -- CMD...` by
# running CMD. What is tested is the generated wrapper, the lease helper, the
# jobserver and the daemon; a real `nix develop` needs a flake evaluation and
# a real `repro exec` a provisioned project, neither of which bears on where
# the lease is taken. Both are exercised for real elsewhere
# (test-nix-profile-lifetime.py, test-repro-wrapper-cwd.py), and that the real
# `repro exec` passes MCL_RUNQUOTA_CLIENT and RUNQUOTA_SOCKET through to its
# child was measured by hand against the pinned repro. In case 7 a script
# named `repro` stands for the program the helper must not wrap; it is the
# command under the wrapper, not a stand-in for anything under test.
# Everything RunQuota-side is real: `runquotad`, `runquota jobserver`, the
# memory cap, and the `runquota` reads made from inside the recipe. The
# memory cap is left at the launcher's real default (no RUNQUOTA_MEMORY_CAP
# in the environment). Cgroup placement is off (RUNQUOTA_CGROUP_ROOT=off)
# except in case 9, which places trees in a cgroup root of its own: a test
# must not place trees in the user's real `runquota.slice`, which every
# RunQuota launcher the user runs shares.
#
# Needs bash, python3, make, and the real `runquota` and `runquotad`
# (MCL_TEST_RUNQUOTA_BIN / MCL_TEST_RUNQUOTAD_BIN, default the ones on PATH).
# Without them every case is reported SKIPPED, never as a pass. Linux only for
# now: the daemon fixture's flags are Linux's.
# Run:  bash setup-dev-env/dev-exec-lease-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXPORT="${HERE}/export-runquota-endpoint.sh"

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
if [ -z "$rq_cli" ] || [ -z "$rq_daemon" ] || [ "$(uname -s)" != Linux ] ||
  ! command -v python3 >/dev/null || ! command -v make >/dev/null; then
  skip "real runquota/runquotad, python3 or make not available (or not Linux): no case run"
  echo
  echo "all cases passed ($skips skipped)"
  exit 0
fi

# A short directory: the daemon's class socket path must fit in sun_path.
TMP="$(mktemp -d /tmp/mcl-devexec.XXXXXX)"
daemon_pids=()
CG_ROOT=""
cleanup() {
  # Stop only the daemons started here, only while each PID still names a
  # process under this suite's directory; never by name.
  local pid
  for pid in ${daemon_pids[@]+"${daemon_pids[@]}"}; do
    if [ -r "/proc/$pid/cmdline" ] && tr '\0' ' ' <"/proc/$pid/cmdline" | grep -qF -- "$TMP/"; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  # The test's own cgroup root: empty cgroups only, deepest first (rmdir
  # refuses a populated one, so nothing is killed).
  if [ -n "$CG_ROOT" ] && [ -d "$CG_ROOT" ]; then
    find "$CG_ROOT" -depth -type d -exec rmdir {} \; 2>/dev/null || true
  fi
  rm -rf "${TMP:?}"
}
trap cleanup EXIT

# start_daemon DIR MEMORY_BYTES [CPU_MILLI]: a private daemon serving class ci
# in DIR, with learning on (the memory cap is computed from what it learns) and
# capture on, so that it reports a host id.
start_daemon() {
  local dir="$1"
  mkdir -m 700 "$dir"
  printf 'schema = "runquota.host-config.v1"\n[reservation.ci]\n' >"$dir/host.toml"
  # A test-owned daemon is a private endpoint (RUNQUOTA_ENDPOINT_SCOPE): on a
  # host with a RunQuota service the daemon and its clients otherwise refuse a
  # rendezvous the service does not own.
  RUNQUOTA_ENDPOINT_SCOPE=private "$rq_daemon" --socket "$dir/runquotad.sock" \
    --host-config "$dir/host.toml" --host-identity-file "$dir/host-id" \
    --estimate-db "$dir/est.sqlite" --observation-db "$dir/obs.sqlite" \
    --ambient-sample-interval-millis 0 --memory-pressure-source unavailable \
    --cpu-pressure-file "$dir/cpu-pressure" \
    --measurement capture=on \
    --cpu-milli "${3:-64000}" --memory-bytes "$2" >"$dir/daemon.log" 2>&1 &
  daemon_pids+=("$!")
  local _
  # Ready means serving class ci AND knowing its host id. runquotad listens
  # before it opens the observation store, and until then `status` answers
  # "host_id": null, so a step started at the first socket races the store.
  for _ in $(seq 1 200); do
    [ -S "$dir/class-ci.sock" ] && grep -q "^runquota observation store .*: host host-" "$dir/daemon.log" 2>/dev/null &&
      return 0
    sleep 0.05
  done
  fail "the private daemon in $dir did not serve class ci with a host id: $(cat "$dir/daemon.log")"
  exit 1
}

# silent_listener PATH: something that accepts connections on PATH and never
# answers (a wedged daemon), stopped by cleanup like the daemons.
silent_listener() {
  python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen(16)
held = []
while True:
    held.append(s.accept()[0])
' "$1" >/dev/null 2>&1 &
  daemon_pids+=("$!")
  local _
  for _ in $(seq 1 100); do
    [ -S "$1" ] && return 0
    sleep 0.05
  done
  fail "the silent listener at $1 did not start"
  exit 1
}

run_dir="$TMP/rq"
start_daemon "$run_dir" $((16 << 30))
SOCK="$run_dir/runquotad.sock"
CI_SOCK="$run_dir/class-ci.sock"

REPO_ENV=(GITHUB_REPOSITORY=metacraft-labs/codetracer GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=3
  GITHUB_JOB=build-linux "GITHUB_WORKFLOW=CI tests")
GROUP="ci/metacraft-labs/codetracer/4242.3/build-linux"
CPUS="$(getconf _NPROCESSORS_ONLN)"
# key_for ARGV...: the stats key dev-exec-lease gives this command.
key_for() {
  local crc rest first=""
  read -r crc rest <<EOF_CRC
$(printf '%s\0' "$@" | cksum)
EOF_CRC
  [ "$#" -lt 2 ] || case "$2" in -*) ;; *) first=" $2" ;; esac
  printf 'ci/codetracer/CI_tests/build-linux/%s%s %08x' "${1##*/}" "$first" "$crc"
}
KEY="$(key_for make probe)"

# ---- The export step, for real ---------------------------------------------
# export_env DIR SOCKETS [VAR=value ...]: run the shipped export step; DIR/env
# is its $GITHUB_ENV.
export_env() {
  local dir="$1" sockets="$2"
  shift 2
  mkdir -p "$dir"
  : >"$dir/env"
  : >"$dir/out"
  env -i PATH="$PATH" HOME="$dir" GITHUB_ENV="$dir/env" GITHUB_OUTPUT="$dir/out" \
    MCL_RUNQUOTA_PIN_FILE= MCL_RUNQUOTA_BIN="$rq_cli" MCL_RUNQUOTA_HOST_SOCKETS="$sockets" \
    RUNQUOTA_ENDPOINT_SCOPE=private "${REPO_ENV[@]}" "$@" bash "$EXPORT" >"$dir/log" 2>&1
}
export_env "$TMP/exp" "$SOCK"
export_env "$TMP/exp-input" "$SOCK" MCL_RUNQUOTA_LEASE_STEPS_INPUT=true
export_env "$TMP/exp-none" "$TMP/no-such.sock" MCL_RUNQUOTA_LEASE_STEPS_INPUT=true
# The runner kinds, with the input left at its default and the self-hosted
# switch on, and a self-hosted runner with the switch off.
export_env "$TMP/exp-selfhosted" "$SOCK" MCL_RUNNER_ENVIRONMENT=self-hosted MCL_DEFAULT_LEASE_SELF_HOSTED=true
export_env "$TMP/exp-ghhosted" "$SOCK" MCL_RUNNER_ENVIRONMENT=github-hosted MCL_DEFAULT_LEASE_SELF_HOSTED=true
export_env "$TMP/exp-selfhosted-off" "$SOCK" MCL_RUNNER_ENVIRONMENT=self-hosted MCL_DEFAULT_LEASE_SELF_HOSTED=true \
  MCL_RUNQUOTA_LEASE_STEPS_INPUT=false
export_env "$TMP/exp-switch-off" "$SOCK" MCL_RUNNER_ENVIRONMENT=self-hosted MCL_DEFAULT_LEASE_SELF_HOSTED=false
has_env_line() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do [ "$line" = "$2" ] && return 0; done <"$1"
  return 1
}
if has_env_line "$TMP/exp/env" "RUNQUOTA_SOCKET=$CI_SOCK" && has_env_line "$TMP/exp/env" "MCL_RUNQUOTA_CLIENT=$rq_cli" &&
  ! has_env_line "$TMP/exp/env" "MCL_RUNQUOTA_LEASE_STEPS=true" &&
  has_env_line "$TMP/exp-input/env" "MCL_RUNQUOTA_LEASE_STEPS=true"; then
  pass "export step: class-ci.sock and the client are exported; the input alone turns leasing on"
else
  fail "export step: $(cat "$TMP/exp/log" "$TMP/exp/env" "$TMP/exp-input/env")"
fi
# With a client at hand, the export line names the daemon's host id.
if grep -q '^setup-dev-env: runquota endpoint: host: .* host_id=host-[0-9a-f]*$' "$TMP/exp/log"; then
  pass "host id: in the export step's endpoint line when a client is at hand"
else
  fail "host id at export: $(cat "$TMP/exp/log")"
fi

# ---- Stand-ins for nix and repro ---------------------------------------------
STUBS="$TMP/stubs"
mkdir -p "$STUBS"
cat >"$STUBS/nix" <<'EOS'
#!/usr/bin/env bash
# `nix develop [args] --command CMD...` -> CMD. For the pin route (case 17):
# every other call is recorded in $NIX_PIN_LOG; `eval` prints a flake
# reference and `build` prints $NIX_PIN_OUT, a directory whose bin/runquota
# is the real client, or fails when that is unset.
if [ "${1:-}" != develop ]; then
  printf '%s\n' "$*" >>"${NIX_PIN_LOG:-/dev/null}"
  for word in "$@"; do
    case "$word" in
    eval) printf 'github:o/r/0000000000000000000000000000000000000000'; exit 0 ;;
    build)
      if [ -n "${NIX_PIN_SLEEP:-}" ]; then
        printf '%s\n' "$$" >"$NIX_PIN_LOG.pid"
        exec sleep "$NIX_PIN_SLEEP"
      fi
      [ -n "${NIX_PIN_OUT:-}" ] || { echo "stub nix: no build here" >&2; exit 96; }
      [ -z "${NIX_PIN_DELAY:-}" ] || sleep "$NIX_PIN_DELAY"
      printf '%s\n' "$NIX_PIN_OUT"; exit 0 ;;
    esac
  done
  echo "stub nix: only develop, eval and build are implemented" >&2
  exit 90
fi
while [ "$#" -gt 0 ] && [ "$1" != --command ]; do shift; done
[ "$#" -gt 1 ] || { echo "stub nix: no command" >&2; exit 91; }
shift
exec "$@"
EOS
cat >"$STUBS/repro" <<'EOS'
#!/usr/bin/env bash
# `repro exec ROOT -- CMD...` -> CMD in ROOT; nothing else.
[ "${1:-}" = exec ] && [ "${3:-}" = -- ] || { echo "stub repro: only 'exec ROOT --' is implemented" >&2; exit 90; }
cd -- "$2" || exit 92
shift 3
exec "$@"
EOS
chmod +x "$STUBS/nix" "$STUBS/repro"

# step_body NAME FILE: the `run: |` body of the action step NAME, from FILE.
step_body() {
  python3 -I -c '
import sys
text = open(sys.argv[2]).read()
step = text.split("    - name: " + sys.argv[1] + "\n", 1)[1]
lines = step.split("      run: |\n", 1)[1].splitlines()
body = []
for line in lines:
    if line and not line.startswith("        "):
        break
    body.append(line[8:] if line else "")
print("\n".join(body))
' "$1" "$2"
}

# install FLAVOR ACTION_DIR DIR: run that flavor's real install step from
# ACTION_DIR/action.yml; prints the path of the generated dev-exec.
install() {
  local flavor="$1" action_dir="$2" dir="$3"
  mkdir -p "$dir/home" "$dir/runner-temp" "$dir/consumer"
  : >"$dir/github-path"
  : >"$dir/github-env"
  step_body "Install dev-exec wrapper (${flavor})" "$action_dir/action.yml" >"$dir/install.sh"
  (cd "$dir/consumer" && env -i PATH="$STUBS:$PATH" HOME="$dir/home" RUNNER_OS=Linux \
    RUNNER_TEMP="$dir/runner-temp" GITHUB_PATH="$dir/github-path" GITHUB_ENV="$dir/github-env" \
    GITHUB_ACTION_PATH="$action_dir" MCL_CONSUMER_ROOT="$dir/consumer" \
    FLAKE_OVERRIDE_INPUTS= NIX_ATTR= NIX_DEVELOP_ARGS= bash "$dir/install.sh") >"$dir/install.log" 2>&1 || {
    echo "install of the ${flavor} wrapper failed: $(cat "$dir/install.log")" >&2
    return 1
  }
  local last="" line
  while IFS= read -r line || [ -n "$line" ]; do [ -n "$line" ] && last="$line"; done <"$dir/github-path"
  printf '%s/dev-exec' "$last"
}

# mutant DIR FILE OLD NEW: a copy of this action directory with one line of
# FILE replaced; aborts when OLD is not there exactly once, so a control that
# silently stopped mutating cannot pass.
# mutate_in DIR FILE OLD NEW: replace OLD, which must occur exactly once, by
# NEW in DIR/FILE.
mutate_in() {
  python3 -I -c '
import sys
path, old, new = sys.argv[1:4]
text = open(path).read()
assert text.count(old) == 1, "mutate: %r is not in %s exactly once" % (old, path)
open(path, "w").write(text.replace(old, new))
' "$1/$2" "$3" "$4" || {
    fail "mutate: could not build the mutant $1"
    exit 1
  }
}
# mutant DIR FILE OLD NEW: a copy of the action in DIR with one replacement.
mutant() {
  mkdir -p "$1"
  cp "$HERE/action.yml" "$HERE/dev-exec-lease.sh" "$HERE/runquota-pin-client.sh" "$1/"
  mutate_in "$@"
}
# The test seam of case 16 lives only in a test copy: the shipped helper has
# no hook that reads code from the environment. The copy sends SIGTERM to
# itself after its traps are set and before it starts the jobserver.
SEAM_OLD='run_leased "1:${cpus}"'
SEAM_NEW='kill -TERM $$
run_leased "1:${cpus}"'

NIX_DEV_EXEC="$(install nix "$HERE" "$TMP/nix")" || fail "nix wrapper install"
REPRO_DEV_EXEC="$(install reprobuild "$HERE" "$TMP/reprobuild")" || fail "reprobuild wrapper install"

# The recipes: real make targets. `probe` reads the daemon from inside the
# lease; `alloc` touches $MB MiB. `.RECIPEPREFIX` (GNU make 3.82+) keeps tab
# characters out of this file.
WORK="$TMP/work"
mkdir -p "$WORK"
cat >"$WORK/Makefile" <<'EOF'
.RECIPEPREFIX = >
probe:
> @"$$RQ_READ" leases --json >"$$PROBE_OUT/leases.json"
> @"$$RQ_READ" sessions --json >"$$PROBE_OUT/sessions.json"
> @"$$RQ_READ" status --json >"$$PROBE_OUT/status.json"
> @printf '%s\n' "$$MAKEFLAGS" >"$$PROBE_OUT/makeflags"
> @: >"$$PROBE_OUT/ran"
fail:
> @exit 3
alloc:
> @python3 -I -c 'import os, time; b = b"x" * (int(os.environ["MB"]) << 20); time.sleep(0.5)'
> @: >"$$PROBE_OUT/ran"
EOF

# env_args DIR: the export step's $GITHUB_ENV lines, as env arguments.
env_args() {
  local line
  ENV_ARGS=()
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] && ENV_ARGS+=("$line")
  done <"$1/env"
}

# run_dev_exec WRAPPER EXPORT_DIR OUT [VAR=value ...] -- CMD...: run dev-exec
# in a job-like environment; leaves $status and OUT/{stdout,stderr}.
run_dev_exec() {
  local wrapper="$1" exp="$2" out="$3"
  shift 3
  local extra=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    extra+=("$1")
    shift
  done
  shift
  mkdir -p "$out"
  env_args "$exp"
  status=0
  (cd "$WORK" && env -i PATH="$STUBS:$PATH" HOME="$TMP" RUNNER_OS=Linux RUNNER_TEMP="$TMP" \
    RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_CGROUP_ROOT=off "${REPO_ENV[@]}" \
    RQ_READ="$rq_cli" PROBE_OUT="$out" "${ENV_ARGS[@]}" ${extra[@]+"${extra[@]}"} \
    ${LAUNCH[@]+"${LAUNCH[@]}"} "$wrapper" "$@") <"${STDIN_FILE:-/dev/null}" >"$out/stdout" 2>"$out/stderr" || status=$?
}
LAUNCH=()

# The driver for cases 10 and 11: runs dev-exec in a session of its own, sends
# it SIGNAL after DELAY seconds (to its pid, or to its whole process group as
# a runner's cancel or a terminal's ^C does), and writes how it ended:
# `signal N` or `exit N`, which a shell's $? cannot tell apart.
DRIVER="$TMP/driver.py"
cat >"$DRIVER" <<'EOF'
import os, signal, subprocess, sys, time
result, delay, sig, target = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4]
# Default dispositions for the keyboard signals, whatever this suite inherited:
# a CI step's foreground command starts with them, and a signal ignored at a
# shell's start cannot be trapped.
def defaults():
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGQUIT, signal.SIG_DFL)
child = subprocess.Popen(sys.argv[5:], start_new_session=True, preexec_fn=defaults)
time.sleep(delay)
number = getattr(signal, "SIG" + sig)
if target == "group":
    os.killpg(child.pid, number)
else:
    os.kill(child.pid, number)
code = child.wait()
with open(result, "w") as f:
    f.write(("signal %d" % -code) if code < 0 else ("exit %d" % code))
EOF

# leased OUT [KEY]: did the recipe run inside a lease with KEY, in GROUP,
# class ci, with make holding the jobserver? Prints the reason when not.
leased() {
  python3 -I -c '
import json, sys
out, group, key, cpus = sys.argv[1:5]
leases = json.load(open(out + "/leases.json"))["leases"]
sessions = {s["id"]: s for s in json.load(open(out + "/sessions.json"))["sessions"]}
status = json.load(open(out + "/status.json"))
mine = [l for l in leases if l["command_stats_id"] == key]
assert mine, "no lease with stats key %r: %r" % (key, [l["command_stats_id"] for l in leases])
lease = mine[0]
assert lease["state"] == "running", lease["state"]
assert lease["width"]["min_milli"] == 1000, lease["width"]
assert 1000 <= lease["width"]["preferred_milli"] <= int(cpus) * 1000, lease["width"]
assert sessions[lease["session_id"]].get("session_group") == group, sessions[lease["session_id"]]
classes = {g["name"]: g.get("class") for g in status.get("session_groups", [])}
assert classes.get(group) == "ci", classes
flags = open(out + "/makeflags").read()
assert "--jobserver-auth=fifo:" in flags, flags
print(lease["width"]["preferred_milli"])
' "$1" "$GROUP" "${2:-$KEY}" "$CPUS"
}
unleased() { # unleased OUT: the recipe ran and held no lease under KEY
  python3 -I -c '
import json, sys
leases = json.load(open(sys.argv[1] + "/leases.json"))["leases"]
assert not [l for l in leases if l["command_stats_id"] == sys.argv[2]], leases
' "$1" "$KEY"
}

# 0. Not opted in: the command runs directly.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c0" -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c0/ran" ] && unleased "$TMP/c0" 2>/dev/null && [ ! -s "$TMP/c0/stderr" ] &&
  ! grep -q jobserver "$TMP/c0/makeflags"; then
  pass "not opted in: the command runs directly, with no lease and no notice"
else
  fail "default off: status=$status stderr='$(cat "$TMP/c0/stderr")'"
fi

# 0a. The switch on: the default follows the runner kind, and both opt-outs
#     work on self-hosted. The switch off: a self-hosted runner is not leased.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-selfhosted" "$TMP/c0a-self" -- make probe
self_ok=0
leased "$TMP/c0a-self" >/dev/null 2>&1 && self_ok=1
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-ghhosted" "$TMP/c0a-gh" -- make probe
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-selfhosted-off" "$TMP/c0a-input" -- make probe
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-selfhosted" "$TMP/c0a-env" RUNQUOTA_CI_LEASE=0 -- make probe
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-switch-off" "$TMP/c0a-off" -- make probe
if [ "$self_ok" = 1 ] && unleased "$TMP/c0a-gh" 2>/dev/null && unleased "$TMP/c0a-input" 2>/dev/null &&
  unleased "$TMP/c0a-env" 2>/dev/null && unleased "$TMP/c0a-off" 2>/dev/null && [ -e "$TMP/c0a-gh/ran" ] &&
  [ -e "$TMP/c0a-input/ran" ] && [ -e "$TMP/c0a-env/ran" ] && [ -e "$TMP/c0a-off/ran" ]; then
  pass "switch on: leased on self-hosted, not GitHub-hosted, input false and RUNQUOTA_CI_LEASE=0 opt out; switch off: not leased"
else
  fail "runner-kind default: self=$self_ok stderr(self)='$(cat "$TMP/c0a-self/stderr")'"
fi

# 1. nix flavor, RUNQUOTA_CI_LEASE=1.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c1" RUNQUOTA_CI_LEASE=1 -- make probe
if [ "$status" = 0 ] && width="$(leased "$TMP/c1" 2>&1)" && [ "$width" = $((CPUS * 1000)) ]; then
  pass "nix flavor: dev-exec make probe holds a lease in $GROUP, class ci, width 1:$CPUS, with the jobserver"
else
  fail "nix flavor lease: status=$status ${width:-} stderr='$(cat "$TMP/c1/stderr")'"
fi

# 2. reprobuild flavor, opted in through the input.
run_dev_exec "$REPRO_DEV_EXEC" "$TMP/exp-input" "$TMP/c2" -- make probe
if [ "$status" = 0 ] && reason="$(leased "$TMP/c2" 2>&1)"; then
  pass "reprobuild flavor, input on: dev-exec make probe holds a lease in $GROUP, class ci"
else
  fail "reprobuild flavor lease: status=$status ${reason:-} stderr='$(cat "$TMP/c2/stderr")'"
fi

# 3. The command's exit status passes through (make exits 2 on a failed recipe).
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c3" -- make fail
if [ "$status" = 2 ]; then
  pass "the command's exit status passes through the lease"
else
  fail "exit status: got $status, want 2; stderr='$(cat "$TMP/c3/stderr")'"
fi

# 4. No daemon answered when setup-dev-env ran. The recipe's own reads are
#    pointed at the daemon (RUNQUOTA_SOCKET for this run only), to show that no
#    lease was taken under the step's key. A job directory of its own, for 4b.
mkdir -p "$TMP/rt4"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-none" "$TMP/c4" RUNQUOTA_SOCKET="$CI_SOCK" RUNNER_TEMP="$TMP/rt4" -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c4/ran" ] && unleased "$TMP/c4" 2>/dev/null &&
  has_env_line "$TMP/c4/stderr" "dev-exec: no RunQuota daemon answered when setup-dev-env ran; running make without a lease"; then
  pass "no daemon: the command runs unleased, with a one-line notice"
else
  fail "no daemon: status=$status stderr='$(cat "$TMP/c4/stderr")'"
fi

# 4b. A second step of the same job: no second notice.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-none" "$TMP/c4b" RUNQUOTA_SOCKET="$CI_SOCK" RUNNER_TEMP="$TMP/rt4" -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c4b/ran" ] && ! grep -q "no RunQuota daemon answered" "$TMP/c4b/stderr"; then
  pass "no daemon: the notice is printed once per job, not for every step"
else
  fail "no daemon, second step: status=$status stderr='$(cat "$TMP/c4b/stderr")'"
fi

# 5. RUNQUOTA_CI_LEASE=0 wins over the input.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c5" RUNQUOTA_CI_LEASE=0 -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c5/ran" ] && unleased "$TMP/c5" 2>/dev/null && [ ! -s "$TMP/c5/stderr" ]; then
  pass "RUNQUOTA_CI_LEASE=0 wins over the input: unleased"
else
  fail "opt-out: status=$status stderr='$(cat "$TMP/c5/stderr")'"
fi

# 6. The daemon refuses the client at the step's time (the socket's mode no
#    longer lets this account connect): the jobserver warns, the command runs.
chmod 0400 "$CI_SOCK"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c6" RQ_READ="$TMP/stubs/no-read" -- make -i probe
chmod 0600 "$CI_SOCK"
case "$(cat "$TMP/c6/stderr")" in
*"runquota jobserver: warning: cannot use the RunQuota daemon at $CI_SOCK"*"running the command without a lease"*) warned=1 ;;
*) warned=0 ;;
esac
if [ "$status" = 0 ] && [ -e "$TMP/c6/ran" ] && [ "$warned" = 1 ]; then
  pass "a daemon that refuses the client: the jobserver warns and the command runs unleased"
else
  fail "refused: status=$status stderr='$(cat "$TMP/c6/stderr")'"
fi

# 7. `repro` is never wrapped: a program named repro reads the daemon.
cat >"$WORK/repro" <<'EOS'
#!/usr/bin/env bash
"$RQ_READ" leases --json >"$PROBE_OUT/leases.json"
printf '%s\n' "${MAKEFLAGS-}" >"$PROBE_OUT/makeflags"
: >"$PROBE_OUT/ran"
EOS
chmod +x "$WORK/repro"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c7" -- "$WORK/repro" build
if [ "$status" = 0 ] && [ -e "$TMP/c7/ran" ] && ! [ -s "$TMP/c7/stderr" ] &&
  python3 -I -c '
import json, sys
assert json.load(open(sys.argv[1] + "/leases.json"))["leases"] == []
assert "jobserver" not in open(sys.argv[1] + "/makeflags").read()
' "$TMP/c7"; then
  pass "a repro command runs without a lease or jobserver from dev-exec, and without a notice"
else
  fail "repro unwrapped: status=$status stderr='$(cat "$TMP/c7/stderr")'"
fi

# 8. Small budgets. 2 GiB cannot hold the full range at 512 MiB a slot (on a
#    host with more than 4 CPUs): the request is retried at width 1. 256 MiB
#    cannot hold one slot: unleased, with a notice, and the status kept.
case8() { # case8 WRAPPER OUT_PREFIX: leaves $small_ok and $tiny_ok
  local wrapper="$1" out="$2"
  run_dev_exec "$wrapper" "$TMP/exp-small" "$out-small" -- make probe
  small_status=$status
  small_width="$(leased "$out-small" 2>&1)" || small_width="none: $small_width"
  run_dev_exec "$wrapper" "$TMP/exp-tiny" "$out-tiny" RQ_READ="$TMP/stubs/no-read" -- make -i probe
  tiny_status=$status
  run_dev_exec "$wrapper" "$TMP/exp-tiny" "$out-tinyfail" -- make fail
  tinyfail_status=$status
}
start_daemon "$TMP/small" $((2 << 30))
start_daemon "$TMP/tiny" $((256 << 20))
export_env "$TMP/exp-small" "$TMP/small/runquotad.sock" MCL_RUNQUOTA_LEASE_STEPS_INPUT=true
export_env "$TMP/exp-tiny" "$TMP/tiny/runquotad.sock" MCL_RUNQUOTA_LEASE_STEPS_INPUT=true
case8 "$NIX_DEV_EXEC" "$TMP/c8"
# The widest width whose 512 MiB a slot fits 2 GiB: 4, or the CPU count.
want_small=4
[ "$CPUS" -ge "$want_small" ] || want_small=$CPUS
want_small=$((want_small * 1000))
if [ "$small_status" = 0 ] && [ "$small_width" = "$want_small" ]; then
  pass "a 2 GiB budget: the step is leased (width ${small_width} milli-CPUs)"
else
  fail "2 GiB budget: status=$small_status width='$small_width' stderr='$(cat "$TMP/c8-small/stderr")'"
fi
if [ "$tiny_status" = 0 ] && [ -e "$TMP/c8-tiny/ran" ] && [ "$tinyfail_status" = 2 ] &&
  has_env_line "$TMP/c8-tiny/stderr" "dev-exec: RunQuota granted no lease (see above); running make without a lease"; then
  pass "a budget below one slot: the step runs unleased with a notice, its exit status kept"
else
  fail "256 MiB budget: status=$tiny_status/$tinyfail_status stderr='$(cat "$TMP/c8-tiny/stderr")'"
fi

# 9. The memory cap. Placement must be on for a cap to be enforced at all, in
#    a cgroup root of the test's own below the user's delegated subtree.
#    A learned cap only warns since runquota 138a0806, and needs three runs
#    and at least 1 GiB, so the case passes the one cap that still kills:
#    the memory free when the lease was granted. A private daemon with a
#    1 GiB budget, and a step that allocates 1300 MiB. In advisory mode, which
#    dev-exec sets, runquota reports the breach and the step ends with its
#    own result. In kill mode (control M2) the tree is stopped.
cg_reason=""
own_cg="$(cat /proc/self/cgroup 2>/dev/null)"
case "$own_cg" in
"0::/user.slice/user-$(id -u).slice/user@$(id -u).service/"*)
  delegated="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service"
  case " $(cat "$delegated/cgroup.subtree_control" 2>/dev/null) " in
  *" memory "*) [ -w "$delegated" ] || cg_reason="$delegated is not writable" ;;
  *) cg_reason="the memory controller is not delegated to $delegated" ;;
  esac
  ;;
*) cg_reason="this process is not in a systemd user manager's cgroup v2 subtree" ;;
esac
# A launcher does not place a tree outside a cgroup that limits it (a
# `systemd-run -p MemoryMax=...` around the suite): then no cap is enforced
# and the case could not tell, so it is skipped with that limit as the reason.
# What counts as a limit is the launcher's own rule (runquota's
# cgroup_placement `limitOf`): a memory file other than `max`, a `cpu.max`
# whose quota is not `max`, or a `pids.max` below systemd's default per-unit
# task limit, 15% of the smaller of the kernel's pid_max and threads-max.
# systemd writes that default to every unit, so it limits nothing.
if [ -z "$cg_reason" ]; then
  tasks_default=-1
  pid_max="$(cat /proc/sys/kernel/pid_max 2>/dev/null)"
  threads_max="$(cat /proc/sys/kernel/threads-max 2>/dev/null)"
  case "$pid_max$threads_max" in
  "" | *[!0123456789]*) ;;
  *)
    tasks_default=$pid_max
    [ "$threads_max" -ge "$tasks_default" ] || tasks_default=$threads_max
    tasks_default=$((tasks_default * 15 / 100))
    ;;
  esac
  own_dir="/sys/fs/cgroup${own_cg#0::}"
  while [ "$own_dir" != "$delegated" ] && [ "${#own_dir}" -gt "${#delegated}" ]; do
    for limit in memory.max memory.high memory.swap.max pids.max cpu.max; do
      value="$(cat "$own_dir/$limit" 2>/dev/null || echo max)"
      case "$value" in max | "max "*) continue ;; esac
      if [ "$limit" = pids.max ] && [ "$tasks_default" -ge 0 ]; then
        case "$value" in *[!0123456789]*) ;; *) [ "$value" -lt "$tasks_default" ] || continue ;; esac
      fi
      cg_reason="this suite runs under ${own_dir#/sys/fs/cgroup} (${limit} ${value}), outside which a launcher places no tree"
    done
    own_dir="${own_dir%/*}"
  done
fi
# case9 WRAPPER OUT: a step that passes the 1 GiB daemon's free memory.
case9() {
  run_dev_exec "$1" "$TMP/exp-mem" "$2-heavy" RUNQUOTA_CGROUP_ROOT="$CG_ROOT" MB=1300 -- make alloc
  heavy_status=$status
}
if [ -z "$cg_reason" ]; then
  CG_ROOT="$delegated/mcl-devexec-test-$$.slice"
  start_daemon "$TMP/mem" $((1 << 30))
  export_env "$TMP/exp-mem" "$TMP/mem/runquotad.sock" MCL_RUNQUOTA_LEASE_STEPS_INPUT=true
  case9 "$NIX_DEV_EXEC" "$TMP/c9"
  if [ "$heavy_status" = 0 ] && [ -e "$TMP/c9-heavy/ran" ] &&
    grep -q "passed the memory free when it started, not killed (advisory)" "$TMP/c9-heavy/stderr"; then
    pass "memory cap: a step past the memory free at its grant is reported, not killed"
  else
    fail "memory cap: heavy=$heavy_status stderr='$(cat "$TMP/c9-heavy/stderr")'"
  fi
  # M2. The control: without the advisory mode the same step is stopped.
  mutant "$TMP/m2" dev-exec-lease.sh '  export RUNQUOTA_MEMORY_CAP=advisory' '  :'
  M2_DEV_EXEC="$(install nix "$TMP/m2" "$TMP/nix-m2")" || fail "mutant install"
  case9 "$M2_DEV_EXEC" "$TMP/cM2"
  if [ "$heavy_status" != 0 ] && grep -q "stopped at the memory free when it started" "$TMP/cM2-heavy/stderr"; then
    pass "control: without the advisory cap the same step IS stopped (case 9 is a real test)"
  else
    fail "control: the mutant without the advisory cap was not stopped: heavy=$heavy_status stderr='$(cat "$TMP/cM2-heavy/stderr")'"
  fi
else
  skip "memory cap (case 9 and control M2) not run: $cg_reason"
fi

# 10. Cancelled while queued. A daemon with one slot; a bridge of our own
#     holds it for a few seconds; dev-exec queues behind it and is sent
#     SIGTERM. The command must never run, then or after the slot frees.
start_daemon "$TMP/one" $((64 << 30)) 1000
export_env "$TMP/exp-one" "$TMP/one/runquotad.sock" MCL_RUNQUOTA_LEASE_STEPS_INPUT=true
env -i PATH="$PATH" HOME="$TMP" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_CGROUP_ROOT=off \
  RUNQUOTA_SOCKET="$TMP/one/class-ci.sock" "$rq_cli" jobserver --width 1 -- sleep 5 >/dev/null 2>&1 &
holder=$!
for _ in $(seq 1 100); do
  env -i PATH="$PATH" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_SOCKET="$TMP/one/class-ci.sock" \
    "$rq_cli" leases --json 2>/dev/null | grep -q '"state":"running"' && break
  sleep 0.05
done
mkdir -p "$TMP/c10"
LAUNCH=(python3 -I "$DRIVER" "$TMP/c10/result" 1.5 TERM pid)
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-one" "$TMP/c10" -- bash -c ': >"$PROBE_OUT/ran"'
LAUNCH=()
wait "$holder" 2>/dev/null
sleep 2
if [ ! -e "$TMP/c10/ran" ] && [ "$(cat "$TMP/c10/result")" = "signal 15" ]; then
  pass "cancelled while queued: the command never runs, and dev-exec dies by SIGTERM"
else
  fail "cancel while queued: ran=$([ -e "$TMP/c10/ran" ] && echo yes || echo no) result='$(cat "$TMP/c10/result")' stderr='$(cat "$TMP/c10/stderr")'"
fi

# 10b. The lease wait is bounded (MCL_RUNQUOTA_LEASE_WAIT). The one slot is
#      held until the control below is over; dev-exec with a 3 s bound runs
#      the command unleased, once, with a notice, keeping its exit status.
#      The holder waits for a file, not for a time: a time that is enough on
#      an idle host runs out on a loaded one, the slot frees, and the
#      control's command is granted the lease it must not get. It also ends
#      when the file's directory is gone: an aborted run removes that.
hold_one() {
  env -i PATH="$PATH" HOME="$TMP" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_CGROUP_ROOT=off \
    RUNQUOTA_SOCKET="$TMP/one/class-ci.sock" "$rq_cli" jobserver --width 1 -- \
    bash -c 'for _ in $(seq 1 3000); do [ -d "${1%/*}" ] && [ ! -e "$1" ] || exit 0; sleep 0.2; done' holder "$TMP/one/release" >/dev/null 2>&1 &
  holder=$!
  for _ in $(seq 1 100); do
    env -i PATH="$PATH" RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_SOCKET="$TMP/one/class-ci.sock" \
      "$rq_cli" leases --json 2>/dev/null | grep -q '"state":"running"' && break
    sleep 0.05
  done
}
hold_one
started=$SECONDS
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-one" "$TMP/c10b" MCL_RUNQUOTA_LEASE_WAIT=3 -- \
  bash -c 'echo run >>"$PROBE_OUT/ran"; exit 3'
took=$((SECONDS - started))
if [ "$status" = 3 ] && [ "$(wc -l <"$TMP/c10b/ran" 2>/dev/null)" = 1 ] && [ "$took" -le 15 ] &&
  grep -q "no RunQuota lease was granted within 3 s" "$TMP/c10b/stderr"; then
  pass "a lease that does not come within MCL_RUNQUOTA_LEASE_WAIT: the command runs once, unleased, in ${took}s"
else
  fail "lease wait: status=$status runs=$(wc -l <"$TMP/c10b/ran" 2>/dev/null) took=${took}s stderr='$(cat "$TMP/c10b/stderr")'"
fi
# M5. The control: a watchdog that never claims the step leaves it queued;
#     it is still waiting 8 s in, when the driver cancels it.
mutant "$TMP/m5" dev-exec-lease.sh '    if mkdir "$marker" 2>/dev/null; then' '    if false; then'
M5_DEV_EXEC="$(install nix "$TMP/m5" "$TMP/nix-m5")" || fail "mutant install"
mkdir -p "$TMP/cM5"
LAUNCH=(python3 -I "$DRIVER" "$TMP/cM5/result" 8 TERM pid)
run_dev_exec "$M5_DEV_EXEC" "$TMP/exp-one" "$TMP/cM5" MCL_RUNQUOTA_LEASE_WAIT=3 -- \
  bash -c 'echo run >>"$PROBE_OUT/ran"; exit 3'
LAUNCH=()
if [ ! -e "$TMP/cM5/ran" ] && [ "$(cat "$TMP/cM5/result")" = "signal 15" ]; then
  pass "control: without the watchdog's claim the step is still queued at 8 s (case 10b is a real test)"
else
  fail "control: the mutant without the claim did not wait: ran=$([ -e "$TMP/cM5/ran" ] && echo yes || echo no) result='$(cat "$TMP/cM5/result")'"
fi
: >"$TMP/one/release"
wait "$holder" 2>/dev/null || true

# 11. Keyboard signals. The leased command must ignore SIGINT (mask bit 0x2)
#     and SIGQUIT (0x4) exactly when the step itself does: the same command
#     run unleased gives the step's own mask (a signal ignored when a shell
#     starts stays ignored, so a harness that ignores one is no failure). An
#     INT to the step's process group must reach the command's own handler,
#     whose exit status then passes through.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c11" -- bash -c 'grep SigIgn /proc/$$/status >"$PROBE_OUT/sigign"'
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c11base" RUNQUOTA_CI_LEASE=0 -- bash -c 'grep SigIgn /proc/$$/status >"$PROBE_OUT/sigign"'
sigign="$(cut -f2 "$TMP/c11/sigign" 2>/dev/null)"
sigign_base="$(cut -f2 "$TMP/c11base/sigign" 2>/dev/null)"
keyboard_ignored=$(( (0x${sigign:-6} ^ 0x${sigign_base:-0}) & 0x6 ))
mkdir -p "$TMP/c11int"
LAUNCH=(python3 -I "$DRIVER" "$TMP/c11int/result" 1.5 INT group)
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c11int" -- \
  bash -c 'trap ": >\"$PROBE_OUT/handled\"; exit 7" INT; : >"$PROBE_OUT/ran"; sleep 5 & wait'
LAUNCH=()
if [ "$status" = 0 ] && [ -n "$sigign" ] && [ "$keyboard_ignored" = 0 ] && [ -e "$TMP/c11int/handled" ] &&
  [ "$(cat "$TMP/c11int/result")" = "exit 7" ]; then
  pass "the leased command's SIGINT and SIGQUIT are not ignored; its INT handler runs and its status passes"
else
  fail "keyboard signals: SigIgn=$sigign (unleased $sigign_base) handled=$([ -e "$TMP/c11int/handled" ] && echo yes || echo no) result='$(cat "$TMP/c11int/result")' stderr='$(cat "$TMP/c11int/stderr")'"
fi

# 12. Standard input reaches the leased command.
printf 'hello\n' >"$TMP/stdin.txt"
STDIN_FILE="$TMP/stdin.txt" run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c12" -- cat
if [ "$status" = 0 ] && [ "$(cat "$TMP/c12/stdout")" = hello ]; then
  pass "standard input reaches the leased command"
else
  fail "stdin: status=$status stdout='$(cat "$TMP/c12/stdout")' stderr='$(cat "$TMP/c12/stderr")'"
fi

# 13. RUNQUOTA_STRICT: no lease -> the step fails and the command never runs.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-tiny" "$TMP/c13" RUNQUOTA_STRICT=1 -- bash -c ': >"$PROBE_OUT/ran"'
if [ "$status" = 1 ] && [ ! -e "$TMP/c13/ran" ] && ! grep -q "without a lease" "$TMP/c13/stderr"; then
  pass "RUNQUOTA_STRICT: with no lease the step fails and the command does not run"
else
  fail "strict: status=$status ran=$([ -e "$TMP/c13/ran" ] && echo yes || echo no) stderr='$(cat "$TMP/c13/stderr")'"
fi

# 14. The jobserver cannot re-enter the helper (a copy run as `bash FILE`
#     whose file is not executable): the real cause, and the command runs.
mkdir -p "$TMP/noexec"
cp "$HERE/dev-exec-lease.sh" "$TMP/noexec/dev-exec-lease"
chmod 0644 "$TMP/noexec/dev-exec-lease"
cat >"$TMP/noexec/dev-exec" <<EOS
#!/usr/bin/env bash
exec bash "$TMP/noexec/dev-exec-lease" "\$@"
EOS
chmod +x "$TMP/noexec/dev-exec"
run_dev_exec "$TMP/noexec/dev-exec" "$TMP/exp-input" "$TMP/c14" -- bash -c ': >"$PROBE_OUT/ran"'
if [ "$status" = 0 ] && [ -e "$TMP/c14/ran" ] && ! grep -q "granted no lease" "$TMP/c14/stderr" &&
  grep -q "could not start the command" "$TMP/c14/stderr"; then
  pass "a helper that cannot be re-entered: the real cause is reported and the command runs"
else
  fail "re-entry failure: status=$status stderr='$(cat "$TMP/c14/stderr")'"
fi

# 15. No temporary directory for the marker: unleased, with a notice.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-input" "$TMP/c15" RUNNER_TEMP="$TMP/no-such-dir" -- bash -c ': >"$PROBE_OUT/ran"'
if [ "$status" = 0 ] && [ -e "$TMP/c15/ran" ] && grep -q "running bash without a lease" "$TMP/c15/stderr"; then
  pass "no temporary directory for the marker: the command runs unleased, with a notice"
else
  fail "mktemp failure: status=$status stderr='$(cat "$TMP/c15/stderr")'"
fi

# 16. A signal before the attempt. A test copy of the helper sends SIGTERM to
#     itself after its traps are set and before it starts the jobserver. The
#     command must never run.
case16() { # case16 WRAPPER OUT: leaves $result16
  mkdir -p "$2"
  LAUNCH=(python3 -I "$EXIT_DRIVER" "$2/result")
  run_dev_exec "$1" "$TMP/exp-input" "$2" -- bash -c ': >"$PROBE_OUT/ran"'
  LAUNCH=()
  result16="$(cat "$2/result" 2>/dev/null)"
}
EXIT_DRIVER="$TMP/exit-driver.py"
cat >"$EXIT_DRIVER" <<'EOF'
import subprocess, sys
code = subprocess.Popen(sys.argv[2:]).wait()
with open(sys.argv[1], "w") as f:
    f.write(("signal %d" % -code) if code < 0 else ("exit %d" % code))
EOF
{
  mutant "$TMP/seam" dev-exec-lease.sh "$SEAM_OLD" "$SEAM_NEW"
  SEAM_DEV_EXEC="$(install nix "$TMP/seam" "$TMP/nix-seam")" || fail "seam install"
  case16 "$SEAM_DEV_EXEC" "$TMP/c16"
  if [ ! -e "$TMP/c16/ran" ] && [ "$result16" = "signal 15" ]; then
    pass "a signal before the attempt: the command never runs, dev-exec dies by it"
  else
    fail "signal before the attempt: ran=$([ -e "$TMP/c16/ran" ] && echo yes || echo no) result='$result16' stderr='$(cat "$TMP/c16/stderr")'"
  fi
  # M4. The control: without the check at the start of an attempt, the
  #     command starts although the step was cancelled.
  mutant "$TMP/m4" dev-exec-lease.sh '  [ -z "$caught" ] || die_by "$caught"
  status=0' '  status=0'
  mutate_in "$TMP/m4" dev-exec-lease.sh "$SEAM_OLD" "$SEAM_NEW"
  # ...and without the forward right after the start, which closes the same
  # window from the other side.
  python3 -I -c '
import sys
path = sys.argv[1]
text = open(path).read()
old = "  # found no child to forward to: forward it now.\n  [ -z \"$caught\" ] || kill -\"$caught\" \"$child\" 2>/dev/null || true\n"
assert text.count(old) == 1, "mutate: the forward after the start is not in " + path
open(path, "w").write(text.replace(old, "  # found no child to forward to: forward it now.\n"))
' "$TMP/m4/dev-exec-lease.sh" || { fail "mutate: M4"; exit 1; }
  M4_DEV_EXEC="$(install nix "$TMP/m4" "$TMP/nix-m4")" || fail "mutant install"
  case16 "$M4_DEV_EXEC" "$TMP/cM4"
  if [ -e "$TMP/cM4/ran" ]; then
    pass "control: without the check the command runs after the signal (case 16 is a real test)"
  else
    fail "control: the mutant without the check still passed case 16 (result '$result16')"
  fi
}

# 17. Lazy provisioning. The job's environment as the export step leaves it
#     with no client at hand: the pin file instead of MCL_RUNQUOTA_CLIENT.
mkdir -p "$TMP/exp-pin" "$TMP/fake-pin/bin"
ln -s "$rq_cli" "$TMP/fake-pin/bin/runquota"
pin_abs="$(cd "$HERE/../pins" && pwd)/default.nix"
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in MCL_RUNQUOTA_CLIENT=* | MCL_RUNQUOTA_LEASE_STEPS=*) ;; *) printf '%s\n' "$line" ;; esac
done <"$TMP/exp/env" >"$TMP/exp-pin/env"
printf 'MCL_RUNQUOTA_PIN_FILE=%s\n' "$pin_abs" >>"$TMP/exp-pin/env"
# 17a. Leasing off: the pin route never runs (its build would fail).
mkdir -p "$TMP/rt17a"
: >"$TMP/nix-pin-a.log"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c17a" RUNNER_TEMP="$TMP/rt17a" NIX_PIN_LOG="$TMP/nix-pin-a.log" -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c17a/ran" ] && [ ! -s "$TMP/nix-pin-a.log" ] && unleased "$TMP/c17a" 2>/dev/null; then
  pass "lazy client: a job that leases nothing never runs the pin route"
else
  fail "lazy client, leasing off: status=$status nix calls='$(cat "$TMP/nix-pin-a.log")' stderr='$(cat "$TMP/c17a/stderr")'"
fi
# 17b. Two leased steps of one job: one realisation, two leases.
mkdir -p "$TMP/rt17b"
: >"$TMP/nix-pin-b.log"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c17b1" RUNNER_TEMP="$TMP/rt17b" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-b.log" NIX_PIN_OUT="$TMP/fake-pin" -- make probe
first_status=$status
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c17b2" RUNNER_TEMP="$TMP/rt17b" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-b.log" NIX_PIN_OUT="$TMP/fake-pin" -- make probe
builds="$(grep -c ' build ' "$TMP/nix-pin-b.log")"
if [ "$first_status" = 0 ] && [ "$status" = 0 ] && [ "$builds" = 1 ] &&
  leased "$TMP/c17b1" >/dev/null 2>&1 && leased "$TMP/c17b2" >/dev/null 2>&1; then
  pass "lazy client: the first leased step realises the client, the second reuses it; both hold a lease"
else
  fail "lazy client, two leased steps: status=$first_status/$status builds=$builds stderr1='$(cat "$TMP/c17b1/stderr")' stderr2='$(cat "$TMP/c17b2/stderr")'"
fi

# 17c. The host id, printed by the step that realised the client and only by it.
if grep -q '^dev-exec: runquota endpoint: .* host_id=host-[0-9a-f]*$' "$TMP/c17b1/stderr" &&
  ! grep -q 'host_id=' "$TMP/c17b2/stderr"; then
  pass "host id: printed once, by the first leased step, when no client was at hand at export"
else
  fail "host id at the first leased step: stderr1='$(cat "$TMP/c17b1/stderr")' stderr2='$(cat "$TMP/c17b2/stderr")'"
fi

# 17d. The export step's `hint`: with no client at export, a socket that
#      accepted a connection is not exported. The first leased step asks it
#      with the client it realised, and leases there when it answers.
# hint_env DIR SOCKET: the job's environment with SOCKET as the hint.
hint_env() {
  mkdir -p "$1"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in RUNQUOTA_SOCKET=*) ;; *) printf '%s\n' "$line" ;; esac
  done <"$TMP/exp-pin/env" >"$1/env"
  printf 'MCL_RUNQUOTA_ENDPOINT_HINT=%s\n' "$2" >>"$1/env"
}
hint_env "$TMP/exp-hint" "$CI_SOCK"
mkdir -p "$TMP/rt17d"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-hint" "$TMP/c17d" RUNNER_TEMP="$TMP/rt17d" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-d.log" NIX_PIN_OUT="$TMP/fake-pin" -- make probe
if [ "$status" = 0 ] && leased "$TMP/c17d" >/dev/null 2>&1; then
  pass "hint: the socket the export step could only connect to answers the realised client; the step is leased there"
else
  fail "hint that answers: status=$status stderr='$(cat "$TMP/c17d/stderr")'"
fi
# 17e. A hint that accepts and never answers: the step runs unleased, with a
#      notice, within the probe's bound.
silent_listener "$TMP/silent.sock"
hint_env "$TMP/exp-hint-silent" "$TMP/silent.sock"
mkdir -p "$TMP/rt17e"
started=$SECONDS
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-hint-silent" "$TMP/c17e" RUNNER_TEMP="$TMP/rt17e" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-e.log" NIX_PIN_OUT="$TMP/fake-pin" -- bash -c ': >"$PROBE_OUT/ran"'
took=$((SECONDS - started))
if [ "$status" = 0 ] && [ -e "$TMP/c17e/ran" ] && [ "$took" -le 20 ] &&
  grep -q "accepted a connection when setup-dev-env ran, but its daemon does not answer this client" "$TMP/c17e/stderr"; then
  pass "hint that never answers: the step runs unleased with a notice, in ${took}s"
else
  fail "silent hint: status=$status took=${took}s stderr='$(cat "$TMP/c17e/stderr")'"
fi

# 18. A signal while the client is being realised (TERM, INT, QUIT), sent to
#     dev-exec started with default dispositions: the stub build sleeps; the
#     step is cancelled 1.5 s in. Its nix must not outlive it, dev-exec dies by
#     that signal within the pin client's grace, and "no client" is recorded
#     for the job, so its later leased steps do not pay the fetch again.
for sig in TERM INT QUIT; do
  case "$sig" in TERM) signum=15 ;; INT) signum=2 ;; QUIT) signum=3 ;; esac
  rt="$TMP/rt18-$sig"
  out="$TMP/c18-$sig"
  mkdir -p "$rt" "$out"
  : >"$TMP/nix-pin-18-$sig.log"
  started=$SECONDS
  LAUNCH=(python3 -I "$DRIVER" "$out/result" 1.5 "$sig" pid)
  run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$out" RUNNER_TEMP="$rt" RUNQUOTA_CI_LEASE=1 \
    NIX_PIN_LOG="$TMP/nix-pin-18-$sig.log" NIX_PIN_SLEEP=60 -- bash -c ': >"$PROBE_OUT/ran"'
  LAUNCH=()
  took=$((SECONDS - started))
  sleep 2
  nix18="$(cat "$TMP/nix-pin-18-$sig.log.pid" 2>/dev/null)"
  alive=no
  [ -z "$nix18" ] || ! kill -0 "$nix18" 2>/dev/null || alive=yes
  recorded=no
  if [ -e "$rt/dev-exec-lease.client" ] && [ -z "$(tr -d '\n' <"$rt/dev-exec-lease.client")" ]; then
    recorded=yes
  fi
  # 20 s: the 1.5 s delay, the pin client's 5 s grace, and room for a loaded
  # host; the stub build sleeps 60 s, so an unbounded wait still fails.
  if [ -n "$nix18" ] && [ "$alive" = no ] && [ ! -e "$out/ran" ] && [ "$took" -le 20 ] &&
    [ "$recorded" = yes ] && [ "$(cat "$out/result")" = "signal $signum" ]; then
    pass "$sig while the client is realised: dev-exec dies by it in ${took}s, no nix build remains, no client recorded"
  else
    fail "$sig during provisioning: nix pid='$nix18' alive=$alive took=${took}s recorded=$recorded result='$(cat "$out/result")' stderr='$(cat "$out/stderr")'"
    [ "$alive" = no ] || kill -KILL "$nix18" 2>/dev/null
  fi
done
# 18b. The job's next leased step, after the cancelled fetch: unleased at
#      once, with the notice, and no second fetch.
: >"$TMP/nix-pin-18b.log"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c18b" RUNNER_TEMP="$TMP/rt18-TERM" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-18b.log" NIX_PIN_SLEEP=60 -- bash -c ': >"$PROBE_OUT/ran"'
if [ "$status" = 0 ] && [ -e "$TMP/c18b/ran" ] && [ ! -s "$TMP/nix-pin-18b.log" ] &&
  grep -q "the RunQuota client could not be realised" "$TMP/c18b/stderr"; then
  pass "after a cancelled fetch the job's next leased step runs unleased without fetching again"
else
  fail "after a cancelled fetch: status=$status nix calls='$(cat "$TMP/nix-pin-18b.log")' stderr='$(cat "$TMP/c18b/stderr")'"
fi

# 22. The re-entry flag is internal: without the marker dev-exec passes in
#     its own environment, `dev-exec-lease --mcl-lease-started PATH CMD`
#     creates nothing and runs nothing.
mkdir -p "$TMP/c22"
status=0
env -i PATH="$PATH" "$TMP/nix/home/.local/bin/dev-exec-lease" --mcl-lease-started "$TMP/c22/claim" \
  bash -c ": >'$TMP/c22/ran'" 2>"$TMP/c22/stderr" || status=$?
if [ "$status" = 2 ] && [ ! -e "$TMP/c22/claim" ] && [ ! -e "$TMP/c22/ran" ]; then
  pass "the re-entry flag without dev-exec's own marker creates nothing and runs nothing"
else
  fail "re-entry flag: status=$status claim=$([ -e "$TMP/c22/claim" ] && echo yes || echo no) ran=$([ -e "$TMP/c22/ran" ] && echo yes || echo no)"
fi

# 19. Two first steps at once: one realisation (the build takes 2 s), two leases.
mkdir -p "$TMP/rt19"
: >"$TMP/nix-pin-19.log"
(run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c19a" RUNNER_TEMP="$TMP/rt19" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-19.log" NIX_PIN_OUT="$TMP/fake-pin" NIX_PIN_DELAY=2 -- make probe) &
step19a=$!
(run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c19b" RUNNER_TEMP="$TMP/rt19" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-19.log" NIX_PIN_OUT="$TMP/fake-pin" NIX_PIN_DELAY=2 -- make probe) &
step19b=$!
wait "$step19a" "$step19b"
builds19="$(grep -c ' build ' "$TMP/nix-pin-19.log")"
if [ "$builds19" = 1 ] && leased "$TMP/c19a" >/dev/null 2>&1 && leased "$TMP/c19b" >/dev/null 2>&1; then
  pass "two first steps started together: the client is realised once, both hold a lease"
else
  fail "concurrent first steps: builds=$builds19 stderr a='$(cat "$TMP/c19a/stderr")' b='$(cat "$TMP/c19b/stderr")'"
fi

# 20. Nothing to probe with: the notice says so.
mkdir -p "$TMP/exp-unprobed" "$TMP/rt20"
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in MCL_RUNQUOTA_CLIENT=* | MCL_RUNQUOTA_LEASE_STEPS=*) ;; *) printf '%s\n' "$line" ;; esac
done <"$TMP/exp/env" >"$TMP/exp-unprobed/env"
printf 'MCL_RUNQUOTA_UNPROBED=true\n' >>"$TMP/exp-unprobed/env"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-unprobed" "$TMP/c20" RUNNER_TEMP="$TMP/rt20" RUNQUOTA_CI_LEASE=1 -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c20/ran" ] && ! grep -q "no RunQuota daemon answered" "$TMP/c20/stderr" &&
  grep -q "could not tell whether a RunQuota daemon answers" "$TMP/c20/stderr"; then
  pass "nothing to probe with: the notice says whether a daemon answers could not be told"
else
  fail "unprobed notice: status=$status stderr='$(cat "$TMP/c20/stderr")'"
fi

# 21. A stale lock: the pid of a process that has ended.
mkdir -p "$TMP/rt21/dev-exec-lease.client.lock"
bash -c 'exit 0' &
dead=$!
wait "$dead"
printf '%s\n' "$dead" >"$TMP/rt21/dev-exec-lease.client.lock/pid"
: >"$TMP/nix-pin-21.log"
started=$SECONDS
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c21" RUNNER_TEMP="$TMP/rt21" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-21.log" NIX_PIN_OUT="$TMP/fake-pin" -- make probe
took=$((SECONDS - started))
if [ "$status" = 0 ] && [ "$took" -lt 20 ] && [ "$(grep -c ' build ' "$TMP/nix-pin-21.log")" = 1 ] &&
  leased "$TMP/c21" >/dev/null 2>&1 && [ ! -e "$TMP/rt21/dev-exec-lease.client.lock" ]; then
  pass "a lock left by a dead step is removed; the next step realises the client and is leased (${took}s)"
else
  fail "stale lock: status=$status took=${took}s builds='$(cat "$TMP/nix-pin-21.log")' stderr='$(cat "$TMP/c21/stderr")'"
fi
# 21b. A live holder that never finishes: the wait ends at the bound (2 s here).
mkdir -p "$TMP/rt21b/dev-exec-lease.client.lock"
sleep 60 &
holder21=$!
printf '%s\n' "$holder21" >"$TMP/rt21b/dev-exec-lease.client.lock/pid"
started=$SECONDS
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c21b" RUNNER_TEMP="$TMP/rt21b" RUNQUOTA_CI_LEASE=1 \
  MCL_RUNQUOTA_PIN_TIMEOUT=2 NIX_PIN_LOG="$TMP/nix-pin-21.log" NIX_PIN_OUT="$TMP/fake-pin" -- make probe
took=$((SECONDS - started))
kill "$holder21" 2>/dev/null
wait "$holder21" 2>/dev/null
if [ "$status" = 0 ] && [ "$took" -lt 15 ] && [ -e "$TMP/c21b/ran" ] && unleased "$TMP/c21b" 2>/dev/null &&
  grep -q "still realising the RunQuota client after the 2 s bound" "$TMP/c21b/stderr"; then
  pass "a live holder is waited for at most the bound; then the step runs unleased with a notice (${took}s)"
else
  fail "bounded wait: status=$status took=${took}s stderr='$(cat "$TMP/c21b/stderr")'"
fi

# 21c. A recorded pid that now names another live process (its start time
#      differs): the lock is stale. The holder's record is "pid start-time".
mkdir -p "$TMP/rt21c/dev-exec-lease.client.lock"
sleep 60 &
other21=$!
printf '%s\n%s\n' "$other21" "Thu Jan  1 00:00:00 1970" >"$TMP/rt21c/dev-exec-lease.client.lock/pid"
: >"$TMP/nix-pin-21c.log"
started=$SECONDS
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c21c" RUNNER_TEMP="$TMP/rt21c" RUNQUOTA_CI_LEASE=1 \
  NIX_PIN_LOG="$TMP/nix-pin-21c.log" NIX_PIN_OUT="$TMP/fake-pin" -- make probe
took=$((SECONDS - started))
kill "$other21" 2>/dev/null
wait "$other21" 2>/dev/null
if [ "$status" = 0 ] && [ "$took" -lt 20 ] && [ "$(grep -c ' build ' "$TMP/nix-pin-21c.log")" = 1 ] &&
  leased "$TMP/c21c" >/dev/null 2>&1; then
  pass "a recorded pid reused by another process (other start time) is stale: the next step realises the client (${took}s)"
else
  fail "pid reuse: status=$status took=${took}s builds='$(cat "$TMP/nix-pin-21c.log")' stderr='$(cat "$TMP/c21c/stderr")'"
fi

# 21d. The holder's start time must not depend on the step's environment: a
#      holder in UTC and the C locale, a waiter in another zone (a POSIX TZ
#      string, which needs no zoneinfo) and locale, the build taking 2 s.
waiter_locale=C.UTF-8
if locale -a 2>/dev/null | grep -qix 'de_DE.utf8'; then waiter_locale=de_DE.UTF-8; fi
mkdir -p "$TMP/rt21d"
: >"$TMP/nix-pin-21d.log"
(run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c21d-holder" RUNNER_TEMP="$TMP/rt21d" RUNQUOTA_CI_LEASE=1 \
  TZ=UTC LC_ALL=C NIX_PIN_LOG="$TMP/nix-pin-21d.log" NIX_PIN_OUT="$TMP/fake-pin" NIX_PIN_DELAY=2 -- make probe) &
holder21d=$!
for _ in $(seq 1 50); do
  [ -e "$TMP/rt21d/dev-exec-lease.client.lock/pid" ] && break
  sleep 0.1
done
(run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-pin" "$TMP/c21d-waiter" RUNNER_TEMP="$TMP/rt21d" RUNQUOTA_CI_LEASE=1 \
  TZ=JST-9 LC_ALL="$waiter_locale" NIX_PIN_LOG="$TMP/nix-pin-21d.log" NIX_PIN_OUT="$TMP/fake-pin" NIX_PIN_DELAY=2 -- make probe) &
waiter21d=$!
wait "$holder21d" "$waiter21d"
builds21d="$(grep -c ' build ' "$TMP/nix-pin-21d.log")"
if [ "$builds21d" = 1 ] && leased "$TMP/c21d-holder" >/dev/null 2>&1 && leased "$TMP/c21d-waiter" >/dev/null 2>&1; then
  pass "a holder and a waiter in different time zones and locales: the client is realised once ($waiter_locale)"
else
  fail "start time and environment: builds=$builds21d waiter stderr='$(cat "$TMP/c21d-waiter/stderr")'"
fi

# M1. The control: the nix wrapper running the command directly fails case 1.
mutant "$TMP/m1" action.yml '--command "\$lease_helper" "\$@"' '--command "\$@"'
M1_DEV_EXEC="$(install nix "$TMP/m1" "$TMP/nix-m1")" || fail "mutant install"
run_dev_exec "$M1_DEV_EXEC" "$TMP/exp" "$TMP/cM1" RUNQUOTA_CI_LEASE=1 -- make probe
if [ -e "$TMP/cM1/ran" ] && ! leased "$TMP/cM1" >/dev/null 2>&1; then
  pass "control: a wrapper that runs the command directly holds NO lease (case 1 is a real test)"
else
  fail "control: the mutant wrapper still passed case 1 (ran=$([ -e "$TMP/cM1/ran" ] && echo yes || echo no))"
fi

echo
if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s), $skips skipped"
  exit 1
fi
echo "all cases passed ($skips skipped)"

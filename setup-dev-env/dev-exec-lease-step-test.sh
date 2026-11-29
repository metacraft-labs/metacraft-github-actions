#!/usr/bin/env bash
#
# dev-exec-lease-step-test.sh — contract suite for the RunQuota CI lease that
# dev-exec takes for each step (dev-exec-lease.sh, installed by the two POSIX
# "Install dev-exec wrapper" steps of action.yml).
#
# WHAT IS BEING GUARDED
# ---------------------
# A CI step's command must hold a lease on the host's RunQuota daemon while it
# runs, in the job's session group and, where the host serves one, the `ci`
# reservation class; and it must still run, unleased and saying so, where no
# daemon can be had. Each case drives the real chain: the shipped export step
# (export-runquota-endpoint.sh) against a real private `runquotad` serving a
# `ci` class, then the wrapper the action's own install step generates, then
# the real `runquota jobserver`, then a real `make` recipe that reads the
# daemon's state from inside the lease.
#
# Cases:
#   1. nix flavor: `dev-exec make probe` holds a lease with stats key
#      ci/<repo>/make probe, in group ci/<owner>/<repo>/<run>.<attempt>/<job>,
#      class ci, and make receives the jobserver (MAKEFLAGS)
#   2. reprobuild flavor: the same through `repro exec`
#   3. the command's exit status passes through the lease
#   4. no daemon when setup-dev-env ran -> the command runs, unleased, with a
#      one-line notice
#   5. RUNQUOTA_CI_LEASE=0 -> unleased, with a notice
#   6. the daemon refuses the client at the step's time -> the jobserver warns
#      and the command runs unleased
#   7. a `repro` command is never wrapped (Reprobuild leases its own actions)
#   M. MUTANT: the nix wrapper with the command run directly (no lease helper)
#      must FAIL case 1, so case 1 is a real test of the wrapper.
#
# STAND-INS, AND WHY. `nix` and `repro` are replaced by stubs that implement
# only `nix develop ... --command CMD...` and `repro exec ROOT -- CMD...` by
# running CMD. What is tested is the generated wrapper, the lease helper, the
# jobserver and the daemon; a real `nix develop` needs a flake evaluation and
# a real `repro exec` a provisioned project, neither of which bears on where
# the lease is taken. Both are exercised for real elsewhere
# (test-nix-profile-lifetime.py, test-repro-wrapper-cwd.py). In case 7 a
# script named `repro` stands for the program the helper must not wrap; it is
# the command under the wrapper, not a stand-in for anything under test.
# Everything RunQuota-side is real: `runquotad`, `runquota jobserver`, and the
# `runquota` reads made from inside the recipe.
#
# Needs bash, python3, make, and the real `runquota` and `runquotad`
# (MCL_TEST_RUNQUOTA_BIN / MCL_TEST_RUNQUOTAD_BIN, default the ones on PATH).
# Without them every case is reported SKIPPED, never as a pass. Linux only for
# now: the daemon fixture's flags are Linux's.
# Run:  bash setup-dev-env/dev-exec-lease-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION="${HERE}/action.yml"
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
daemon_pid=""
cleanup() {
  # Stop only the daemon started here, only while the PID still names a process
  # under this suite's directory; never by name.
  if [ -n "$daemon_pid" ] && [ -r "/proc/$daemon_pid/cmdline" ] &&
    tr '\0' ' ' <"/proc/$daemon_pid/cmdline" | grep -qF -- "$TMP/"; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  rm -rf "${TMP:?}"
}
trap cleanup EXIT

# ---- The daemon: private, serving class ci --------------------------------
run_dir="$TMP/rq"
mkdir -m 700 "$run_dir"
SOCK="$run_dir/runquotad.sock"
CI_SOCK="$run_dir/class-ci.sock"
printf 'schema = "runquota.host-config.v1"\n[reservation.ci]\n' >"$run_dir/host.toml"
# A test-owned daemon is a private endpoint (RUNQUOTA_ENDPOINT_SCOPE): on a
# host with a RunQuota service the daemon and its clients otherwise refuse a
# rendezvous the service does not own.
RUNQUOTA_ENDPOINT_SCOPE=private "$rq_daemon" --socket "$SOCK" --host-config "$run_dir/host.toml" \
  --host-identity-file "$run_dir/host-id" --estimate-db "$run_dir/est.sqlite" --no-write-stats \
  --ambient-sample-interval-millis 0 --memory-pressure-source unavailable \
  --cpu-milli 2000 --memory-bytes 4294967296 >"$run_dir/daemon.log" 2>&1 &
daemon_pid="$!"
for _ in $(seq 1 200); do
  [ -S "$CI_SOCK" ] && break
  sleep 0.05
done
if [ ! -S "$CI_SOCK" ]; then
  fail "the private daemon did not serve class ci: $(cat "$run_dir/daemon.log")"
  exit 1
fi

REPO_ENV=(GITHUB_REPOSITORY=metacraft-labs/codetracer GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=3 GITHUB_JOB=build-linux)
GROUP="ci/metacraft-labs/codetracer/4242.3/build-linux"
KEY="ci/codetracer/make probe"

# ---- The export step, for real ---------------------------------------------
# export_env DIR SOCKETS: run the shipped export step; DIR/env is its
# $GITHUB_ENV.
export_env() {
  mkdir -p "$1"
  : >"$1/env"
  : >"$1/out"
  env -i PATH="$PATH" HOME="$1" GITHUB_ENV="$1/env" GITHUB_OUTPUT="$1/out" \
    MCL_RUNQUOTA_PIN_FILE= MCL_RUNQUOTA_BIN="$rq_cli" MCL_RUNQUOTA_HOST_SOCKETS="$2" \
    RUNQUOTA_ENDPOINT_SCOPE=private "${REPO_ENV[@]}" bash "$EXPORT" >"$1/log" 2>&1
}
export_env "$TMP/exp" "$SOCK"
export_env "$TMP/exp-none" "$TMP/no-such.sock"
has_env_line() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do [ "$line" = "$2" ] && return 0; done <"$1"
  return 1
}
if has_env_line "$TMP/exp/env" "RUNQUOTA_SOCKET=$CI_SOCK" && has_env_line "$TMP/exp/env" "MCL_RUNQUOTA_CLIENT=$rq_cli"; then
  pass "export step: class-ci.sock and the client are exported for dev-exec"
else
  fail "export step: $(cat "$TMP/exp/log" "$TMP/exp/env")"
fi

# ---- Stand-ins for nix and repro ---------------------------------------------
STUBS="$TMP/stubs"
mkdir -p "$STUBS"
cat >"$STUBS/nix" <<'EOS'
#!/usr/bin/env bash
# `nix develop [args] --command CMD...` -> CMD; nothing else.
[ "${1:-}" = develop ] || { echo "stub nix: only 'develop' is implemented" >&2; exit 90; }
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

# install FLAVOR ACTION_FILE DIR: run that flavor's real install step; prints
# the path of the generated dev-exec.
install() {
  local flavor="$1" action="$2" dir="$3"
  mkdir -p "$dir/home" "$dir/runner-temp" "$dir/consumer"
  : >"$dir/github-path"
  : >"$dir/github-env"
  step_body "Install dev-exec wrapper (${flavor})" "$action" >"$dir/install.sh"
  (cd "$dir/consumer" && env -i PATH="$STUBS:$PATH" HOME="$dir/home" RUNNER_OS=Linux \
    RUNNER_TEMP="$dir/runner-temp" GITHUB_PATH="$dir/github-path" GITHUB_ENV="$dir/github-env" \
    GITHUB_ACTION_PATH="$(dirname "$action")" MCL_CONSUMER_ROOT="$dir/consumer" \
    FLAKE_OVERRIDE_INPUTS= NIX_ATTR= NIX_DEVELOP_ARGS= bash "$dir/install.sh") >"$dir/install.log" 2>&1 || {
    echo "install of the ${flavor} wrapper failed: $(cat "$dir/install.log")" >&2
    return 1
  }
  local last="" line
  while IFS= read -r line || [ -n "$line" ]; do [ -n "$line" ] && last="$line"; done <"$dir/github-path"
  printf '%s/dev-exec' "$last"
}

NIX_DEV_EXEC="$(install nix "$ACTION" "$TMP/nix")" || fail "nix wrapper install"
REPRO_DEV_EXEC="$(install reprobuild "$ACTION" "$TMP/reprobuild")" || fail "reprobuild wrapper install"

# The recipe: a real make target that reads the daemon from inside the lease.
WORK="$TMP/work"
mkdir -p "$WORK"
# `.RECIPEPREFIX` (GNU make 3.82+) keeps tab characters out of this file.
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
  (cd "$WORK" && env -i PATH="$STUBS:$PATH" HOME="$TMP" RUNNER_OS=Linux \
    RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_MEMORY_CAP=none "${REPO_ENV[@]}" \
    RQ_READ="$rq_cli" PROBE_OUT="$out" "${ENV_ARGS[@]}" ${extra[@]+"${extra[@]}"} \
    "$wrapper" "$@") >"$out/stdout" 2>"$out/stderr" || status=$?
}

# leased OUT: did the recipe run inside a lease with KEY, in GROUP, class ci,
# with make holding the jobserver? Prints the reason when not.
leased() {
  python3 -I -c '
import json, sys
out, group, key = sys.argv[1:4]
leases = json.load(open(out + "/leases.json"))["leases"]
sessions = {s["id"]: s for s in json.load(open(out + "/sessions.json"))["sessions"]}
status = json.load(open(out + "/status.json"))
mine = [l for l in leases if l["command_stats_id"] == key]
assert mine, "no lease with stats key %r: %r" % (key, [l["command_stats_id"] for l in leases])
lease = mine[0]
assert lease["state"] == "running", lease["state"]
assert sessions[lease["session_id"]].get("session_group") == group, sessions[lease["session_id"]]
classes = {g["name"]: g.get("class") for g in status.get("session_groups", [])}
assert classes.get(group) == "ci", classes
flags = open(out + "/makeflags").read()
assert "--jobserver-auth=fifo:" in flags, flags
' "$1" "$GROUP" "$KEY"
}
unleased() { # unleased OUT: the recipe ran and held no lease under KEY
  python3 -I -c '
import json, sys
leases = json.load(open(sys.argv[1] + "/leases.json"))["leases"]
assert not [l for l in leases if l["command_stats_id"] == sys.argv[2]], leases
' "$1" "$KEY"
}

# 1. nix flavor.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c1" -- make probe
if [ "$status" = 0 ] && reason="$(leased "$TMP/c1" 2>&1)"; then
  pass "nix flavor: dev-exec make probe holds a lease in $GROUP, class ci, with the jobserver"
else
  fail "nix flavor lease: status=$status ${reason:-} stderr='$(cat "$TMP/c1/stderr")'"
fi

# 2. reprobuild flavor.
run_dev_exec "$REPRO_DEV_EXEC" "$TMP/exp" "$TMP/c2" -- make probe
if [ "$status" = 0 ] && reason="$(leased "$TMP/c2" 2>&1)"; then
  pass "reprobuild flavor: dev-exec make probe holds a lease in $GROUP, class ci, with the jobserver"
else
  fail "reprobuild flavor lease: status=$status ${reason:-} stderr='$(cat "$TMP/c2/stderr")'"
fi

# 3. The command's exit status passes through (make exits 2 on a failed recipe).
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c3" -- make fail
if [ "$status" = 2 ]; then
  pass "the command's exit status passes through the lease"
else
  fail "exit status: got $status, want 2; stderr='$(cat "$TMP/c3/stderr")'"
fi

# 4. No daemon answered when setup-dev-env ran. The recipe's own reads are
#    pointed at the daemon (RUNQUOTA_SOCKET for this run only), to show that no
#    lease was taken under the step's key.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp-none" "$TMP/c4" RUNQUOTA_SOCKET="$CI_SOCK" -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c4/ran" ] && unleased "$TMP/c4" 2>/dev/null &&
  has_env_line "$TMP/c4/stderr" "dev-exec: no RunQuota daemon answered when setup-dev-env ran; running make without a lease"; then
  pass "no daemon: the command runs unleased, with a one-line notice"
else
  fail "no daemon: status=$status stderr='$(cat "$TMP/c4/stderr")'"
fi

# 5. The workflow opts the step out.
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c5" RUNQUOTA_CI_LEASE=0 -- make probe
if [ "$status" = 0 ] && [ -e "$TMP/c5/ran" ] && unleased "$TMP/c5" 2>/dev/null &&
  has_env_line "$TMP/c5/stderr" "dev-exec: RUNQUOTA_CI_LEASE=0: running make without a RunQuota lease"; then
  pass "RUNQUOTA_CI_LEASE=0: the command runs unleased, with a notice"
else
  fail "opt-out: status=$status stderr='$(cat "$TMP/c5/stderr")'"
fi

# 6. The daemon refuses the client at the step's time (the socket's mode no
#    longer lets this account connect): the jobserver warns, the command runs.
chmod 0400 "$CI_SOCK"
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c6" RQ_READ="$TMP/stubs/no-read" -- make -i probe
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
run_dev_exec "$NIX_DEV_EXEC" "$TMP/exp" "$TMP/c7" -- "$WORK/repro" build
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

# M. The control: the nix wrapper running the command directly fails case 1.
python3 -I -c '
import sys
text = open(sys.argv[1]).read()
old = "--command \"\\$lease_helper\" \"\\$@\""
assert text.count(old) == 1, "mutate: the nix wrapper line to replace is not in action.yml"
open(sys.argv[2], "w").write(text.replace(old, "--command \"\\$@\""))
' "$ACTION" "$TMP/mutant-action.yml" || {
  fail "mutate: could not build the mutant"
  exit 1
}
cp "$HERE/dev-exec-lease.sh" "$TMP/dev-exec-lease.sh"
MUTANT_DEV_EXEC="$(install nix "$TMP/mutant-action.yml" "$TMP/nix-mutant")" || fail "mutant install"
run_dev_exec "$MUTANT_DEV_EXEC" "$TMP/exp" "$TMP/cM" -- make probe
if [ -e "$TMP/cM/ran" ] && ! leased "$TMP/cM" >/dev/null 2>&1; then
  pass "control: a wrapper that runs the command directly holds NO lease (case 1 is a real test)"
else
  fail "control: the mutant wrapper still passed case 1 (ran=$([ -e "$TMP/cM/ran" ] && echo yes || echo no))"
fi

echo
if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s), $skips skipped"
  exit 1
fi
echo "all cases passed ($skips skipped)"

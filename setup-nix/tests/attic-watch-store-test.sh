#!/usr/bin/env bash
# attic-watch-store-test.sh — contract suite for the "Start Attic watch-store"
# step of setup-nix/action.yml: the Attic login it makes belongs to the job,
# and nothing under $HOME holds the cache token once the action has run.
#
# WHAT IS BEING GUARDED
# ---------------------
# attic-client keeps its login, token included, in
# $XDG_CONFIG_HOME/attic/config.toml, which is ~/.config/attic/config.toml
# when XDG_CONFIG_HOME is unset. On the persistent self-hosted runners $HOME
# outlives the job, so a login made there left the token that uploads to the
# organisation's cache on disk for every later job on the host, including
# jobs that were never given it. The other credentials setup-nix installs are
# in the job's credential directory under RUNNER_TEMP (MCL_JOB_CREDENTIALS_DIR),
# which the runner empties when the job ends. The Attic login is kept there
# too, by `attic login` and for `watch-store`, which reads it.
#
# The step's `run:` body is taken from the real action.yml and run the way the
# runner runs a `shell: bash` step, with the REAL attic-client (the package
# `nixpkgs#attic-client` names) behind a stand-in `nix` that does what
# `nix shell INSTALLABLE -c CMD...` does: put the package's bin first on PATH
# and exec CMD. The stand-in also logs the XDG_CONFIG_HOME nix itself ran with.
# A loopback origin journals the Authorization header of every request, so
# what watch-store found is observed on the wire, not inferred from a file.
#
# Cases (each run starts from an empty $HOME and a fresh RUNNER_TEMP):
#   linux        the step succeeds; no file under $HOME holds the token; the
#                login is a mode-600 file in the job's credential directory;
#                watch-store sends the cache that token; nix runs with the
#                XDG_CONFIG_HOME the job gave it, because nix reads its user
#                nix.conf from $XDG_CONFIG_HOME/nix and the one setup-nix
#                wrote (flakes, the job's cache credential) is under $HOME.
#   linux-xdg    the same, with XDG_CONFIG_HOME inherited and naming a
#                directory under $HOME, as a runner host may set it.
#   macos        no watch-store; the login is the job's all the same, and the
#                push command the notice gives reaches the cache with it.
#   no-cred-dir  without the job's credential directory the step fails; it
#                does not log in under $HOME instead.
# and the step runs after "Configure Nix authentication", which creates that
# directory.
#
# POSITIVE CONTROL: the real attic, run without XDG_CONFIG_HOME, logs in under
# $HOME, and the search this suite uses finds the token there.
# NEGATIVE CONTROLS: mutants of the step, each with one line changed, must fail
# the case that depends on that line. A line `mutate` cannot find is reported
# as a failure, so a control that stopped mutating cannot pass.
#
# Needs bash, python3, coreutils and Nix to realise nixpkgs#attic-client
# (SETUP_NIX_TEST_ATTIC_CLIENT may name an attic-client store path instead).
# Every request goes to the loopback origin.
#
# Run:  bash setup-nix/tests/attic-watch-store-test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
action="$here/../action.yml"
work="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null; fi
  rm -rf "$work"
}
trap cleanup EXIT

fails=0 rc=0 out="" why=""
pass() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*"
  fails=$((fails + 1))
}
abort() {
  echo "ABORT: $*" >&2
  exit 2
}

# The attic-client the step's `nix shell nixpkgs#attic-client` runs.
client="${SETUP_NIX_TEST_ATTIC_CLIENT:-}"
if [ -z "$client" ]; then
  client="$(nix build --no-link --print-out-paths nixpkgs#attic-client)" ||
    abort "could not realise nixpkgs#attic-client; SETUP_NIX_TEST_ATTIC_CLIENT may name an attic-client store path"
fi
attic_bin=""
for out in $client; do
  if [ -x "$out/bin/attic" ]; then
    attic_bin="$out/bin"
    break
  fi
done
[ -n "$attic_bin" ] || abort "no bin/attic in $client"

mkdir "$work/bin"
cat >"$work/bin/nix" <<'SH'
#!/usr/bin/env bash
# Stand-in for `nix shell INSTALLABLE... -c CMD ARGS...`, the one nix command
# the step runs. Logs nix's own arguments (not CMD's: the login's carry the
# token) and the XDG_CONFIG_HOME nix ran with, then does what nix shell does:
# puts the package's bin first on PATH and execs CMD.
set -euo pipefail
if [ "${1:-}" != shell ]; then
  echo "stand-in nix: unexpected command: nix ${1:-}" >&2
  exit 2
fi
own=()
while [ "$#" -gt 0 ] && [ "$1" != -c ] && [ "$1" != --command ]; do
  own+=("$1")
  shift
done
if [ "$#" -lt 2 ]; then
  echo "stand-in nix: no command after -c" >&2
  exit 2
fi
shift
printf '%s | XDG_CONFIG_HOME=%s\n' "${own[*]}" "${XDG_CONFIG_HOME-<unset>}" >>"$STAND_IN_NIX_LOG"
PATH="$STAND_IN_ATTIC_BIN:$PATH" exec "$@"
SH
chmod +x "$work/bin/nix"

# The cache: journals "<method> <path>\t<Authorization, or ->" for every
# request and answers 404, which ends an attic command after its first one.
cat >"$work/origin.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

JOURNAL = sys.argv[1]


class Origin(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self):
        auth = self.headers.get("Authorization", "-")
        with open(JOURNAL, "a", encoding="utf-8") as journal:
            journal.write("%s %s\t%s\n" % (self.command, self.path, auth))
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = answer


server = ThreadingHTTPServer(("127.0.0.1", 0), Origin)
print(server.server_address[1], flush=True)
server.serve_forever()
PY
: >"$work/journal"
python3 "$work/origin.py" "$work/journal" >"$work/port" 2>"$work/origin.err" &
server_pid=$!
for _ in $(seq 1 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
[ -s "$work/port" ] || abort "the loopback origin did not start: $(cat "$work/origin.err")"
endpoint="http://127.0.0.1:$(cat "$work/port")/"

# The step's run: body as the runner hands it to bash: the block under
# `run: |`, less its eight columns of indentation.
step="$work/step.sh"
awk '
  $0 == "    - name: Start Attic watch-store" { in_step = 1; next }
  in_step && /^    - name: / { exit }
  in_step && $0 == "      run: |" { in_body = 1; next }
  in_body && $0 != "" && substr($0, 1, 8) != "        " { exit }
  in_body { print substr($0, 9) }
' "$action" >"$step" || abort "could not read $action"
grep -q 'watch-store' "$step" || abort "no run: body for 'Start Attic watch-store' in $action"

n=0
# runner <case>: a fresh runner for one run of a case. Sets dir, home, temp,
# cred (the job's credential directory, as "Configure Nix authentication"
# leaves it: mode 700 under RUNNER_TEMP), and a token and a cache name that no
# other run uses.
runner() {
  n=$((n + 1))
  dir="$work/$1.$n"
  home="$dir/home"
  temp="$dir/runner-temp"
  mkdir -p "$home" "$temp"
  cred="$(mktemp -d "$temp/mcl-job-credentials.XXXXXXXX")"
  chmod 700 "$cred"
  token="fixture-attic-token-$1-$n"
  cache="cache-$1-$n"
}

# run_step <step file> [VAR=value...]: run the step as the runner runs a
# `shell: bash` step, with only what the step reads in its environment.
# Leaves $rc and $out.
run_step() {
  local script="$1"
  shift
  rc=0
  out="$(cd "$dir" && env -i PATH="$work/bin:$PATH" HOME="$home" RUNNER_TEMP="$temp" \
    STAND_IN_NIX_LOG="$dir/nix.log" STAND_IN_ATTIC_BIN="$attic_bin" \
    ATTIC_TOKEN="$token" ATTIC_CACHE="$cache" ATTIC_ENDPOINT="$endpoint" "$@" \
    bash --noprofile --norc -eo pipefail "$script" 2>&1)" || rc=$?
  : >>"$dir/nix.log"
}

# Let the watch-store the run started, if any, finish (the origin's 404 ends
# it), and stop it if it is still running after ten seconds.
stop_watch_store() {
  local pid _
  [ -s "$temp/attic-watch-store.pid" ] || return 0
  pid="$(cat "$temp/attic-watch-store.pid")"
  for _ in $(seq 1 100); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  kill "$pid" 2>/dev/null
  return 0
}

# wire: the Authorization header the first request for $cache arrived with,
# waiting up to 60 seconds for it.
wire() {
  local line _
  for _ in $(seq 1 600); do
    line="$(grep -m1 -F "/$cache"$'\t' "$work/journal")"
    if [ -n "$line" ]; then
      printf '%s\n' "${line#*$'\t'}"
      return 0
    fi
    sleep 0.1
  done
  return 1
}

succeeded() {
  [ "$rc" -eq 0 ] && return 0
  why="the step exited $rc"
  return 1
}

no_token_under_home() {
  local leaked
  leaked="$(grep -rlF -- "$token" "$home")"
  [ -z "$leaked" ] && return 0
  why="\$HOME holds the token: $leaked"
  return 1
}

# The token is nowhere under $HOME, and the login holding it is a mode-600 file
# in the job's credential directory.
login_is_the_jobs() {
  local held f
  no_token_under_home || return 1
  held="$(grep -rlF -- "$token" "$cred")"
  if [ -z "$held" ]; then
    why="no file in the job's credential directory holds the Attic login"
    return 1
  fi
  for f in $held; do
    if [ -z "$(find "$f" -prune -perm 600)" ]; then
      why="the Attic login $f is not mode 600"
      return 1
    fi
  done
}

# sends_the_token <who>: the first request for $cache carried the job's token
# as a bearer credential. The scheme is case-insensitive; attic writes it in
# lower case.
sends_the_token() {
  local auth
  if ! auth="$(wire)"; then
    why="$1 sent the cache nothing within 60s"
    return 1
  fi
  case "$auth" in
  [Bb][Ee][Aa][Rr][Ee][Rr]" $token") return 0 ;;
  esac
  why="$1 sent the cache '$auth', not the job's token"
  return 1
}

# nix_ran_with <XDG_CONFIG_HOME, or <unset>> <runs>: nix ran <runs> times, each
# time with that XDG_CONFIG_HOME.
nix_ran_with() {
  local line runs=0
  while IFS= read -r line; do
    runs=$((runs + 1))
    if [ "${line##* | }" != "XDG_CONFIG_HOME=$1" ]; then
      why="nix ran with ${line##* | }, not XDG_CONFIG_HOME=$1: $line"
      return 1
    fi
  done <"$dir/nix.log"
  [ "$runs" -eq "$2" ] && return 0
  why="nix ran $runs time(s), not $2"
  return 1
}

case_linux() {
  runner linux
  run_step "$1" RUNNER_OS=Linux MCL_JOB_CREDENTIALS_DIR="$cred"
  succeeded && login_is_the_jobs || return 1
  if ! sends_the_token watch-store; then
    why="$why; its log: $(cat "$temp/attic-watch-store.log" 2>/dev/null)"
    return 1
  fi
  nix_ran_with '<unset>' 2
}

case_linux_xdg() {
  runner linux-xdg
  run_step "$1" RUNNER_OS=Linux MCL_JOB_CREDENTIALS_DIR="$cred" XDG_CONFIG_HOME="$home/.config"
  succeeded && login_is_the_jobs || return 1
  if ! sends_the_token watch-store; then
    why="$why; its log: $(cat "$temp/attic-watch-store.log" 2>/dev/null)"
    return 1
  fi
  nix_ran_with "$home/.config" 2
}

case_macos() {
  local cmd
  runner macos
  run_step "$1" RUNNER_OS=macOS MCL_JOB_CREDENTIALS_DIR="$cred"
  succeeded && login_is_the_jobs && nix_ran_with '<unset>' 1 || return 1
  if [ -e "$temp/attic-watch-store.pid" ]; then
    why="watch-store was started on macOS"
    return 1
  fi
  # The push command the notice gives, run the way a later step would run it:
  # same job (HOME, MCL_JOB_CREDENTIALS_DIR), attic on PATH.
  cmd="$(printf '%s\n' "$out" | sed -n "s/^::notice::.* push built paths with '\([^']*\)'.*/\1/p")"
  if [[ $cmd != *"attic push $cache <paths>"* ]]; then
    why="the notice gives no 'attic push $cache <paths>' command"
    return 1
  fi
  cmd="${cmd/<paths>/${attic_bin%/bin}}"
  (cd "$dir" && env -i PATH="$attic_bin:$PATH" HOME="$home" MCL_JOB_CREDENTIALS_DIR="$cred" \
    bash --noprofile --norc -c "$cmd") >"$dir/push.log" 2>&1
  sends_the_token "the notice's '$cmd'" && return 0
  why="$why: $(cat "$dir/push.log")"
  return 1
}

case_no_cred_dir() {
  runner no-cred-dir
  run_step "$1" RUNNER_OS=Linux
  no_token_under_home || return 1
  if [ "$rc" -eq 0 ]; then
    why="the step succeeded"
    return 1
  fi
  [[ $out == *"::error::"*MCL_JOB_CREDENTIALS_DIR* ]] && return 0
  why="the failure does not name MCL_JOB_CREDENTIALS_DIR"
  return 1
}

mutate() { # mutate <line> <changed to>: a copy of the step with that line changed
  local from="$1" to="$2" dst found=0 line
  dst="$(mktemp "$work/mutant.XXXXXX")"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$from" ]; then
      printf '%s\n' "$to"
      found=1
    else
      printf '%s\n' "$line"
    fi
  done <"$step" >"$dst"
  [ "$found" -eq 1 ] && printf '%s\n' "$dst"
}

check() { # check <case> <description>
  why=""
  if "$1" "$step"; then
    pass "$2"
  else
    fail "$2: $why"
    printf '%s\n' "$out" | sed 's/^/    | /'
  fi
  stop_watch_store
}

control() { # control <case> <description> <line> <changed to>
  local mutant
  if ! mutant="$(mutate "$3" "$4")"; then
    fail "negative control: $2 — the step has no line '$3' to change"
    return
  fi
  why=""
  if "$1" "$mutant"; then
    fail "negative control: $2 — $1 still passes with that line changed"
  else
    pass "negative control: $2 ($why)"
  fi
  stop_watch_store
}

# Positive control: attic's own default is under $HOME, and the search sees it.
runner control
env -i PATH="$PATH" HOME="$home" "$attic_bin/attic" login --set-default ci "$endpoint" "$token" >"$dir/login.log" 2>&1
if [ -n "$(grep -rlF -- "$token" "$home")" ]; then
  pass "positive control: attic run without XDG_CONFIG_HOME logs in under \$HOME, where the search finds the token"
else
  fail "positive control: attic run without XDG_CONFIG_HOME logs in under \$HOME, where the search finds the token"
  sed 's/^/    | /' "$dir/login.log"
fi

check case_linux "Linux: nothing under \$HOME holds the token; the login is a mode-600 file in the job's credential directory; watch-store sends it; nix keeps the job's XDG_CONFIG_HOME"
check case_linux_xdg "Linux, XDG_CONFIG_HOME inherited and under \$HOME: the same"
check case_macos "macOS: no watch-store; the login is the job's, and the notice's push command reaches the cache with it"
check case_no_cred_dir "no job credential directory: the step fails, and nothing under \$HOME holds the token"

order="$(grep -E '^    - name: (Configure Nix authentication|Start Attic watch-store)$' "$action" | tr '\n' '|')"
if [ "$order" = "    - name: Configure Nix authentication|    - name: Start Attic watch-store|" ]; then
  pass "action.yml starts watch-store after Configure Nix authentication creates the credential directory"
else
  fail "action.yml starts watch-store after Configure Nix authentication creates the credential directory"
  printf '%s\n' "$order" | sed 's/^/    | /'
fi

control case_linux "attic runs with the job's credential directory as XDG_CONFIG_HOME" \
  'attic=(nix shell --accept-flake-config nixpkgs#attic-client -c env "XDG_CONFIG_HOME=$cred_dir" attic)' \
  'attic=(nix shell --accept-flake-config nixpkgs#attic-client -c attic)'
control case_linux "only attic, not nix, runs with that XDG_CONFIG_HOME" \
  'attic=(nix shell --accept-flake-config nixpkgs#attic-client -c env "XDG_CONFIG_HOME=$cred_dir" attic)' \
  'attic=(env "XDG_CONFIG_HOME=$cred_dir" nix shell --accept-flake-config nixpkgs#attic-client -c attic)'
control case_no_cred_dir "the step stops when there is no job credential directory" \
  '  exit 1' \
  '  :'

echo
if [ "$fails" -ne 0 ]; then
  echo "$fails failure(s)"
  exit 1
fi
echo "all attic-watch-store cases and controls passed"

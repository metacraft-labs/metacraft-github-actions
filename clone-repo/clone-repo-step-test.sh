#!/usr/bin/env bash
#
# clone-repo-step-test.sh — contract suite for the `submodules` input of
# clone-repo/action.yml.
#
# WHAT IS BEING GUARDED
# ---------------------
# The step used to treat every `submodules` value but the exact string "true"
# as "no submodules", and said nothing. io-mon's downstream workflow passed
# "recursive"; codetracer was cloned without its submodules, the step reported
# success, and the failure surfaced only later, in a consumer that evaluated
# the flake with `?submodules=1` (codetracer job 145878744009). The input now
# takes "true" or "false" and refuses anything else, before anything runs.
#
#   1. "true": the clone has the submodule, and the nested one inside it.
#   2. "false": the clone has neither, and the step succeeds.
#   3. Any other value ("recursive", "True", "yes", "1", "", " true", and a
#      value with a newline): the step fails with an `::error::` naming both
#      accepted values and the value it got, and the server saw NO request:
#      nothing was fetched and no clone folder was made.
#   4. The declared default is still "false".
# NEGATIVE CONTROL: case 3's "recursive" is repeated against a MUTANT of the
# step without the check, and must reproduce the defect there (exit 0, no
# submodule). `mutate` aborts when the text it removes is not there, so the
# control cannot silently stop mutating.
#
# HOW THE STEP IS RUN
# -------------------
# The step's `run: |` body is EXTRACTED from action.yml at test time and run
# with bash; it is not copied here, so what is tested is what ships. The body
# reads only environment variables (the `${{ }}` expressions are all in its
# `env:`), so the suite sets those, and it fails if the body ever grows an
# expression of its own, or the `env:` stops passing one the body reads.
#
# NO MOCKS. The real scoped-git-auth.sh, the real authenticated-clone.sh, real
# git, a real git server over HTTP on loopback (git-auth/git-http-auth-server.py,
# the server git-auth/authenticated-clone-test.sh uses), real nested
# submodules. The only test knob is GIT_AUTH_URL_BASE, which scoped-git-auth.sh
# accepts for loopback only. The token is a constant that authenticates nothing
# but this suite's own server.
#
# Run: bash clone-repo/clone-repo-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ACTION="$HERE/action.yml"
SERVER="$ROOT/git-auth/git-http-auth-server.py"
TEST_PYTHON="${MCL_TEST_PYTHON_EXECUTABLE:-python3}"

for f in "$ACTION" "$SERVER" "$ROOT/git-auth/scoped-git-auth.sh" "$ROOT/git-auth/authenticated-clone.sh"; do
  [[ -f $f ]] || {
    echo "clone-repo-step-test: cannot find $f" >&2
    exit 2
  }
done

PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "ok   $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "FAIL $1"
  [[ -n ${2:-} ]] && echo "     $2"
}
check() { # <desc> <actual> <expected>
  if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi
}
contains() { # <desc> <haystack> <needle>
  case "$2" in
  *"$3"*) ok "$1" ;;
  *) bad "$1" "did not contain [$3]" ;;
  esac
}

TMPROOT="$(mktemp -d)" && [[ -d $TMPROOT ]] || {
  echo "clone-repo-step-test: mktemp -d failed" >&2
  exit 2
}
SRV_PID=""
cleanup() {
  # By the PID this suite recorded, never by name: these suites run on shared
  # runners carrying other people's jobs.
  [[ -n $SRV_PID ]] && kill "$SRV_PID" 2>/dev/null
  rm -rf "$TMPROOT"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. The step body, from action.yml.
# ---------------------------------------------------------------------------
# The lines after the one `run: |` key, while they are indented deeper than
# it; the common indentation is removed.
extract_body() { # <action.yml> -> the body on stdout
  local file="$1" line key_indent="" in_body=0 strip=""
  while IFS= read -r line || [[ -n $line ]]; do
    if ((in_body)); then
      if [[ -n ${line//[[:space:]]/} ]]; then
        local lead="${line%%[![:space:]]*}"
        ((${#lead} > key_indent)) || break
        [[ -n $strip ]] || strip="$lead"
      fi
      printf '%s\n' "${line#"$strip"}"
    elif [[ $line =~ ^([[:space:]]*)run:\ \|[[:space:]]*$ ]]; then
      key_indent=${#BASH_REMATCH[1]}
      in_body=1
    fi
  done <"$file"
}
BODY="$TMPROOT/body.sh"
extract_body "$ACTION" >"$BODY"
[[ -s $BODY ]] && bash -n "$BODY" || {
  echo "clone-repo-step-test: no valid 'run: |' body found in $ACTION" >&2
  exit 2
}
if grep -qF '${{' "$BODY"; then
  echo "clone-repo-step-test: the run body uses a \${{ }} expression; this suite sets only the step's env:" >&2
  exit 2
fi
for _v in GH_TOKEN CLONE_REPO CLONE_REF CLONE_PATH CLONE_SUBMODULES GIT_AUTH_DIR; do
  grep -qE "^        ${_v}: " "$ACTION" || {
    echo "clone-repo-step-test: $ACTION no longer passes '${_v}' in the step's env:" >&2
    exit 2
  }
done

# 4. The default.
# The `default:` line inside the `submodules:` input, however long its
# description grows.
default_line="$(awk '/^  [a-z-]+:/ { inside = ($0 ~ /^  submodules:/) }
  inside && /^    default:/ { print; exit }' "$ACTION")"
check 'the declared default of submodules is "false"' "$default_line" '    default: "false"'

# ---------------------------------------------------------------------------
# 2. Fixtures: a host repository with a submodule, which has one of its own.
# ---------------------------------------------------------------------------
TOKEN="ghs_TESTONLYnotarealtoken0000000000000000"
printf '%s' "$TOKEN" >"$TMPROOT/token"
SRV="$TMPROOT/srv"
mkdir -p "$SRV/metacraft-labs"
SANDBOX="$TMPROOT/home"
mkdir -p "$SANDBOX"
# The machine's git configuration stays out of every git call of this suite.
sandboxed() {
  env HOME="$SANDBOX" XDG_CONFIG_HOME="$SANDBOX/.config" GIT_CONFIG_NOSYSTEM=1 \
    GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null \
    GIT_TERMINAL_PROMPT=0 GIT_CEILING_DIRECTORIES="$TMPROOT" "$@"
}
git_q() { sandboxed git "$@" >/dev/null 2>&1; }

mk_repo() { # <bare> [<gitmodules> <path> <sha>] -> commit
  local bare="$1" gm="${2:-}" sub_path="${3:-}" sub_sha="${4:-}"
  local work="$TMPROOT/build/${bare//\//_}"
  git_q init --bare -b main "$SRV/$bare"
  mkdir -p "$work"
  git_q -C "$work" init -b main .
  printf 'content of %s\n' "$bare" >"$work/README"
  git_q -C "$work" add README
  if [[ -n $gm ]]; then
    printf '%s' "$gm" >"$work/.gitmodules"
    git_q -C "$work" add .gitmodules
    # The URL in .gitmodules is a github.com URL, so `submodule add` cannot
    # make the gitlink; the index entry is written directly.
    git_q -C "$work" update-index --add --cacheinfo "160000,$sub_sha,$sub_path"
  fi
  git_q -C "$work" -c user.name=t -c user.email=t@t commit --no-gpg-sign -qm init
  git_q -C "$work" push "$SRV/$bare" main
  sandboxed git -C "$work" rev-parse HEAD
}
DEEP_SHA="$(mk_repo metacraft-labs/deep.git)"
MID_SHA="$(mk_repo metacraft-labs/mid.git \
  '[submodule "deep"]
  path = deep
  url = ssh://git@github.com/metacraft-labs/deep.git
' deep "$DEEP_SHA")"
HOST_SHA="$(mk_repo metacraft-labs/host.git \
  '[submodule "libs/mid"]
  path = libs/mid
  url = git@github.com:metacraft-labs/mid.git
' libs/mid "$MID_SHA")"
[[ $HOST_SHA =~ ^[0-9a-f]{40}$ ]] || {
  echo "clone-repo-step-test: fixture repositories were not made" >&2
  exit 2
}

# ---------------------------------------------------------------------------
# 3. The server (loopback, credential required under /metacraft-labs/).
# ---------------------------------------------------------------------------
JOURNAL="$TMPROOT/journal"
: >"$JOURNAL"
"$TEST_PYTHON" "$SERVER" --root "$SRV" --journal "$JOURNAL" \
  --auth-prefix=/metacraft-labs/ --auth-file "$TMPROOT/token" \
  >"$TMPROOT/port" 2>"$TMPROOT/server.err" </dev/null &
SRV_PID=$!
for _ in $(seq 1 100); do
  [[ -s $TMPROOT/port ]] && break
  sleep 0.1
done
PORT=""
read -r _tag PORT _extra <"$TMPROOT/port" 2>/dev/null
[[ ${_tag:-} == PORT && -z ${_extra:-} && $PORT =~ ^[0-9]{1,5}$ ]] || {
  echo "clone-repo-step-test: server did not start" >&2
  cat "$TMPROOT/server.err" >&2
  exit 2
}
BASE="http://127.0.0.1:${PORT}/"

# run_step <body> <submodules value> <dest> -> sets RC and OUT
run_step() {
  local body="$1" value="$2" dest="$3"
  OUT="$TMPROOT/out.$RANDOM"
  RC=0
  sandboxed env GH_TOKEN="$TOKEN" CLONE_REPO=metacraft-labs/host \
    CLONE_REF="$HOST_SHA" CLONE_PATH="$dest" CLONE_SUBMODULES="$value" \
    GIT_AUTH_DIR="$ROOT/git-auth" GIT_AUTH_URL_BASE="$BASE" \
    bash "$body" >"$OUT" 2>&1 </dev/null || RC=$?
}
requests() { wc -l <"$JOURNAL" | tr -d ' '; }

# ---------------------------------------------------------------------------
# Case 1: "true".
# ---------------------------------------------------------------------------
run_step "$BODY" true "$TMPROOT/c-true"
check '"true": the step succeeds' "$RC" 0
check '"true": the submodule is there' "$(cat "$TMPROOT/c-true/libs/mid/README" 2>/dev/null)" 'content of metacraft-labs/mid.git'
check '"true": the nested submodule is there' "$(cat "$TMPROOT/c-true/libs/mid/deep/README" 2>/dev/null)" 'content of metacraft-labs/deep.git'
[[ $RC == 0 ]] || sed 's/^/     | /' "$OUT"
# Anti-vacuity for case 3's "the server saw no request": the journal does see
# a clone.
if (($(wc -l <"$JOURNAL") > 0)); then ok '"true": the server journal records the clone'; else bad '"true": the server journal records the clone' 'empty journal'; fi

# ---------------------------------------------------------------------------
# Case 2: "false".
# ---------------------------------------------------------------------------
run_step "$BODY" false "$TMPROOT/c-false"
check '"false": the step succeeds' "$RC" 0
check '"false": the host is cloned' "$(cat "$TMPROOT/c-false/README" 2>/dev/null)" 'content of metacraft-labs/host.git'
check '"false": no submodule content' "$(ls -A "$TMPROOT/c-false/libs/mid" 2>/dev/null)" ''

# ---------------------------------------------------------------------------
# Case 3: every other value is refused before anything runs.
# ---------------------------------------------------------------------------
n=0
for value in recursive True yes 1 '' ' true' $'true\nfalse'; do
  n=$((n + 1))
  before="$(requests)"
  run_step "$BODY" "$value" "$TMPROOT/c-bad-$n"
  shown="$(printf '%q' "$value")"
  check "$shown: the step fails" "$RC" 1
  contains "$shown: the error names both accepted values" "$(cat "$OUT")" "::error::clone-repo: 'submodules' must be 'true' or 'false'"
  contains "$shown: the error names the value it got" "$(cat "$OUT")" "(got '${value%%$'\n'*}"
  check "$shown: the server saw no request" "$(requests)" "$before"
  check "$shown: no clone folder was made" "$([[ -e $TMPROOT/c-bad-$n ]] && echo made || echo none)" none
done

# ---------------------------------------------------------------------------
# Negative control: the step without the check reproduces the defect.
# ---------------------------------------------------------------------------
mutate() { # <in> <out>: drop the check; abort if it is not there
  local in="$1" out="$2"
  "$TEST_PYTHON" -I -B - "$in" "$out" <<'EOF' || exit 2
import re, sys
src = open(sys.argv[1]).read()
new, n = re.subn(r'case "\$\{CLONE_SUBMODULES\}" in\n.*?\nesac\n', '', src, flags=re.S)
if n != 1:
    sys.exit("mutate: the submodules check is not in the body (found %d)" % n)
open(sys.argv[2], "w").write(new)
EOF
}
MUTANT="$TMPROOT/mutant.sh"
mutate "$BODY" "$MUTANT"
run_step "$MUTANT" recursive "$TMPROOT/c-mutant"
check 'control: without the check, "recursive" passes' "$RC" 0
check 'control: ...and clones no submodule (the defect)' "$(ls -A "$TMPROOT/c-mutant/libs/mid" 2>/dev/null)" ''

echo
echo "clone-repo-step-test: $PASS passed, $FAIL failed"
[[ $FAIL == 0 ]]

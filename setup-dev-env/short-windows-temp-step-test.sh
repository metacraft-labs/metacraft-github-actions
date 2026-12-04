#!/usr/bin/env bash
#
# short-windows-temp-step-test.sh — contract suite for short-windows-temp.sh
# and the setup-dev-env step that runs it.
#
# WHAT IS BEING GUARDED
# ---------------------
# On the self-hosted Windows runners TEMP is the NetworkService profile's
# 60-character directory, and a maturin sdist build under it asked link.exe
# for a 266-character path (LNK1104). setup-dev-env exports TEMP and TMP as
# `<RUNNER_TEMP>\t` for every later step, on Windows only.
#
# CASES
# -----
#   1. the runner's RUNNER_TEMP    -> exit 0; GITHUB_ENV holds exactly
#                                     TEMP=<RUNNER_TEMP>\t and TMP=<same>;
#                                     the directory exists
#   2. the failing link path, rebased onto that TEMP, is under MAX_PATH (260)
#      with at least 20 characters to spare
#   3. RUNNER_TEMP unset           -> exit 1, GITHUB_ENV untouched
#   4. cygpath missing             -> exit 1 naming cygpath, GITHUB_ENV untouched
#   5. action.yml runs the script from a step gated on runner.os == 'Windows'
#
# NEGATIVE CONTROLS
# -----------------
# Cases 1 and 4 are each paired with a MUTANT of the shipped script with one
# line changed, and the suite requires the case to FAIL against it. Mutants are
# made by exact-line replacement, and `mutate` aborts if the line is not there.
#
# STAND-IN
# --------
# `cygpath` is Git for Windows' converter between `C:\x` and `/c/x`. Off
# Windows a stub does the same two conversions for drive paths, so the script
# runs unchanged with the runner's real RUNNER_TEMP spelling, and the
# directory is created under a scratch root that stands in for `/c`.
#
# No network. Stock runner: bash and coreutils.
#
# Run:  bash setup-dev-env/short-windows-temp-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/short-windows-temp.sh"
ACTION="${HERE}/action.yml"
BASH_BIN="$(command -v bash)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

fails=0
pass() { echo "ok   - $*"; }
fail() { echo "FAIL - $*"; fails=$((fails + 1)); }

# The runner's spelling of RUNNER_TEMP on the self-hosted Windows runners
# (win-ci-vm-001, win-ci-bare-001 and the GARM arm64 pool, 2026-12-03/04).
RUNNER_TEMP_WIN='C:\actions-runner\_work\_temp'
# The path link.exe could not open, and the TEMP it was under.
FAILED_PATH='C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Temp\.tmpnTwzs8\codetracer_python_recorder-0.3.0\codetracer-python-recorder\codetracer-python-recorder\target\release\build\codetracer_trace_format_capnp-ef06f1f041daa18b\build_script_build-ef06f1f041daa18b.exe'
OLD_TEMP='C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Temp'

# A stub cygpath mapping drive `C:` to ${WORK}/c. Bash builtins only.
drive="${WORK}/c"
mkdir -p "${drive}"
stubs="${WORK}/stubs"
mkdir -p "${stubs}"
cat >"${stubs}/cygpath" <<EOF
#!${BASH_BIN}
mode="\$1"; p="\$2"
case "\${mode}" in
  -u)
    case "\${p}" in
      C:\\\\*) p="\${p#C:}"; p="${drive}\${p//\\\\//}" ;;
    esac
    printf '%s\n' "\${p}" ;;
  -w)
    case "\${p}" in
      "${drive}"*) p="\${p#"${drive}"}"; p="C:\${p//\\//\\\\}" ;;
    esac
    printf '%s\n' "\${p}" ;;
  *) echo "stub cygpath: unsupported \${mode}" >&2; exit 2 ;;
esac
EOF
chmod +x "${stubs}/cygpath"
nostubs="${WORK}/nostubs"
mkdir -p "${nostubs}"
# The script's one external command besides cygpath, from wherever this host
# keeps it (NixOS has no /bin/mkdir), linked so nothing else comes along.
ln -s "$(command -v mkdir)" "${stubs}/mkdir"
ln -s "$(command -v mkdir)" "${nostubs}/mkdir"

# run <script> <case> <path-dirs> [RUNNER_TEMP]  -> sets RC, OUT, GE
run() {
  local script="$1" name="$2" path="$3"
  GE="${WORK}/${name}.github_env"; : >"${GE}"
  if [ "$#" -ge 4 ]; then
    OUT="$(env -i PATH="${path}" GITHUB_ENV="${GE}" RUNNER_TEMP="$4" \
      "${BASH_BIN}" "${script}" 2>&1)"
  else
    OUT="$(env -i PATH="${path}" GITHUB_ENV="${GE}" \
      "${BASH_BIN}" "${script}" 2>&1)"
  fi
  RC=$?
}

# mutate <from-line> <to-line> -> path of a mutated copy of the script
mutate() {
  local from="$1" to="$2" dst found=0 line
  dst="$(mktemp "${WORK}/mutant.XXXXXX")"
  while IFS= read -r line || [ -n "${line}" ]; do
    if [ "${line}" = "${from}" ]; then
      printf '%s\n' "${to}"; found=1
    else
      printf '%s\n' "${line}"
    fi
  done <"${SCRIPT}" >"${dst}"
  if [ "${found}" -ne 1 ]; then
    echo "ABORT: mutate could not find the line to replace:" >&2
    echo "  ${from}" >&2
    exit 2
  fi
  echo "${dst}"
}

expected_dir="${RUNNER_TEMP_WIN}\\t"

case1() {
  rm -rf "${drive:?}/actions-runner"
  run "$1" case1 "${stubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 0 ] || return 1
  [ "$(cat "${GE}")" = "$(printf 'TEMP=%s\nTMP=%s' "${expected_dir}" "${expected_dir}")" ] || return 1
  [ -d "${drive}/actions-runner/_work/_temp/t" ]
}
case2() { # the TEMP the script exported, not the one this suite expects
  local temp rebased
  run "$1" case2 "${stubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 0 ] || return 1
  temp="$(sed -n 's/^TEMP=//p' "${GE}")"
  [ -n "${temp}" ] || return 1
  rebased="${temp}${FAILED_PATH#"${OLD_TEMP}"}"
  [ "${#FAILED_PATH}" -eq 266 ] && [ "${#rebased}" -le 240 ]
}
case3() {
  run "$1" case3 "${stubs}"
  [ "${RC}" -eq 1 ] && [ ! -s "${GE}" ]
}
case4() {
  run "$1" case4 "${nostubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 1 ] && [[ "${OUT}" == *"::error::"*cygpath* ]] && [ ! -s "${GE}" ]
}
case5() {
  local step
  step="$(awk '/^    - name: Use a short job-private temporary directory \(Windows\)$/{f=1; print; next}
    f && /^    - name: /{exit} f' "${ACTION}")"
  [[ "${step}" == *"if: \${{ runner.os == 'Windows' }}"* ]] &&
    [[ "${step}" == *'run: bash "${GITHUB_ACTION_PATH}/short-windows-temp.sh"'* ]]
}

check() { # check <case> <description>
  if "$1" "${SCRIPT}"; then pass "$2"; else fail "$2"; echo "${OUT:-}" | sed 's/^/    | /'; fi
}
control() { # control <case> <description> <from> <to>
  local m; m="$(mutate "$3" "$4")" || exit 2
  if "$1" "${m}"; then
    fail "negative control: $2 — the case still passes with that line changed"
  else
    pass "negative control: $2"
  fi
}

check case1 "1. TEMP and TMP become <RUNNER_TEMP>\\t, in Windows form, and the directory exists"
check case2 "2. the 266-character link path fits under MAX_PATH with room to spare"
check case3 "3. no RUNNER_TEMP: fails and exports nothing"
check case4 "4. no cygpath: fails naming it and exports nothing"
check case5 "5. action.yml runs the script on Windows only"

control case1 "exporting TMP as well as TEMP (GetTempPath2 reads TMP first)" \
  "  printf 'TMP=%s\\n' \"\$win_dir\"" \
  "  :"
control case1 "creating the directory" \
  'mkdir -p "$dir"' \
  ':'
control case2 "a directory directly under RUNNER_TEMP, not a deeper one" \
  'dir="$(cygpath -u "$RUNNER_TEMP")/t"' \
  'dir="$(cygpath -u "$RUNNER_TEMP")/setup-dev-env-temporary-files"'
control case4 "refusing to run without cygpath" \
  'if ! command -v cygpath >/dev/null 2>&1; then' \
  'if false; then'

echo
if [ "${fails}" -ne 0 ]; then
  echo "${fails} failure(s)"
  exit 1
fi
echo "all short-windows-temp cases and controls passed"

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
# `<RUNNER_TEMP>\t` for every later step, on Windows only. Before exporting
# it, the script gives the directory an owner-only DACL with icacls: under
# RUNNER_TEMP it would otherwise inherit `BUILTIN\Users:(CI)(AD)`, which
# runquotad refuses for its host state directory.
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
#   6. whoami, the inspection, icacls, and the inspection again are called
#      exactly as
#        whoami /user /fo csv /nh
#        powershell -NoLogo -NoProfile -NonInteractive -Command <inspection>
#        icacls <dir> /reset /Q
#        icacls <dir> /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F
#               *S-1-5-32-544:(OI)(CI)F *<this account's SID>:(OI)(CI)F /Q
#        powershell -NoLogo -NoProfile -NonInteractive -Command <inspection>
#      by absolute path under SYSTEMROOT\System32, each with
#      MSYS_NO_PATHCONV=1 and MSYS2_ARG_CONV_EXCL='*'; nothing names
#      S-1-5-32-545 (Users)
#   7. the job runs as SYSTEM      -> no duplicate grant for S-1-5-18
#   8. icacls fails (first or second call) -> exit 1 with ::error::,
#                                     GITHUB_ENV untouched
#   9. whoami fails, or prints no SID -> exit 1 with ::error::, icacls never
#                                     called, GITHUB_ENV untouched
#  10. a second run: t already has exactly the owner-only DACL (protected;
#      the (OI)(CI) full-control ACEs for SYSTEM, Administrators and this
#      account, in any order) -> exit 0, TEMP exported, icacls NEVER called
#  11. t's DACL is anything else (not protected, an extra ACE, a missing
#      one, a duplicate, an inherited one, other inheritance flags, a deny
#      ACE) -> the two icacls calls of case 6, exactly
#  12. t is a reparse point (junction or symbolic link, live or dangling)
#                                  -> exit 1 naming the reparse point, mkdir
#                                     not run through it, icacls never called,
#                                     GITHUB_ENV untouched
#  13. t is owned by another account, its owner is unreadable, it is not a
#      directory, or the inspection fails -> exit 1 with ::error:: naming the
#                                     reason, icacls never called, GITHUB_ENV
#                                     untouched
#  14. after icacls, the second inspection finds a reparse point (t swapped
#      for a junction while it still inherited RUNNER_TEMP's DACL) or a DACL
#      that is not exactly owner-only -> exit 1 with ::error::, GITHUB_ENV
#                                     untouched
#
# NEGATIVE CONTROLS
# -----------------
# Cases 1, 4, 6, 7, 8, 9, 10, 11, 12, 13 and 14 are each paired with a MUTANT of the shipped
# script with one line changed, and the suite requires the case to FAIL
# against it. Mutants are made by exact-line replacement, and `mutate` aborts
# unless the line is there exactly once.
#
# STAND-IN
# --------
# `cygpath` is Git for Windows' converter between `C:\x` and `/c/x`. Off
# Windows a stub does the same two conversions for drive paths, so the script
# runs unchanged with the runner's real RUNNER_TEMP spelling, and the
# directory is created under a scratch root that stands in for `/c`.
# SYSTEMROOT is `C:\Windows`, and `icacls.exe` / `whoami.exe` /
# `WindowsPowerShell\v1.0\powershell.exe` under its System32 are stubs that
# append their argv and the two MSYS variables to a call log; files in the
# scratch root make them fail or print other output. The powershell stub
# prints the inspection lines a case gives it (by default: a directory this
# account just created under RUNNER_TEMP, inheriting Users' write access, and
# from its second call on, the same directory made owner-only), as the real
# script does on Windows.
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

# icacls.exe and whoami.exe stubs. Each appends one line to ${CALLS}:
#   <tool> MSYS_NO_PATHCONV=<v> MSYS2_ARG_CONV_EXCL=<v> [arg1] [arg2] ...
# icacls exits 5 on the call whose 1-based number is in ${ICACLS_FAIL_AT};
# whoami prints ${WHOAMI_OUT} with CRLF line ends, as Windows does, and exits
# with the number in ${WHOAMI_RC} (0 without it). Bash builtins only.
system32="${drive}/Windows/System32"
mkdir -p "${system32}"
CALLS="${WORK}/calls.log"
ICACLS_FAIL_AT="${WORK}/icacls.fail-at"
ICACLS_COUNT="${WORK}/icacls.count"
WHOAMI_OUT="${WORK}/whoami.out"
WHOAMI_RC="${WORK}/whoami.rc"
mkdir -p "${system32}/WindowsPowerShell/v1.0"
PS_OUT="${WORK}/powershell.out"
PS_RC="${WORK}/powershell.rc"
PS_COMMAND="${WORK}/powershell.command"
PS_OUT_AFTER="${WORK}/powershell.out-after"
PS_COUNT="${WORK}/powershell.count"
# Logs its argv with the last one, the -Command text, as <command>, and keeps
# that text in ${PS_COMMAND}. Prints ${PS_OUT} on its first call and
# ${PS_OUT_AFTER} on later ones, with CRLF line ends, and exits with the
# number in ${PS_RC} (0 without it).
cat >"${system32}/WindowsPowerShell/v1.0/powershell.exe" <<EOF
#!${BASH_BIN}
{
  printf 'powershell MSYS_NO_PATHCONV=%s MSYS2_ARG_CONV_EXCL=%s SHORT_WINDOWS_TEMP_DIR=%s' "\${MSYS_NO_PATHCONV-}" "\${MSYS2_ARG_CONV_EXCL-}" "\${SHORT_WINDOWS_TEMP_DIR-}"
  printf ' [%s]' "\${@:1:\$#-1}"
  printf ' [<command>]\n'
} >>"${CALLS}"
printf '%s' "\${@: -1}" >"${PS_COMMAND}"
n=0
if [ -f "${PS_COUNT}" ]; then read -r n <"${PS_COUNT}"; fi
n=\$((n + 1))
echo "\${n}" >"${PS_COUNT}"
out="${PS_OUT}"
if [ "\${n}" -gt 1 ]; then out="${PS_OUT_AFTER}"; fi
while IFS= read -r line || [ -n "\${line}" ]; do printf '%s\r\n' "\${line}"; done <"\${out}"
rc=0
if [ -f "${PS_RC}" ]; then read -r rc <"${PS_RC}"; fi
exit "\${rc}"
EOF
chmod +x "${system32}/WindowsPowerShell/v1.0/powershell.exe"
for tool in icacls whoami; do
  cat >"${system32}/${tool}.exe" <<EOF
#!${BASH_BIN}
{
  printf '%s MSYS_NO_PATHCONV=%s MSYS2_ARG_CONV_EXCL=%s' ${tool} "\${MSYS_NO_PATHCONV-}" "\${MSYS2_ARG_CONV_EXCL-}"
  printf ' [%s]' "\$@"
  printf '\n'
} >>"${CALLS}"
if [ ${tool} = whoami ]; then
  while IFS= read -r line || [ -n "\${line}" ]; do printf '%s\r\n' "\${line}"; done <"${WHOAMI_OUT}"
  rc=0
  if [ -f "${WHOAMI_RC}" ]; then read -r rc <"${WHOAMI_RC}"; fi
  exit "\${rc}"
fi
n=0
if [ -f "${ICACLS_COUNT}" ]; then read -r n <"${ICACLS_COUNT}"; fi
n=\$((n + 1))
echo "\${n}" >"${ICACLS_COUNT}"
if [ -f "${ICACLS_FAIL_AT}" ] && read -r at <"${ICACLS_FAIL_AT}" && [ "\${at}" = "\${n}" ]; then
  echo "stub icacls: Access is denied."
  exit 5
fi
echo "processed file: \$1"
EOF
  chmod +x "${system32}/${tool}.exe"
done
# The hosted runner's account in the failing job (RID 500, runneradmin).
RUNNER_SID='S-1-5-21-3844424287-2097225502-1594716964-500'
# Another local account, for a t this job's account does not own.
FOREIGN_SID='S-1-5-21-3844424287-2097225502-1594716964-1001'
# fresh_dir_out <owner> -> the inspection of a directory <owner> just created
# under D:\a\_temp: not protected, inheriting Users' (CI)(AD)
fresh_dir_out() {
  printf '%s\n' directory=1 reparse=0 "owner=$1" protected=0 \
    'ace=S-1-5-32-545:0:0x00000004:1:0:1' \
    'ace=S-1-5-18:0:0x001F01FF:3:0:1' 'ace=S-1-5-32-544:0:0x001F01FF:3:0:1'
}
# owner_only_out <owner> <sid>... -> a protected DACL of exactly the (OI)(CI)
# full-control ACEs for those SIDs, in that order
owner_only_out() {
  local owner="$1" sid
  shift
  printf '%s\n' directory=1 reparse=0 "owner=${owner}" protected=1
  for sid in "$@"; do printf 'ace=%s:0:0x001F01FF:3:0:0\n' "${sid}"; done
}
# stubs_reset [whoami output] -> empty call log, icacls succeeds, whoami
# prints the given line (default: runneradmin's) and exits 0, powershell
# describes a freshly created t, then (from its second call) the same t
# made owner-only, and exits 0
stubs_reset() {
  : >"${CALLS}"
  rm -f "${ICACLS_FAIL_AT}" "${ICACLS_COUNT}" "${WHOAMI_RC}" "${PS_RC}" "${PS_COMMAND}" "${PS_COUNT}"
  printf '%s\n' "${1:-\"runner-vm\\runneradmin\",\"${RUNNER_SID}\"}" >"${WHOAMI_OUT}"
  fresh_dir_out "${RUNNER_SID}" >"${PS_OUT}"
  owner_only_out "${RUNNER_SID}" S-1-5-18 S-1-5-32-544 "${RUNNER_SID}" >"${PS_OUT_AFTER}"
}

# run <script> <case> <path-dirs> [RUNNER_TEMP]  -> sets RC, OUT, GE
# The stubs behave as the case last set them with stubs_reset.
run() {
  local script="$1" name="$2" path="$3"
  GE="${WORK}/${name}.github_env"; : >"${GE}"
  if [ "$#" -ge 4 ]; then
    OUT="$(env -i PATH="${path}" GITHUB_ENV="${GE}" RUNNER_TEMP="$4" \
      SYSTEMROOT='C:\Windows' "${BASH_BIN}" "${script}" 2>&1)"
  else
    OUT="$(env -i PATH="${path}" GITHUB_ENV="${GE}" \
      SYSTEMROOT='C:\Windows' "${BASH_BIN}" "${script}" 2>&1)"
  fi
  RC=$?
}

# mutate <from-line> <to-line> -> path of a mutated copy of the script
mutate() {
  local from="$1" to="$2" dst found=0 line
  dst="$(mktemp "${WORK}/mutant.XXXXXX")"
  while IFS= read -r line || [ -n "${line}" ]; do
    if [ "${line}" = "${from}" ]; then
      printf '%s\n' "${to}"; found=$((found + 1))
    else
      printf '%s\n' "${line}"
    fi
  done <"${SCRIPT}" >"${dst}"
  if [ "${found}" -ne 1 ]; then
    echo "ABORT: mutate found the line to replace ${found} times, not once:" >&2
    echo "  ${from}" >&2
    exit 2
  fi
  echo "${dst}"
}

expected_dir="${RUNNER_TEMP_WIN}\\t"

case1() {
  rm -rf "${drive:?}/actions-runner"
  stubs_reset
  run "$1" case1 "${stubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 0 ] || return 1
  [ "$(cat "${GE}")" = "$(printf 'TEMP=%s\nTMP=%s' "${expected_dir}" "${expected_dir}")" ] || return 1
  [ -d "${drive}/actions-runner/_work/_temp/t" ]
}
case2() { # the TEMP the script exported, not the one this suite expects
  local temp rebased
  stubs_reset
  run "$1" case2 "${stubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 0 ] || return 1
  temp="$(sed -n 's/^TEMP=//p' "${GE}")"
  [ -n "${temp}" ] || return 1
  rebased="${temp}${FAILED_PATH#"${OLD_TEMP}"}"
  [ "${#FAILED_PATH}" -eq 266 ] && [ "${#rebased}" -le 240 ]
}
case3() {
  stubs_reset
  run "$1" case3 "${stubs}"
  [ "${RC}" -eq 1 ] && [ ! -s "${GE}" ]
}
case4() {
  stubs_reset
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

msys="MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL=*"
expected_inspection() { # the powershell line of the call log
  printf 'powershell %s SHORT_WINDOWS_TEMP_DIR=%s [-NoLogo] [-NoProfile] [-NonInteractive] [-Command] [<command>]\n' "${msys}" "${expected_dir}"
}
expected_calls() { # expected_calls <grant>... -> the call log a run must leave
  printf 'whoami %s [/user] [/fo] [csv] [/nh]\n' "${msys}"
  expected_inspection
  printf 'icacls %s [%s] [/reset] [/Q]\n' "${msys}" "${expected_dir}"
  printf 'icacls %s [%s] [/inheritance:r] [/grant:r]' "${msys}" "${expected_dir}"
  printf ' [%s]' "$@"
  printf ' [/Q]\n'
  expected_inspection
}
same_calls() { # same_calls <grant>... -> 0 if the call log is exactly that
  [ "$(cat "${CALLS}")" = "$(expected_calls "$@")" ] && return 0
  echo "    call log:"; sed 's/^/    |   /' "${CALLS}"
  return 1
}
case6() {
  stubs_reset
  run "$1" case6 "${stubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 0 ] || return 1
  same_calls '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*${RUNNER_SID}:(OI)(CI)F" || return 1
  ! grep -q 'S-1-5-32-545' "${CALLS}" || return 1
  # Windows' command-line quoting: one line, no double quote, and the path
  # read from the environment, not written into the command.
  local command
  command="$(cat "${PS_COMMAND}")"
  [[ "${command}" != *'"'* && "${command}" != *$'\n'* && "${command}" != *'_temp'* ]] || return 1
  [[ "${command}" == *'$env:SHORT_WINDOWS_TEMP_DIR'* ]]
}
case7() {
  stubs_reset '"NT AUTHORITY\SYSTEM","S-1-5-18"'
  fresh_dir_out S-1-5-18 >"${PS_OUT}"
  owner_only_out S-1-5-18 S-1-5-18 S-1-5-32-544 >"${PS_OUT_AFTER}"
  run "$1" case7 "${stubs}" "${RUNNER_TEMP_WIN}"
  [ "${RC}" -eq 0 ] && same_calls '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
}
case8() {
  local at
  for at in 1 2; do
    stubs_reset
    echo "${at}" >"${ICACLS_FAIL_AT}"
    run "$1" "case8-${at}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 1 ] || return 1
    [[ "${OUT}" == *"::error::"*icacls*"Access is denied"* ]] || return 1
    [ ! -s "${GE}" ] || return 1
  done
}
case9() {
  local how
  for how in exit-status no-sid; do
    if [ "${how}" = exit-status ]; then
      stubs_reset
      echo 3 >"${WHOAMI_RC}"
    else
      stubs_reset 'runneradmin'
    fi
    run "$1" "case9-${how}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 1 ] || return 1
    [[ "${OUT}" == *"::error::"*SID* ]] || return 1
    [ ! -s "${GE}" ] || return 1
    ! grep -q '^icacls' "${CALLS}" || return 1
  done
}

case10() {
  local how
  for how in runneradmin system reordered; do
    case "${how}" in
    runneradmin)
      stubs_reset
      owner_only_out "${RUNNER_SID}" S-1-5-18 S-1-5-32-544 "${RUNNER_SID}" >"${PS_OUT}"
      ;;
    system)
      stubs_reset '"NT AUTHORITY\SYSTEM","S-1-5-18"'
      owner_only_out S-1-5-18 S-1-5-18 S-1-5-32-544 >"${PS_OUT}"
      ;;
    reordered)
      stubs_reset
      owner_only_out S-1-5-32-544 "${RUNNER_SID}" S-1-5-32-544 S-1-5-18 >"${PS_OUT}"
      ;;
    esac
    run "$1" "case10-${how}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 0 ] || { echo "    ${how}: exit ${RC}"; return 1; }
    [ "$(cat "${GE}")" = "$(printf 'TEMP=%s\nTMP=%s' "${expected_dir}" "${expected_dir}")" ] || return 1
    [[ "${OUT}" == *"already owner-only; leaving its DACL unchanged"* ]] || { echo "    ${how}: no 'unchanged' line"; return 1; }
    if grep -q '^icacls' "${CALLS}"; then
      echo "    ${how}: icacls was called:"
      sed 's/^/    |   /' "${CALLS}"
      return 1
    fi
  done
}
case11() {
  local how own="ace=${RUNNER_SID}:0:0x001F01FF:3:0:0"
  for how in not-protected extra-users missing-own duplicate inherited no-object-inherit deny; do
    stubs_reset
    owner_only_out "${RUNNER_SID}" S-1-5-18 S-1-5-32-544 "${RUNNER_SID}" >"${PS_OUT}"
    case "${how}" in
    not-protected) sed -i 's/^protected=1$/protected=0/' "${PS_OUT}" ;;
    extra-users) echo 'ace=S-1-5-32-545:0:0x001200A9:3:0:0' >>"${PS_OUT}" ;;
    missing-own) sed -i "/^${own}\$/d" "${PS_OUT}" ;;
    # as many ACEs as wanted, but SYSTEM's twice and this account's not at all
    duplicate) sed -i "s/^${own}\$/ace=S-1-5-18:0:0x001F01FF:3:0:0/" "${PS_OUT}" ;;
    inherited) sed -i "s/^${own}\$/${own%0}1/" "${PS_OUT}" ;;
    no-object-inherit) sed -i "s/^${own}\$/ace=${RUNNER_SID}:0:0x001F01FF:1:0:0/" "${PS_OUT}" ;;
    deny) echo "ace=${RUNNER_SID}:1:0x00000002:0:0:0" >>"${PS_OUT}" ;;
    esac
    run "$1" "case11-${how}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 0 ] || { echo "    ${how}: exit ${RC}"; return 1; }
    same_calls '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*${RUNNER_SID}:(OI)(CI)F" ||
      { echo "    ${how}: not re-applied"; return 1; }
    [ -s "${GE}" ] || return 1
  done
}
case12() {
  local how temp="${drive}/actions-runner/_work/_temp" target="${WORK}/link-target"
  for how in live dangling; do
    rm -rf "${drive:?}/actions-runner" "${target}"
    mkdir -p "${temp}"
    stubs_reset
    if [ "${how}" = live ]; then
      # A junction to a directory this account owns: the descriptor, read
      # through it, passes the owner check.
      mkdir -p "${target}"
      fresh_dir_out "${RUNNER_SID}" | sed 's/^reparse=0$/reparse=1/' >"${PS_OUT}"
    else
      printf '%s\n' directory=1 reparse=1 'Exception calling "GetAccessControl": The system cannot find the file specified.' >"${PS_OUT}"
      echo 1 >"${PS_RC}"
    fi
    ln -s "${target}" "${temp}/t"
    run "$1" "case12-${how}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 1 ] || { echo "    ${how}: exit ${RC}"; return 1; }
    [[ "${OUT}" == *"::error::"*"is a reparse point"* ]] || { echo "    ${how}: no reparse-point error"; return 1; }
    [ ! -s "${GE}" ] || return 1
    ! grep -q '^icacls' "${CALLS}" || { echo "    ${how}: icacls was called"; return 1; }
    if [ "${how}" = dangling ] && [ -e "${target}" ]; then
      echo "    dangling: the link's target was created"
      return 1
    fi
  done
  rm -rf "${drive:?}/actions-runner" "${target}"
}
case13() {
  local how want
  for how in foreign-owner no-owner not-a-directory inspection-fails; do
    stubs_reset
    case "${how}" in
    foreign-owner)
      fresh_dir_out "${FOREIGN_SID}" >"${PS_OUT}"
      want="owned by '${FOREIGN_SID}'"
      ;;
    no-owner)
      sed -i '/^owner=/d' "${PS_OUT}"
      want="owned by ''"
      ;;
    not-a-directory)
      sed -i 's/^directory=1$/directory=0/' "${PS_OUT}"
      want="is not a directory"
      ;;
    inspection-fails)
      echo 'Exception calling "GetAccessControl": Access is denied.' >"${PS_OUT}"
      echo 1 >"${PS_RC}"
      want="cannot read the attributes, owner and DACL"
      ;;
    esac
    run "$1" "case13-${how}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 1 ] || { echo "    ${how}: exit ${RC}"; return 1; }
    [[ "${OUT}" == *"::error::"*"${want}"* ]] || { echo "    ${how}: no '${want}' error"; return 1; }
    [ ! -s "${GE}" ] || return 1
    ! grep -q '^icacls' "${CALLS}" || { echo "    ${how}: icacls was called"; return 1; }
  done
}
case14() {
  local how want
  for how in swapped-for-a-junction not-owner-only; do
    stubs_reset
    case "${how}" in
    swapped-for-a-junction)
      # read through the junction: a directory this account owns, whose DACL
      # icacls has just made owner-only
      sed 's/^reparse=0$/reparse=1/' "${PS_OUT_AFTER}" >"${WORK}/after" && cp "${WORK}/after" "${PS_OUT_AFTER}"
      want="is a reparse point"
      ;;
    not-owner-only)
      fresh_dir_out "${RUNNER_SID}" >"${PS_OUT_AFTER}"
      want="after icacls, the DACL"
      ;;
    esac
    run "$1" "case14-${how}" "${stubs}" "${RUNNER_TEMP_WIN}"
    [ "${RC}" -eq 1 ] || { echo "    ${how}: exit ${RC}"; return 1; }
    [[ "${OUT}" == *"::error::"*"${want}"* ]] || { echo "    ${how}: no '${want}' error"; return 1; }
    [ ! -s "${GE}" ] || return 1
    [ "$(grep -c '^icacls' "${CALLS}")" -eq 2 ] || { echo "    ${how}: not the two icacls calls"; return 1; }
  done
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
check case6 "6. TEMP gets an owner-only inheritable DACL: /reset, then /inheritance:r /grant:r SYSTEM, Administrators, this account"
check case7 "7. running as SYSTEM: no duplicate grant"
check case8 "8. icacls fails: fails loudly and exports nothing"
check case9 "9. no SID from whoami: fails loudly, sets no ACL, exports nothing"
check case10 "10. second run, DACL already owner-only: no icacls call, so no window in which t inherits Users again"
check case11 "11. second run, DACL not exactly owner-only: re-applied"
check case12 "12. t is a junction or symbolic link: refused, not followed, nothing exported"
check case13 "13. t owned by another account, not a directory, or unreadable: refused, nothing exported"
check case14 "14. after icacls, t is a junction or not exactly owner-only: refused, nothing exported"

control case1 "exporting TMP as well as TEMP (GetTempPath2 reads TMP first)" \
  "  printf 'TMP=%s\\n' \"\$win_dir\"" \
  "  :"
control case1 "creating the directory" \
  '  mkdir -p "$dir"' \
  '  :'
control case2 "a directory directly under RUNNER_TEMP, not a deeper one" \
  'dir="$(cygpath -u "$RUNNER_TEMP")/t"' \
  'dir="$(cygpath -u "$RUNNER_TEMP")/setup-dev-env-temporary-files"'
control case4 "refusing to run without cygpath" \
  'if ! command -v cygpath >/dev/null 2>&1; then' \
  'if false; then'
control case6 "resetting explicit ACEs a reused directory carries (/reset)" \
  '  set_acl /reset /Q' \
  '  :'
control case6 "dropping the inherited ACEs (/inheritance:r)" \
  '  set_acl /inheritance:r /grant:r "${grants[@]}" /Q' \
  '  set_acl /grant:r "${grants[@]}" /Q'
control case6 "setting the DACL at all" \
  '  set_acl /inheritance:r /grant:r "${grants[@]}" /Q' \
  '  :'
control case6 "turning MSYS path conversion off for the Windows tools" \
  "  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \"\$@\"" \
  "  MSYS2_ARG_CONV_EXCL='*' \"\$@\""
control case6 "granting Users nothing" \
  'trustees=(S-1-5-18 S-1-5-32-544)' \
  'trustees=(S-1-5-18 S-1-5-32-544 S-1-5-32-545)'
control case6 "passing the path to PowerShell through the environment" \
  '  inspect_out="$(SHORT_WINDOWS_TEMP_DIR="$win_dir" windows_tool "$powershell_exe" -NoLogo -NoProfile -NonInteractive -Command "$inspect_ps" 2>&1)" || inspect_rc=$?' \
  '  inspect_out="$(windows_tool "$powershell_exe" -NoLogo -NoProfile -NonInteractive -Command "$inspect_ps" 2>&1)" || inspect_rc=$?'
control case7 "skipping the duplicate grant for SYSTEM" \
  'S-1-5-18 | S-1-5-32-544) ;;' \
  'S-1-5-32-544) ;;'
control case8 "stopping when icacls fails" \
  '  if ! out="$(windows_tool "$icacls_exe" "$win_dir" "$@" 2>&1)"; then' \
  '  if ! out="$(windows_tool "$icacls_exe" "$win_dir" "$@" 2>&1 || :)"; then'
control case9 "requiring a SID from whoami" \
  'if [[ ! "$whoami_out" =~ $sid_pattern ]]; then' \
  'if false; then'
control case9 "stopping when whoami exits non-zero" \
  'if ! whoami_out="$(windows_tool "$whoami_exe" /user /fo csv /nh)"; then' \
  'if ! whoami_out="$(windows_tool "$whoami_exe" /user /fo csv /nh || :)"; then'
control case10 "leaving an already owner-only DACL alone" \
  'if [ "$owner_only" = 1 ]; then' \
  'if false; then'
control case10 "recognizing the owner-only DACL" \
  '  if [ "$protected" = 1 ] && [ "$aces_wanted" = 1 ] && [ "$aces" -eq "${#trustees[@]}" ]; then' \
  '  if false; then'
control case10 "stripping the CR from PowerShell's CRLF output" \
  "    line=\"\${line%\$'\\r'}\"" \
  '    :'
control case11 "requiring a protected DACL to leave it alone" \
  '  if [ "$protected" = 1 ] && [ "$aces_wanted" = 1 ] && [ "$aces" -eq "${#trustees[@]}" ]; then' \
  '  if [ "$aces_wanted" = 1 ] && [ "$aces" -eq "${#trustees[@]}" ]; then'
control case11 "requiring as many ACEs as trustees" \
  '  if [ "$protected" = 1 ] && [ "$aces_wanted" = 1 ] && [ "$aces" -eq "${#trustees[@]}" ]; then' \
  '  if [ "$protected" = 1 ] && [ "$aces_wanted" = 1 ]; then'
control case11 "requiring every ACE to be a wanted one" \
  '        aces_wanted=0' \
  '        :'
control case11 "counting a duplicate ACE as unwanted" \
  '        wanted[$line]=seen' \
  '        :'
control case12 "refusing a reparse point" \
  '  if [ "$is_reparse" = 1 ]; then' \
  '  if false; then'
control case12 "not running mkdir through a dangling link" \
  'if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then' \
  'if [ ! -d "$dir" ]; then'
control case13 "refusing an owner other than this account, SYSTEM or Administrators" \
  '  "$me" | S-1-5-18 | S-1-5-32-544) ;;' \
  '  *) ;;'
control case13 "refusing what is not a directory" \
  '  if [ "$is_directory" != 1 ]; then' \
  '  if false; then'
control case13 "stopping when the inspection fails" \
  '  if [ "$inspect_rc" -ne 0 ]; then' \
  '  if false; then'
control case14 "inspecting t again after icacls" \
  '  inspect_t' \
  '  :'
control case14 "refusing a DACL icacls did not leave owner-only" \
  '  if [ "$owner_only" != 1 ]; then' \
  '  if false; then'
control case6 "stripping the CR from whoami's CRLF output" \
  "whoami_out=\"\${whoami_out//\$'\\r'/}\"" \
  ':'

echo
if [ "${fails}" -ne 0 ]; then
  echo "${fails} failure(s)"
  exit 1
fi
echo "all short-windows-temp cases and controls passed"

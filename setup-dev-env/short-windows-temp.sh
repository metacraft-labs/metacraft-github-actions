#!/usr/bin/env bash
#
# short-windows-temp.sh -- give a Windows job a short, job-private TEMP/TMP.
#
# WHY
# ---
# The self-hosted Windows runners run as the NetworkService account, whose
# temporary directory is
#
#   C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Temp    (60 chars)
#
# Tools that build in a temporary directory start every path with those 60
# characters. maturin builds a Python sdist under one, and cargo nests its
# target directory inside the unpacked sdist, so MSVC's link.exe was asked to
# write
#
#   C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Temp\.tmpnTwzs8\
#   codetracer_python_recorder-0.3.0\codetracer-python-recorder\
#   codetracer-python-recorder\target\release\build\
#   codetracer_trace_format_capnp-ef06f1f041daa18b\
#   build_script_build-ef06f1f041daa18b.exe
#
# which is 266 characters, over the 260-character MAX_PATH that link.exe
# still honours, and failed with `LNK1104: cannot open file`
# (codetracer-python-recorder, run 47241688516, job 144734165832, 2026-12-04).
# See https://learn.microsoft.com/en-us/windows/win32/fileio/maximum-file-path-limitation.
#
# WHAT
# ----
# Export TEMP and TMP as `<RUNNER_TEMP>\t` for every later step. On these
# runners RUNNER_TEMP is `C:\actions-runner\_work\_temp` (29 characters), so
# the directory is 31 characters and the path above becomes 237, 23 under the
# limit; on GitHub-hosted runners it is `D:\a\_temp\t` (12). Windows programs
# take their temporary directory from TMP, then TEMP (GetTempPath2:
# https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-gettemppath2w),
# which is what Rust's std::env::temp_dir, and so maturin, cargo and the
# tempfile crate, call.
#
# RUNNER_TEMP rather than a directory at a drive root: the runner gives each
# job its own RUNNER_TEMP and empties it when the job ends, so nothing one job
# leaves in TEMP reaches the next, which the NetworkService profile's TEMP
# never guaranteed.
#
# OWNER-ONLY ACCESS
# -----------------
# A directory created under RUNNER_TEMP inherits RUNNER_TEMP's DACL. On
# GitHub-hosted runners `D:\a\_temp` passes down the drive root's
# `BUILTIN\Users:(CI)(AD)` (create subdirectories, for every local user), so
# every directory a tool later made under TEMP was writable by other accounts.
# runquotad refuses to keep its host state in such a directory: it requires
# the directory's owner to be the daemon's own account, SYSTEM or
# Administrators, and every allow ACE that carries a write-class right
# (write/append data, write attributes, delete, WRITE_DAC, WRITE_OWNER,
# GENERIC_WRITE, GENERIC_ALL) to name one of those, CREATOR OWNER or OWNER
# RIGHTS. Read and execute are not write-class. Inherited ACEs count. With
# TEMP at `<RUNNER_TEMP>\t` it printed "refusing an ACL that grants
# BUILTIN\Users (S-1-5-32-545) (CI)(I)(AD)", and runquota's tests that start
# the daemon under TEMP failed (hosted windows-2025, account runneradmin).
#
# So before exporting it, the script gives `t` the DACL the default per-user
# TEMP already has in effect: full control for SYSTEM (S-1-5-18),
# Administrators (S-1-5-32-544) and the job's own account, inherited by
# everything created below (OI)(CI), and nothing from the parent. `/reset`
# first removes explicit ACEs an earlier run left on a reused directory, then
# `/inheritance:r` drops the inherited ones and `/grant:r` writes the three.
# Trustees are given as SIDs, never names, which Windows localizes. The owner
# is left as created: the job's account, or Administrators for an elevated
# one, both of which the rule accepts. Any failure stops the step before
# TEMP is exported; a TEMP that tools refuse is worse than the long default.
#
# Environment: RUNNER_TEMP, GITHUB_ENV (both set by the runner), SYSTEMROOT
# (Windows; `C:\Windows` if unset). `cygpath` from Git for Windows converts
# between the runner's Windows path and the POSIX path bash creates the
# directory with. icacls.exe and whoami.exe are called by absolute path under
# System32: Git's own `whoami` comes first on PATH and does not take `/user`.
set -euo pipefail

: "${RUNNER_TEMP:?the runner did not set RUNNER_TEMP}"
: "${GITHUB_ENV:?GitHub Actions did not set GITHUB_ENV}"
if ! command -v cygpath >/dev/null 2>&1; then
  echo "::error::short-windows-temp: cygpath is not on PATH; this step runs under Git for Windows' bash" >&2
  exit 1
fi

dir="$(cygpath -u "$RUNNER_TEMP")/t"
mkdir -p "$dir"
win_dir="$(cygpath -w "$dir")"

# GITHUB_ENV takes one NAME=value per line; a line break in the path would
# start a new variable.
case "$win_dir" in
*$'\n'* | *$'\r'*)
  echo "::error::short-windows-temp: the temporary directory path contains a line break" >&2
  exit 1
  ;;
esac

sysroot="$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")"
icacls_exe="${sysroot}/System32/icacls.exe"
whoami_exe="${sysroot}/System32/whoami.exe"

# Git for Windows' bash rewrites an argument that starts with `/` into a
# Windows path (`/grant:r` becomes `C:/Program Files/Git/grant;r`). Both
# spellings of the switch that turns that off: Git's and upstream MSYS2's.
windows_tool() {
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$@"
}

# `whoami /user /fo csv /nh` prints "DOMAIN\name","S-1-5-...".
if ! whoami_out="$(windows_tool "$whoami_exe" /user /fo csv /nh)"; then
  echo "::error::short-windows-temp: ${whoami_exe} /user failed; cannot read this account's SID" >&2
  exit 1
fi
whoami_out="${whoami_out//$'\r'/}"
sid_pattern=',"(S-1-[0-9-]+)"$'
if [[ ! "$whoami_out" =~ $sid_pattern ]]; then
  echo "::error::short-windows-temp: cannot read this account's SID from whoami: ${whoami_out}" >&2
  exit 1
fi
me="${BASH_REMATCH[1]}"

grants=("*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F")
case "$me" in
S-1-5-18 | S-1-5-32-544) ;;
*) grants+=("*${me}:(OI)(CI)F") ;;
esac

# set_acl <icacls arguments after the path>
set_acl() {
  local out
  if ! out="$(windows_tool "$icacls_exe" "$win_dir" "$@" 2>&1)"; then
    echo "::error::short-windows-temp: icacls ${win_dir} $* failed; not exporting a TEMP other accounts can write to: ${out}" >&2
    exit 1
  fi
}
set_acl /reset /Q
set_acl /inheritance:r /grant:r "${grants[@]}" /Q

{
  printf 'TEMP=%s\n' "$win_dir"
  printf 'TMP=%s\n' "$win_dir"
} >>"$GITHUB_ENV"
echo "setup-dev-env: TEMP and TMP are ${win_dir} (${#win_dir} characters) for the rest of the job, writable only by SYSTEM, Administrators and ${me}"

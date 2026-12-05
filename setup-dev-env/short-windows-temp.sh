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
# Environment: RUNNER_TEMP, GITHUB_ENV (both set by the runner). `cygpath`
# from Git for Windows converts between the runner's Windows path and the
# POSIX path bash creates the directory with.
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

{
  printf 'TEMP=%s\n' "$win_dir"
  printf 'TMP=%s\n' "$win_dir"
} >>"$GITHUB_ENV"
echo "setup-dev-env: TEMP and TMP are ${win_dir} (${#win_dir} characters) for the rest of the job"

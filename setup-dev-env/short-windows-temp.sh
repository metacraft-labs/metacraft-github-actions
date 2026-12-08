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
# Not every VM of one image has the same drive DACL: on another
# windows-2025-vs2026 20261129.326.1 VM (2026-12-08) `D:\a\_temp` instead
# gave Authenticated Users modify, and DELETE on what is created in it.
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
# WHAT IS ALREADY THERE
# ---------------------
# setup-dev-env can run more than once in a job, so `t` often exists, and on
# a self-hosted runner whose cleanup failed it may predate the job. Before
# anything is written, one Windows PowerShell call reads `t`'s attributes,
# owner and DACL, as SIDs and numbers (nothing localized), and the script:
#
#   - refuses a `t` that is a reparse point (a junction or symbolic link).
#     Whatever tools create under TEMP would land in the link's target, under
#     the target's DACL, not `t`'s. On a junction both the inspection and
#     icacls act on the junction's own descriptor, not the target's (hosted
#     windows-2025-vs2026, 2026-12-08): a junction its creator owns passes the
#     owner check, icacls makes the junction owner-only and the step would
#     report success, while the target stays writable by whoever could write
#     it before. Only this check stops that. A dangling link is refused the
#     same way.
#   - refuses a `t` that is not a directory, or whose owner is not this
#     account, SYSTEM or Administrators. Another owner keeps an implicit
#     WRITE_DAC whatever DACL is set, and runquotad refuses it anyway.
#   - leaves `t` alone when its DACL is already exactly the one above: protected
#     and holding only the (OI)(CI) full-control ACEs for those SIDs. This is
#     the second run in a job. Re-applying it there is not harmless: `/reset`
#     makes `t` inheritable again, and until the next icacls call `t` and every
#     directory below it that inherits (a runquotad state directory an earlier
#     step created) carry RUNNER_TEMP's inherited ACEs again.
#
# When the DACL is anything else the two icacls calls run, and then the same
# inspection runs again and must find a directory, not a link, with exactly
# that DACL. That window opens only on a `t` whose DACL was not owner-only
# already: a reused or tampered one, or the `t` this run just created, which
# carries RUNNER_TEMP's inherited ACEs from mkdir until the second icacls
# call. In it, milliseconds on an empty directory, another local account
# granted those ACEs could
#
#   - create a subdirectory in `t`, which it would then own and which
#     nothing below removes (see the next paragraph). Closing that would mean
#     creating `t` with its DACL in one call. It is left open: on
#     GitHub-hosted runners no other account runs anything, and on a
#     self-hosted runner an account that can create directories under
#     RUNNER_TEMP can already do so in every other directory there that
#     inherits its DACL.
#   - where those ACEs carry DELETE (the Authenticated Users variant above),
#     replace `t`, between the inspection and icacls, with a junction to a
#     directory it controls. icacls then sets the junction's own DACL; the
#     second inspection sees the reparse point and the step fails without
#     exporting TEMP.
#
# Once `t` is owner-only, only its owner, SYSTEM and Administrators can
# change or replace it, unless RUNNER_TEMP's own DACL grants another account
# delete-child, which this script does not change. Windows PowerShell running
# in Constrained Language Mode cannot call the .NET types the inspection
# uses; the inspection then fails, and so does the step.
#
# The checks cover `t` itself, not what is below it: icacls runs without /T.
# Children that inherit pick up the new DACL (icacls sets it through
# SetNamedSecurityInfo, which propagates inheritable ACEs). Explicit ACEs on a
# child, a child with a protected DACL, a child's owner and reparse points
# below `t` are not inspected or changed. That is deliberate: on every path
# this script expects, `t` is new (the runner empties RUNNER_TEMP per job) or
# was made owner-only by an earlier run in the same job before anything was
# created in it, and walking a tree tools have filled, and whatever links it
# holds, costs more than it protects.
#
# Environment: RUNNER_TEMP, GITHUB_ENV (both set by the runner), SYSTEMROOT
# (Windows; `C:\Windows` if unset). `cygpath` from Git for Windows converts
# between the runner's Windows path and the POSIX path bash creates the
# directory with. icacls.exe, whoami.exe and Windows PowerShell are called by
# absolute path under System32: Git's own `whoami` comes first on PATH and
# does not take `/user`.
set -euo pipefail

: "${RUNNER_TEMP:?the runner did not set RUNNER_TEMP}"
: "${GITHUB_ENV:?GitHub Actions did not set GITHUB_ENV}"
if ! command -v cygpath >/dev/null 2>&1; then
  echo "::error::short-windows-temp: cygpath is not on PATH; this step runs under Git for Windows' bash" >&2
  exit 1
fi

dir="$(cygpath -u "$RUNNER_TEMP")/t"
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
powershell_exe="${sysroot}/System32/WindowsPowerShell/v1.0/powershell.exe"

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

trustees=(S-1-5-18 S-1-5-32-544)
case "$me" in
S-1-5-18 | S-1-5-32-544) ;;
*) trustees+=("$me") ;;
esac
grants=()
for sid in "${trustees[@]}"; do
  grants+=("*${sid}:(OI)(CI)F")
done

# Create `t` only when nothing is there: not through a link (`-L` is true for
# a junction too in Git's bash), and not over one that dangles.
if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
  mkdir -p "$dir"
fi

# One line per fact, SIDs and numbers only:
#   directory=0|1  reparse=0|1  owner=<SID>  protected=0|1
#   ace=<SID>:<0 allow|1 deny>:0x<rights>:<inheritance flags>:<propagation flags>:<inherited 0|1>
# Windows PowerShell 5.1, which every supported Windows ships, and .NET types
# only: no cmdlet, so an inherited pwsh 7 PSModulePath cannot break it. One
# line and no double quotes, so the command line survives Windows quoting.
# The path comes in through the environment, never through the command text.
inspect_ps="\$ErrorActionPreference='Stop'; \$p=\$env:SHORT_WINDOWS_TEMP_DIR; \$a=[IO.File]::GetAttributes(\$p); 'directory=' + [int]\$a.HasFlag([IO.FileAttributes]::Directory); 'reparse=' + [int]\$a.HasFlag([IO.FileAttributes]::ReparsePoint); \$s=[IO.DirectoryInfo]::new(\$p).GetAccessControl([Security.AccessControl.AccessControlSections]'Access,Owner'); \$t=[Security.Principal.SecurityIdentifier]; 'owner=' + \$s.GetOwner(\$t).Value; 'protected=' + [int]\$s.AreAccessRulesProtected; foreach (\$r in \$s.GetAccessRules(\$true, \$true, \$t)) { 'ace={0}:{1}:0x{2:X8}:{3}:{4}:{5}' -f \$r.IdentityReference.Value, [int]\$r.AccessControlType, [int]\$r.FileSystemRights, [int]\$r.InheritanceFlags, [int]\$r.PropagationFlags, [int]\$r.IsInherited }"
# The DACL `t` must end up with, in the inspection's spelling: allow
# (0), FullControl (0x001F01FF), ContainerInherit|ObjectInherit (3), no
# propagation flags (0), not inherited (0).
wanted_aces=()
for sid in "${trustees[@]}"; do
  wanted_aces+=("ace=${sid}:0:0x001F01FF:3:0:0")
done

# inspect_t -> sets owner_only=1 when `t` is a directory, not a reparse
# point, owned by this account, SYSTEM or Administrators, and its DACL is
# protected and holds exactly the wanted ACEs (owner_only=0 otherwise);
# exits 1 with ::error:: on a reparse point, a non-directory, another owner
# or a failed inspection.
inspect_t() {
  local inspect_rc=0 inspect_out line is_directory='' is_reparse='' owner='' protected='' aces=0 aces_wanted=1 ace
  local -A wanted=()
  for ace in "${wanted_aces[@]}"; do wanted[$ace]=1; done
  inspect_out="$(SHORT_WINDOWS_TEMP_DIR="$win_dir" windows_tool "$powershell_exe" -NoLogo -NoProfile -NonInteractive -Command "$inspect_ps" 2>&1)" || inspect_rc=$?
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
    directory=*) is_directory="${line#directory=}" ;;
    reparse=*) is_reparse="${line#reparse=}" ;;
    owner=*) owner="${line#owner=}" ;;
    protected=*) protected="${line#protected=}" ;;
    ace=*)
      aces=$((aces + 1))
      if [ "${wanted[$line]-}" = 1 ]; then
        wanted[$line]=seen
      else
        aces_wanted=0
      fi
      ;;
    esac
  done <<<"$inspect_out"

  if [ "$is_reparse" = 1 ]; then
    echo "::error::short-windows-temp: ${win_dir} is a reparse point (a junction or symbolic link); not following it, not setting its ACL, not exporting it as TEMP" >&2
    exit 1
  fi
  if [ "$inspect_rc" -ne 0 ]; then
    echo "::error::short-windows-temp: cannot read the attributes, owner and DACL of ${win_dir}; not exporting it as TEMP: ${inspect_out}" >&2
    exit 1
  fi
  if [ "$is_directory" != 1 ]; then
    echo "::error::short-windows-temp: ${win_dir} exists and is not a directory; not exporting it as TEMP" >&2
    exit 1
  fi
  case "$owner" in
  "$me" | S-1-5-18 | S-1-5-32-544) ;;
  *)
    echo "::error::short-windows-temp: ${win_dir} is owned by '${owner}', not by ${me}, SYSTEM or Administrators; its owner can rewrite any DACL set here, so not exporting it as TEMP" >&2
    exit 1
    ;;
  esac
  owner_only=0
  if [ "$protected" = 1 ] && [ "$aces_wanted" = 1 ] && [ "$aces" -eq "${#trustees[@]}" ]; then
    owner_only=1
  fi
}

# set_acl <icacls arguments after the path>
set_acl() {
  local out
  if ! out="$(windows_tool "$icacls_exe" "$win_dir" "$@" 2>&1)"; then
    echo "::error::short-windows-temp: icacls ${win_dir} $* failed; not exporting a TEMP other accounts can write to: ${out}" >&2
    exit 1
  fi
}

owner_only=0
inspect_t
if [ "$owner_only" = 1 ]; then
  echo "setup-dev-env: ${win_dir} is already owner-only; leaving its DACL unchanged"
else
  set_acl /reset /Q
  set_acl /inheritance:r /grant:r "${grants[@]}" /Q
  # Again, now that nobody else can write to it: `t` may have been swapped
  # for a link while it still inherited RUNNER_TEMP's DACL, and icacls must
  # have left exactly the owner-only DACL.
  inspect_t
  if [ "$owner_only" != 1 ]; then
    echo "::error::short-windows-temp: after icacls, the DACL of ${win_dir} is not exactly full control for ${trustees[*]}; not exporting it as TEMP" >&2
    exit 1
  fi
fi

{
  printf 'TEMP=%s\n' "$win_dir"
  printf 'TMP=%s\n' "$win_dir"
} >>"$GITHUB_ENV"
echo "setup-dev-env: TEMP and TMP are ${win_dir} (${#win_dir} characters) for the rest of the job, writable only by SYSTEM, Administrators and ${me}"

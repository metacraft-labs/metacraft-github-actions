<#
windows-arm64-pin-release.ps1 <phase> <minutes> -- one phase of the native
Windows ARM64 bundle of the pinned Reprobuild commit (the `windows-arm64-pin-release-build`
job of .github/workflows/pins.yml).

  build    env.ps1's toolchains, the RunQuota bootstrap and every app image,
            in release mode
  package  the commit's scripts/release/package_windows_release.ps1
  verify   the commit's scripts/verify_release.sh (which audits that every
            image in the archive is ARM64 and finds its DLLs there or in
            Windows) and check_release_source_closure.sh
  exec     one real `repro exec` from the unpacked archive, in a new project
  smoke    the commit's smoke_release_dev_exec.sh

With <minutes> the phase runs in a process of its own through
run-with-silence-limit.ps1, which ends it after 15 minutes without output or
after <minutes>. Without, the phase runs here. It enters the environment with
env.ps1; what the first phase installed is then found, not installed again.

Everything is native: the phases refuse a PowerShell, a C compiler or a Nim
that is not ARM64, so nothing of the build runs under x64 emulation. (Git for
Windows' bash, which only drives the scripts, may.)

Environment:
  PIN_SOURCE_ROOT   holds `reprobuild` (the pinned commit) and its siblings
  REV, VERSION      the pinned commit and its version
  ASSET             the archive's expected file name
  PIN_NOT_AFTER     when the last phase must have ended (seconds since 1970)
  RUNNER_TEMP, TEMP
#>
param(
  [Parameter(Mandatory)][ValidateSet('build', 'package', 'verify', 'exec', 'smoke')][string]$Phase,
  [double]$Minutes = 0
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($name in 'PIN_SOURCE_ROOT', 'REV', 'VERSION', 'ASSET', 'RUNNER_TEMP') {
  if (-not [Environment]::GetEnvironmentVariable($name)) { throw "$name is not set" }
}
$here = Split-Path -Parent $PSCommandPath
if ($Minutes) {
  $limits = @{
    Name           = $Phase
    SilenceMinutes = 15
    TotalMinutes   = $Minutes
    NotAfter       = [long]$env:PIN_NOT_AFTER
    Folders        = $env:PIN_SOURCE_ROOT, $env:WINDOWS_DIY_INSTALL_ROOT, $env:TEMP
    # Where a compiler that repro starts, and two of the checks, write
    # instead of to their output.
    ShowFiles      = (Join-Path $env:TEMP 'repro-runcommand-*.log'),
                      (Join-Path $env:TEMP 'repro-closure-*' '*.log'),
                      (Join-Path $env:RUNNER_TEMP 'repro-release-smoke-*' '*.log')
    # repro prints this every minute while it waits.
    Heartbeat      = 'repro: still '
    FilePath       = 'pwsh'
    ArgumentList   = '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, $Phase
  }
  & (Join-Path $here 'run-with-silence-limit.ps1') @limits
  exit $LASTEXITCODE
}
$source = Join-Path $env:PIN_SOURCE_ROOT 'reprobuild'
$package = [IO.Path]::GetFileNameWithoutExtension($env:ASSET)

function Invoke-Checked([string]$What, [scriptblock]$Command) {
  Write-Host "=== $What"
  $global:LASTEXITCODE = 0
  & $Command
  if ($LASTEXITCODE -ne 0) { throw "$What failed with exit code $LASTEXITCODE" }
}

$machine = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture
if ("$machine" -ne 'Arm64') { throw "this PowerShell is $machine, not Arm64" }
$head = (git -C $source rev-parse HEAD)
if ($LASTEXITCODE -ne 0 -or $head -ne $env:REV) { throw "$source is at '$head', not $env:REV" }

Set-Location $source
. .\env.ps1
$gcc = (Get-Command gcc.exe -ErrorAction Stop).Source
$target = (& $gcc -dumpmachine)
if ($target -notmatch '^aarch64-') { throw "the C compiler $gcc builds for '$target'" }
$nim = @(& nim --version)[0]
if ($nim -notmatch '\[Windows: arm64\]') { throw "nim is not a Windows ARM64 build: $nim" }
Write-Host "native toolchain: $target; $nim"
# The compiler reprobuild's own checks compile a recipe with.
$env:REPRO_BOOTSTRAP_CC = $gcc

# Reprobuild's checks start Windows PowerShell 5.1 from bash. It must look for
# its own modules, not for those of the PowerShell 7 that runs this script.
if ($Phase -in 'verify', 'smoke') {
  $env:PSModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
}

switch ($Phase) {
  'build' {
    # The first two must be the same folder: the compiler logs that are
    # followed lie there. The third is where a bash script's mktemp writes.
    Write-Host "temporary folders: TEMP $env:TEMP; system $([IO.Path]::GetTempPath()); bash $(bash -c 'cygpath -w /tmp')"
    $env:REPROBUILD_BUILD_MODE = 'release'
    $env:REPROBUILD_SOURCE_ROOT = $env:PIN_SOURCE_ROOT
    & (Join-Path $here '..' 'setup-reprobuild' 'build-runquota-bootstrap.ps1')
    Remove-Item Env:\REPROBUILD_SOURCE_ROOT
    Invoke-Checked 'build_apps.sh' { bash ./scripts/build_apps.sh }
    & .\windows\stage-release-dlls.ps1
    $reported = (& .\build\bin\repro.exe --version) -join ' '
    if ($LASTEXITCODE -ne 0 -or $reported -notmatch "(^|\s|v)$([regex]::Escape($env:VERSION))(\s|$)") {
      throw "the built repro reports '$reported', not $env:VERSION"
    }
    Write-Host "built: $reported"
  }
  'package' {
    $out = @(./scripts/release/package_windows_release.ps1 -Zip -Platform windows -Arch aarch64)
    $made = Split-Path -Leaf $out[-1]
    if ($made -ne $env:ASSET) { throw "the packaging script produced $made, not $env:ASSET" }
  }
  'verify' {
    Invoke-Checked 'verify_release.sh' { bash scripts/verify_release.sh $env:ASSET }
    Invoke-Checked 'check_release_source_closure.sh' { bash scripts/release/check_release_source_closure.sh $package }
  }
  'exec' {
    # As a consumer gets it: the archive unpacked elsewhere, a new project, and
    # no variable that leads to the sources it was built from. The C compiler
    # stays named, so that the check does not download another.
    $work = Join-Path $env:RUNNER_TEMP 'arm64-exec'
    if (Test-Path -LiteralPath $work) { throw "$work exists already" }
    $project = Join-Path $work 'project'
    New-Item -ItemType Directory -Path $project | Out-Null
    Expand-Archive -LiteralPath (Join-Path $source $env:ASSET) -DestinationPath $work
    @('import repro_project_dsl', '', 'package pinReleaseExec:', '  devEnv:', '    discard') |
      Set-Content -LiteralPath (Join-Path $project 'repro.nim')
    foreach ($variable in @(Get-ChildItem Env:)) {
      if ($variable.Name -match '_SRC$|^RUNQUOTA|^REPROBUILD_|^REPRO_(PUBLIC_CLI_PATH|BOOTSTRAP_SOURCE_ENV|MONITOR_SHIM_LIB)$') {
        Remove-Item -LiteralPath "Env:\$($variable.Name)"
      }
    }
    foreach ($variable in 'RUNQUOTAD_BIN', 'REPROBUILD_NO_RUNQUOTA') {
      if (Test-Path -LiteralPath "Env:\$variable") { Remove-Item -LiteralPath "Env:\$variable" }
    }
    $bin = Join-Path $work $package 'bin'
    $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH
    Set-Location $project
    # The helper starts the command in the directory of this process, which
    # Set-Location leaves alone.
    [Environment]::CurrentDirectory = $project
    # cmd.exe is an ARM64 image; it leaves a file, so that the output needs no
    # capturing and appears as it is written.
    # repro starts the archive's RunQuota daemon and leaves it running; the
    # commit's own helper runs the command and ends exactly that daemon, which
    # the smoke phase would otherwise refuse to share. It reads the command
    # from a file, each argument closed by a NUL.
    $command = (Join-Path $bin 'repro.exe'), 'exec', '--', 'cmd.exe', '/d', '/c', 'echo ran>marker.txt'
    $argumentFile = Join-Path $work 'command.argv'
    [IO.File]::WriteAllText($argumentFile, (-join ($command | ForEach-Object { "$_`0" })))
    Invoke-Checked 'repro exec' {
      & (Join-Path $source 'scripts' 'release' 'with_windows_archive_runquota.ps1') `
        -ArchiveDaemon (Join-Path $bin 'runquotad.exe') -ArgumentFile $argumentFile
    }
    $marker = Join-Path $project 'marker.txt'
    if (-not (Test-Path -LiteralPath $marker) -or (Get-Content -LiteralPath $marker -Raw).Trim() -ne 'ran') {
      throw 'repro exec reported success but did not run the command'
    }
    Write-Host 'repro exec from the archive ran its command'
  }
  'smoke' {
    Invoke-Checked 'smoke_release_dev_exec.sh' { bash scripts/release/smoke_release_dev_exec.sh $package }
  }
}
exit 0

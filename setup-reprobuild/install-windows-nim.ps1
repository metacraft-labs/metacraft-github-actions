<#
install-windows-nim.ps1 -- install Nim for Windows from its GitHub release,
before Reprobuild's env.ps1 looks for it.

env.ps1 downloads the x64 Nim archive from nim-lang.org, which sends every
download on to the release used here. So this is the same file from the same
publisher, without the detour.

The version, the SHA-256, the folder, the checks and the files that mark a
finished installation are all Reprobuild's: this script calls Ensure-Nim of the
given checkout and replaces only how it downloads. So a fitting installation is
left alone, and env.ps1 accepts what is installed here. The archive is compared
with the SHA-256 in that checkout before anything is unpacked.

It never fails the caller. When something goes wrong it says so in one line and
env.ps1 goes its own way. It deletes nothing then: the folder may be one that
another job on this computer is unpacking. Ensure-Nim empties the folder before
it unpacks, and writes nim.source last.

Alone:
  pwsh -NoProfile -File install-windows-nim.ps1 -ReprobuildSource <checkout> -ToolchainRoot <folder>
#>
param(
  [string]$ReprobuildSource = (Get-Location).Path,
  # As in env.ps1: this folder, or the one it uses by default.
  [string]$ToolchainRoot = $env:WINDOWS_DIY_INSTALL_ROOT
)
$ErrorActionPreference = 'Stop'
# Everything that goes wrong is in the one line at the end.
$WarningPreference = 'SilentlyContinue'
$release = 'https://github.com/nim-lang/website/releases/download/downloads'
$sourceMode = $env:NIM_WINDOWS_SOURCE_MODE
try {
  . (Join-Path $ReprobuildSource 'windows/toolchain-utils.ps1')
  . (Join-Path $ReprobuildSource 'windows/ensure-nim.ps1')

  # What env.ps1 would not install as a prebuilt x64 Nim is not ours either.
  if ("$env:WINDOWS_DIY_SYNC".Trim() -in '0', 'false', 'no', 'off') { return }
  if (-not (Test-BootstrapStepEnabled 'NIM')) { return }
  if ("$sourceMode".Trim() -notin '', 'prebuilt') { return }
  if ((Get-WindowsArch) -ne 'x64') { return }

  $ToolchainRoot = "$ToolchainRoot".Trim()
  if (-not $ToolchainRoot) {
    $ToolchainRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'reprobuild\toolchains'
  }
  $toolchain = Read-KeyValueFile -Path (Join-Path $ReprobuildSource 'windows/toolchain-versions.env')

  # Ensure-Nim calls these two. They exist only while this script runs.
  function Download-File {
    param([string]$Url, [string]$OutFile)
    $address = "$release/$(Split-Path -Leaf ([Uri]$Url).AbsolutePath)"
    Write-Host "downloading $address"
    # Two attempts. Each limit covers the whole answer, so it also ends a
    # connection that stands and brings nothing.
    Download-VerifiedFileFromMirrors -Urls $address, $address -OutFile $OutFile `
      -ExpectedSha256 $toolchain['NIM_WIN_X64_SHA256'] -TimeoutSeconds 180
  }
  function Download-String {
    param([string]$Url)
    $client = [Net.Http.HttpClient]::new()
    try {
      $client.Timeout = [TimeSpan]::FromSeconds(30)
      return $client.GetStringAsync("$release/$(Split-Path -Leaf ([Uri]$Url).AbsolutePath)").GetAwaiter().GetResult()
    } finally {
      $client.Dispose()
    }
  }

  $env:NIM_WINDOWS_SOURCE_MODE = 'prebuilt'
  Ensure-Nim -Root $ToolchainRoot -Arch x64 -Toolchain $toolchain
} catch {
  $reason = "$($_.Exception.Message)" -replace '\s+', ' '
  Write-Host "Installing Nim from its GitHub release did not finish, env.ps1 goes on by itself: $reason"
} finally {
  $env:NIM_WINDOWS_SOURCE_MODE = $sourceMode
}

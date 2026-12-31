<#
prepare-windows-toolchain.ps1 -- run Reprobuild's env.ps1 once, for what it
installs. The working directory is the Reprobuild checkout.

The action runs this in a process of its own, through
tools/run-with-silence-limit.ps1, so that a download or an unpacking that
stands still is ended and named. The build step then sources env.ps1 itself for
the variables, and finds everything installed.

Nim comes first, from its GitHub release: see install-windows-nim.ps1.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'limit-downloads.ps1')
& (Join-Path $PSScriptRoot 'install-windows-nim.ps1')
. (Join-Path (Get-Location) 'env.ps1')

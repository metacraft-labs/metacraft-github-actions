<#
limit-downloads.ps1 -- dot-source it before Reprobuild's env.ps1.

env.ps1 downloads the toolchain with Invoke-WebRequest, which prints nothing
and waits without end for a server that stops answering. This file puts a
function of the same name in front of it. The function prints the address
first, so that a log names the download it was in, and ends a request that gets
no answer, or no further data, for StallSeconds. env.ps1 then tries again.

It passes on the arguments as env.ps1 gives them. It takes no pipeline input,
and no -SessionVariable, which would set the variable here.
#>
param([int]$StallSeconds = 120)
$global:LimitDownloadsStallSeconds = $StallSeconds
function global:Invoke-WebRequest {
  $real = Get-Command -Name Microsoft.PowerShell.Utility\Invoke-WebRequest -CommandType Cmdlet
  $limits = @{}
  # PowerShell 7.4 has one limit for the answer and one for each further read.
  # Before that, TimeoutSec only limits the wait for the answer.
  if ($real.Parameters.ContainsKey('OperationTimeoutSeconds')) {
    $limits.ConnectionTimeoutSeconds = $global:LimitDownloadsStallSeconds
    $limits.OperationTimeoutSeconds = $global:LimitDownloadsStallSeconds
  } else {
    $limits.TimeoutSec = $global:LimitDownloadsStallSeconds
  }
  $address = $args | Where-Object { "$_" -match '^https?://' } | Select-Object -First 1
  # Without a query, which could carry a token.
  if ($address) { Write-Host "downloading $(([Uri]"$address").GetLeftPart([UriPartial]::Path))" }
  & $real @args @limits
}

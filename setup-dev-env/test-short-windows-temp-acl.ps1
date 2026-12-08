# Native Windows check of the DACL short-windows-temp.sh gives
# `<RUNNER_TEMP>\t`. It reads the real security descriptor, so it runs on a
# Windows runner after the script, in a later step that sees the exported
# TEMP and TMP.
#
#   -Phase seeded   before the script: the workflow has granted Users write
#                   access on `t` explicitly, and the check must flag it. This
#                   proves the reuse case the script's `/reset` handles is real.
#   -Phase applied  after the script: TEMP and TMP name `t`; its DACL is
#                   protected, carries no inherited ACE and nothing for Users;
#                   it and a directory created under it pass runquotad's rule;
#                   and, as the negative control, a sibling directory created
#                   plainly under RUNNER_TEMP is FLAGGED by the same check for
#                   Users (S-1-5-32-545). Without that control a check that
#                   saw no ACEs at all would pass.
#
# The rule (runquotad's host-state-directory check): the owner is this
# account, SYSTEM or Administrators, and every allow ACE, inherited or not,
# that carries a write-class right (mask 0x500D0156: write/append data, write
# attributes and extended attributes, delete child, DELETE, WRITE_DAC,
# WRITE_OWNER, GENERIC_WRITE, GENERIC_ALL) names the owner, this account,
# SYSTEM, Administrators, OWNER RIGHTS or CREATOR OWNER.
#
# .NET's FileSystemAclExtensions rather than Get-Acl: an inherited pwsh
# PSModulePath can make the Microsoft.PowerShell.Security module unloadable.
param(
    [Parameter(Mandatory)] [ValidateSet('seeded', 'applied')] [string] $Phase
)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'This test requires native Windows PowerShell Core' }
Add-Type -AssemblyName System.IO.FileSystem.AccessControl

function Assert-Acl($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

$system = 'S-1-5-18'
$admins = 'S-1-5-32-544'
$users = 'S-1-5-32-545'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$writeRights = [int64] 0x500D0156
$sidType = [Security.Principal.SecurityIdentifier]

function Get-Security([string] $Path) {
    [IO.FileSystemAclExtensions]::GetAccessControl([IO.DirectoryInfo]::new($Path))
}

# Find-UntrustedWriter <dir> -> one string per violation of the rule; none
# means runquotad would accept the directory.
function Find-UntrustedWriter([string] $Path) {
    $security = Get-Security $Path
    $owner = $security.GetOwner($sidType).Value
    $found = [Collections.Generic.List[string]]::new()
    if ($owner -notin @($me, $system, $admins)) { $found.Add("owner $owner") }
    $trusted = @($owner, $me, $system, $admins, 'S-1-3-4', 'S-1-3-0')
    foreach ($rule in $security.GetAccessRules($true, $true, $sidType)) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        $mask = [int64] [int] $rule.FileSystemRights
        if (($mask -band $writeRights) -eq 0) { continue }
        $sid = $rule.IdentityReference.Value
        if ($sid -in $trusted) { continue }
        $found.Add(('{0} rights=0x{1:X8} inherited={2} inheritance={3}' -f
                $sid, ($mask -band 0xFFFFFFFF), $rule.IsInherited, $rule.InheritanceFlags))
    }
    , $found
}

function Format-Dacl([string] $Path) {
    (Get-Security $Path).GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::All)
}

Assert-Acl ($env:RUNNER_TEMP) 'RUNNER_TEMP is not set'
$t = Join-Path $env:RUNNER_TEMP 't'
Assert-Acl (Test-Path -LiteralPath $t -PathType Container) "$t does not exist"
"account $me; $t is $(Format-Dacl $t)"

if ($Phase -eq 'seeded') {
    $violations = Find-UntrustedWriter $t
    Assert-Acl (@($violations | Where-Object { $_ -like "$users *inherited=False*" }).Count -gt 0) "The seeded explicit Users write ACE on $t was not flagged: $($violations -join '; ')"
    "Seeded control passed: the check flags $($violations -join '; ')"
    return
}

Assert-Acl ($env:TEMP -ceq $t) "TEMP is '$env:TEMP', not '$t'"
Assert-Acl ($env:TMP -ceq $t) "TMP is '$env:TMP', not '$t'"

$security = Get-Security $t
Assert-Acl ($security.AreAccessRulesProtected) "$t still inherits its parent's ACEs"
$owner = $security.GetOwner($sidType).Value
Assert-Acl ($owner -in @($me, $system, $admins)) "$t is owned by $owner, not by $me, SYSTEM or Administrators"
$rules = @($security.GetAccessRules($true, $true, $sidType))
Assert-Acl (@($rules | Where-Object { $_.IsInherited }).Count -eq 0) "$t carries inherited ACEs"
Assert-Acl (@($rules | Where-Object { $_.IdentityReference.Value -eq $users }).Count -eq 0) "$t still has an ACE for Users"
$expected = @($system, $admins, $me) | Sort-Object -Unique
$granted = @($rules | ForEach-Object { $_.IdentityReference.Value }) | Sort-Object -Unique
Assert-Acl (($granted -join ',') -ceq ($expected -join ',')) "$t grants to $($granted -join ','), not exactly $($expected -join ',')"
$inherits = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
foreach ($rule in $rules) {
    Assert-Acl ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
        $rule.InheritanceFlags -eq $inherits -and
        $rule.FileSystemRights -eq [Security.AccessControl.FileSystemRights]::FullControl) "$t has an unexpected ACE: $($rule.IdentityReference.Value) $($rule.AccessControlType) $($rule.FileSystemRights) $($rule.InheritanceFlags)"
}
$violations = Find-UntrustedWriter $t
Assert-Acl ($violations.Count -eq 0) "$t fails the rule: $($violations -join '; ')"

# runquotad inspects a directory a tool creates under TEMP, not TEMP itself.
$child = Join-Path $t 'rq-probe\state'
New-Item -ItemType Directory -Path $child -Force | Out-Null
"$child is $(Format-Dacl $child)"
$violations = Find-UntrustedWriter $child
Assert-Acl ($violations.Count -eq 0) "$child fails the rule: $($violations -join '; ')"

# Negative control: what a directory under RUNNER_TEMP gets without the fix.
$control = Join-Path $env:RUNNER_TEMP ('acl-control-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $control | Out-Null
"$control is $(Format-Dacl $control)"
$violations = Find-UntrustedWriter $control
Assert-Acl (@($violations | Where-Object { $_ -like "$users *" }).Count -gt 0) "Negative control: the check did not flag Users on $control, so it cannot see the ACE the fix removes: $($violations -join '; ')"
"Negative control flagged: $($violations -join '; ')"

"$t is owner-only ($($expected -join ', ')), and a directory under it passes runquotad's rule"

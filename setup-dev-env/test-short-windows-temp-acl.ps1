# Native Windows check of the DACL short-windows-temp.sh gives
# `<RUNNER_TEMP>\t`. It reads the real security descriptor, so it runs on a
# Windows runner after the script, in a later step that sees the exported
# TEMP and TMP.
#
#   -Phase seeded   before the script: the workflow has granted Users write
#                   access on `t` explicitly, and the check must flag it. This
#                   proves the reuse case the script's `/reset` handles is real.
#   -Phase rerun    between the script's first and second run: creates
#                   `t\rq-rerun-probe\state` (what runquotad's state directory
#                   is) and records its and `t`'s security descriptors, and
#                   the probe's NTFS change time.
#   -Phase applied  after the script: TEMP and TMP name `t`; its DACL is
#                   protected, carries no inherited ACE and nothing for Users;
#                   it and a directory created under it pass runquotad's rule;
#                   the second run left both recorded descriptors exactly as
#                   they were and did not touch the probe's security
#                   descriptor at all (its change time); and, as the negative
#                   control, a sibling directory created plainly under
#                   RUNNER_TEMP is FLAGGED by the same check for an inherited
#                   ACE (Users or Authenticated Users, depending on the VM).
#                   Without that control a check that saw no ACEs at all
#                   would pass.
#   -Phase junction a `t` that is a junction to another directory, in a fresh
#                   RUNNER_TEMP of its own (the job's real RUNNER_TEMP, TEMP
#                   and GITHUB_ENV are not touched): the script must refuse
#                   it, export nothing and leave the target's descriptor as it
#                   was. Two controls: the same harness on a plain fresh
#                   RUNNER_TEMP succeeds, so the refusal is the script's; and
#                   a copy of the script without its reparse-point check DOES
#                   export the junction as TEMP, and a directory created under
#                   that TEMP lands in the target and fails runquotad's rule,
#                   which is the harm the check prevents. (icacls sets the
#                   junction's own DACL and leaves the target's alone, so
#                   that copy reports an owner-only TEMP.)
#   -Phase rewrite  why the rerun check reads a change time: in a fresh
#                   RUNNER_TEMP, after one run, a copy of the script that
#                   always re-applies the DACL leaves the same descriptors
#                   behind, so comparing them cannot tell a rewrite from none,
#                   but it DOES advance the change time of a directory under
#                   `t`, which is the directory `/reset` briefly exposes. The
#                   shipped script run there instead leaves it unchanged.
#
# NTFS sets a file's change time (FILE_BASIC_INFO.ChangeTime) whenever its
# metadata, its security descriptor included, is written. `t`'s own change
# time is not used: tools, PowerShell among them, create and delete files in
# TEMP, which moves it.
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
    [Parameter(Mandatory)] [ValidateSet('seeded', 'rerun', 'applied', 'junction', 'rewrite')] [string] $Phase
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

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class ShortTempChangeTime {
    [StructLayout(LayoutKind.Sequential)]
    struct FileBasicInfo {
        public long CreationTime, LastAccessTime, LastWriteTime, ChangeTime;
        public uint FileAttributes;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int infoClass,
        out FileBasicInfo info, uint size);
    // FILE_READ_ATTRIBUTES; share read, write and delete; OPEN_EXISTING;
    // FILE_FLAG_BACKUP_SEMANTICS (a directory) | FILE_FLAG_OPEN_REPARSE_POINT.
    // Info class 0 is FileBasicInfo.
    public static long Get(string path) {
        using (SafeFileHandle handle = CreateFileW(path, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
            if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateFileW " + path);
            FileBasicInfo info;
            if (!GetFileInformationByHandleEx(handle, 0, out info, (uint)Marshal.SizeOf(typeof(FileBasicInfo))))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "GetFileInformationByHandleEx " + path);
            return info.ChangeTime;
        }
    }
}
'@

# Get-ChangeTime <path> -> its NTFS change time, in 100 ns ticks
function Get-ChangeTime([string] $Path) { [ShortTempChangeTime]::Get($Path) }

Assert-Acl ($env:RUNNER_TEMP) 'RUNNER_TEMP is not set'
$t = Join-Path $env:RUNNER_TEMP 't'
$rerunProbe = Join-Path $t 'rq-rerun-probe\state'
$rerunRecord = Join-Path $env:RUNNER_TEMP 'short-windows-temp-before-rerun.txt'

if ($Phase -in @('junction', 'rewrite')) {
    $PSNativeCommandUseErrorActionPreference = $false
    $bash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
    Assert-Acl (Test-Path -LiteralPath $bash -PathType Leaf) "Git for Windows' bash is not at $bash"
    $script = Join-Path $PSScriptRoot 'short-windows-temp.sh'

    # Invoke-Script <script> <RUNNER_TEMP> -> exit code, output and the
    # GITHUB_ENV it wrote, with this job's own variables restored afterwards.
    function Invoke-Script([string] $Script, [string] $RunnerTemp) {
        $githubEnv = Join-Path $RunnerTemp 'github_env'
        $saved = @{ RUNNER_TEMP = $env:RUNNER_TEMP; GITHUB_ENV = $env:GITHUB_ENV }
        try {
            $env:RUNNER_TEMP = $RunnerTemp
            $env:GITHUB_ENV = $githubEnv
            $out = (& $bash $Script 2>&1 | ForEach-Object { "$_" }) -join "`n"
            $rc = $LASTEXITCODE
        } finally {
            $env:RUNNER_TEMP = $saved.RUNNER_TEMP
            $env:GITHUB_ENV = $saved.GITHUB_ENV
        }
        $exported = if (Test-Path -LiteralPath $githubEnv) { [IO.File]::ReadAllText($githubEnv) } else { '' }
        "exit $rc; GITHUB_ENV '$exported'; output:`n$out" | Out-Host
        [pscustomobject] @{ ExitCode = $rc; Output = $out; Exported = $exported }
    }
    # New-Mutant <line> <replacement> -> a copy of the script with that one
    # line, which must be in it exactly once, replaced
    function New-Mutant([string] $Line, [string] $Replacement) {
        $source = [IO.File]::ReadAllText($script)
        Assert-Acl (([regex]::Matches($source, [regex]::Escape($Line))).Count -eq 1) "'$Line' is not in $script exactly once"
        $mutant = Join-Path $env:RUNNER_TEMP ('short-windows-temp-mutant-' + [Guid]::NewGuid().ToString('N') + '.sh')
        [IO.File]::WriteAllText($mutant, $source.Replace($Line, $Replacement))
        $mutant
    }
}

if ($Phase -eq 'rewrite') {
    $root = Join-Path $env:RUNNER_TEMP ('rewrite-case-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null
    $caseT = Join-Path $root 't'
    $run = Invoke-Script $script $root
    Assert-Acl ($run.ExitCode -eq 0 -and $run.Output -notlike '*leaving its DACL unchanged*') "The first run on a fresh $root did not set t's DACL: exit $($run.ExitCode)"
    $probe = Join-Path $caseT 'rq-probe\state'
    New-Item -ItemType Directory -Path $probe -Force | Out-Null
    $sddl = "$(Format-Dacl $caseT)`n$(Format-Dacl $probe)"
    $changed = Get-ChangeTime $probe
    "After the first run: $caseT and $probe are`n$sddl`n$probe change time $changed"

    # Negative control: a second run that always re-applies (`/reset`, then
    # `/inheritance:r /grant:r`).
    $mutant = New-Mutant 'if [ "$owner_only" = 1 ]; then' 'if false; then'
    Start-Sleep -Milliseconds 100
    $run = Invoke-Script $mutant $root
    Assert-Acl ($run.ExitCode -eq 0) "Negative control: the always-re-applying copy failed: exit $($run.ExitCode)"
    $sddlAfter = "$(Format-Dacl $caseT)`n$(Format-Dacl $probe)"
    $changedAfter = Get-ChangeTime $probe
    Assert-Acl ($sddlAfter -ceq $sddl) "Negative control: re-applying the DACL changed the descriptors from`n$sddl`nto`n$sddlAfter`n(the premise that comparing them cannot see a rewrite is wrong)"
    Assert-Acl ($changedAfter -gt $changed) "Negative control: re-applying the DACL left $probe's change time at $changed (now $changedAfter), so an unchanged change time would not show that the script made no icacls call"
    "Negative control: re-applying left the descriptors identical but moved $probe's change time from $changed to $changedAfter"

    Start-Sleep -Milliseconds 100
    $run = Invoke-Script $script $root
    Assert-Acl ($run.ExitCode -eq 0 -and $run.Output -like '*is already owner-only; leaving its DACL unchanged*') "The shipped script did not recognize the owner-only DACL on its second run: exit $($run.ExitCode)"
    $changedFinal = Get-ChangeTime $probe
    Assert-Acl ($changedFinal -eq $changedAfter) "The shipped script's second run moved $probe's change time from $changedAfter to $changedFinal"
    "The shipped script's second run left $probe's change time at $changedFinal"
    $global:LASTEXITCODE = 0
    return
}

if ($Phase -eq 'junction') {
    # New-JunctionCase -> a fresh RUNNER_TEMP whose `t` is a junction to a
    # sibling directory this account created (and so owns)
    function New-JunctionCase {
        $root = Join-Path $env:RUNNER_TEMP ('junction-case-' + [Guid]::NewGuid().ToString('N'))
        $target = Join-Path $root 'target'
        $link = Join-Path $root 't'
        New-Item -ItemType Directory -Path $target | Out-Null
        New-Item -ItemType Junction -Path $link -Target $target | Out-Null
        $attributes = [IO.File]::GetAttributes($link)
        Assert-Acl ($attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) "$link is not a reparse point: $attributes"
        [pscustomobject] @{ Root = $root; Target = $target; Link = $link; Before = (Format-Dacl $target) }
    }

    # Control: the harness itself runs the script to success on a plain root.
    $plain = Join-Path $env:RUNNER_TEMP ('plain-case-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $plain | Out-Null
    $run = Invoke-Script $script $plain
    $plainT = Join-Path $plain 't'
    Assert-Acl ($run.ExitCode -eq 0) "Control: the script failed on a plain RUNNER_TEMP ($plain), so a refusal below would prove nothing"
    Assert-Acl ($run.Exported -ceq "TEMP=$plainT`nTMP=$plainT`n") "Control: the script exported '$($run.Exported)' for $plain"
    Assert-Acl ((Get-Security $plainT).AreAccessRulesProtected) "Control: $plainT did not get a protected DACL"

    $case = New-JunctionCase
    "$($case.Link) -> $($case.Target), target is $($case.Before)"
    $run = Invoke-Script $script $case.Root
    Assert-Acl ($run.ExitCode -eq 1) "The script did not refuse the junction $($case.Link): exit $($run.ExitCode)"
    Assert-Acl ($run.Output -like '*::error::*is a reparse point*') "The refusal does not name the reparse point: $($run.Output)"
    Assert-Acl ($run.Exported -eq '') "The script exported '$($run.Exported)' despite refusing"
    $after = Format-Dacl $case.Target
    Assert-Acl ($after -ceq $case.Before) "The junction's target changed from $($case.Before) to $after"
    Assert-Acl ([IO.File]::GetAttributes($case.Link).HasFlag([IO.FileAttributes]::ReparsePoint)) "$($case.Link) is no longer a junction"

    # Negative control: without the reparse-point check the script exports
    # the junction as TEMP, and what a tool then creates under TEMP lands in
    # the target, inheriting the target's DACL instead of an owner-only one.
    $mutant = New-Mutant 'if [ "$is_reparse" = 1 ]; then' 'if false; then'
    $case = New-JunctionCase
    $run = Invoke-Script $mutant $case.Root
    Assert-Acl ($run.ExitCode -eq 0 -and $run.Exported -ceq "TEMP=$($case.Link)`nTMP=$($case.Link)`n") "Negative control: without the reparse-point check the script did not export the junction $($case.Link) as TEMP (exit $($run.ExitCode), exported '$($run.Exported)'), so the refusal above is not shown to matter"
    $viaTemp = Join-Path $case.Link 'rq-probe\state'
    New-Item -ItemType Directory -Path $viaTemp -Force | Out-Null
    $inTarget = Join-Path $case.Target 'rq-probe\state'
    Assert-Acl (Test-Path -LiteralPath $inTarget -PathType Container) "Negative control: $viaTemp did not land in the junction's target ($inTarget)"
    $violations = Find-UntrustedWriter $viaTemp
    Assert-Acl ($violations.Count -gt 0) "Negative control: $viaTemp, created under the exported junction, passes runquotad's rule ($(Format-Dacl $viaTemp)), so the junction did no harm here"
    "Negative control: without the check the script exported the junction $($case.Link), whose own DACL became $(Format-Dacl $case.Link); the target stayed $(Format-Dacl $case.Target); $viaTemp landed in $inTarget as $(Format-Dacl $viaTemp), flagged for $($violations -join '; ')"
    "A junction at t is refused and its target left alone"
    $global:LASTEXITCODE = 0
    return
}
Assert-Acl (Test-Path -LiteralPath $t -PathType Container) "$t does not exist"
"account $me; $t is $(Format-Dacl $t)"

if ($Phase -eq 'rerun') {
    New-Item -ItemType Directory -Path $rerunProbe -Force | Out-Null
    $record = "$(Format-Dacl $t)`n$(Format-Dacl $rerunProbe)`n$(Get-ChangeTime $rerunProbe)"
    [IO.File]::WriteAllText($rerunRecord, $record)
    "Before the second run: $t and $rerunProbe are`n$record"
    return
}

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

# The second run made no change: not to t, and not to a directory under it
# that inherits, which is where a /reset would have exposed Users' ACE.
Assert-Acl (Test-Path -LiteralPath $rerunRecord -PathType Leaf) "$rerunRecord is missing: run -Phase rerun between the two runs"
$before = [IO.File]::ReadAllText($rerunRecord)
$after = "$(Format-Dacl $t)`n$(Format-Dacl $rerunProbe)`n$(Get-ChangeTime $rerunProbe)"
Assert-Acl ($after -ceq $before) "The second run changed the descriptors of $t and $rerunProbe, or the probe's change time, from`n$before`nto`n$after"
"The second run left $t and $rerunProbe as they were, and did not write the probe's descriptor (change time unchanged)"

# Negative control: what a directory under RUNNER_TEMP gets without the fix.
$control = Join-Path $env:RUNNER_TEMP ('acl-control-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $control | Out-Null
"$control is $(Format-Dacl $control)"
$violations = Find-UntrustedWriter $control
# Which account the inherited write ACE names depends on the VM, not on the
# image version: on windows-2025-vs2026 20261129.326.1 one VM's D:\a\_temp
# passed down Users (S-1-5-32-545) (CI)(AD) and another Authenticated Users
# (S-1-5-11) modify (2026-12-08). The fix removes whichever it is, so any
# inherited untrusted writer shows the check can see it.
Assert-Acl (@($violations | Where-Object { $_ -like '* inherited=True *' }).Count -gt 0) "Negative control: the check flagged no inherited ACE on $control, so it cannot see the ACEs the fix removes: $($violations -join '; ')"
"Negative control flagged: $($violations -join '; ')"

"$t is owner-only ($($expected -join ', ')), and a directory under it passes runquotad's rule"

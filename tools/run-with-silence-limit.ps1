<#
run-with-silence-limit.ps1 -- run one long command, and end it when it goes
silent or takes too long.

  ./tools/run-with-silence-limit.ps1 -Name build -SilenceMinutes 15 `
    -TotalMinutes 120 -Folders $dir1, $dir2 -ShowFiles 'C:\t\smoke-*\*.log' `
    -FilePath pwsh -ArgumentList '-NoProfile', '-File', 'x.ps1', 'build'

A job's timeout-minutes ends a hung build only when the whole budget is gone,
and leaves nothing that says where it hung. Here the command's output goes to
files, which are followed and printed line by line as they grow. When none of
them has grown for SilenceMinutes, or TotalMinutes have passed, this script

  - prints and saves the evidence, item by item: the names of the command's
    own processes, the last compiler line of its own log, free disk, the size
    of each folder in Folders, memory in use and the page file;
  - then ends the command and every process it started. On Windows a job object
    holds them all; elsewhere they are followed through their parents;
  - exits 124.

Otherwise it exits with the command's own code. It never runs the command
again.

ShowFiles: patterns of further files the command writes to instead of its
output (a compiler's log, a test that prints its log only at the end). They
are followed too: growth is a sign of life, and their lines are printed as
they come.

GrowingFolders: folders the command downloads or unpacks into without printing
anything. A change of their total size is a sign of life. It is looked up about
once a minute, and only while the command is silent.

Heartbeat: the text that starts the lines which a waiting program prints on a
timer. They are printed, and are no sign of life.

The limits are checked by the loop that also prints. If that loop itself stands
still (nobody reads its output, a file system call does not return), a guard
thread, which only looks at a clock, notices after StuckMinutes, or when
TotalMinutes or NotAfter has passed by StuckMinutes: it saves what it can see,
ends the command and then this script's process, with an exit code other than 0.

NotAfter: a time (seconds since 1970) by which the command must have ended,
whatever TotalMinutes allows. A job passes a time a little before its own
limit, so that the evidence is saved before the job is ended.

Files, not pipes: a helper that outlives the command keeps a pipe open, and a
reader of it would wait for the helper.

Every ReportMinutes this script prints a line of its own: how long the command
has run, how long ago it last wrote, and the names of its own processes. A run
that shows neither output nor this line has stalled here, not in the command.

Each poll reads at most 1 MiB of each file, so a file that grows faster than it
is read cannot keep the limits from being checked. A line that grows past 64 KiB
without ending is not shown: one line says how much of it was left out. At the
end, of what is still unread in a file only the last 4 MiB are shown, from a
line start; one line says how many bytes before them were left out.

The evidence names processes and never their command lines or environments.
Everything printed goes through the runner's masking, like any other output.
Only whole lines are printed, so that a masked value is never cut in two.

Runs on PowerShell 7, on Windows and elsewhere (the tests run on Linux); what
a system cannot report is named as not available.
#>
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][double]$SilenceMinutes,
  [Parameter(Mandatory)][double]$TotalMinutes,
  [Parameter(Mandatory)][string]$FilePath,
  [string[]]$ArgumentList = @(),
  [string[]]$Folders = @(),
  [string[]]$ShowFiles = @(),
  [string[]]$GrowingFolders = @(),
  [string]$Heartbeat = '',
  [long]$NotAfter = 0,
  [string]$EvidenceDirectory = '',
  [double]$StuckMinutes = 5,
  [double]$PollSeconds = 2,
  [double]$ReportMinutes = 5
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Name -notmatch '^[a-z0-9-]+$') { throw "the name '$Name' is not a plain word" }
if (-not $EvidenceDirectory) {
  if (-not $env:RUNNER_TEMP) { throw 'RUNNER_TEMP is not set and no EvidenceDirectory is given' }
  $EvidenceDirectory = Join-Path $env:RUNNER_TEMP 'silence-limit'
}
New-Item -ItemType Directory -Force -Path $EvidenceDirectory | Out-Null
$outFile = Join-Path $EvidenceDirectory "$Name.out.log"
$errFile = Join-Path $EvidenceDirectory "$Name.err.log"
$evidenceFile = Join-Path $EvidenceDirectory "$Name.evidence.txt"
$script:lastCompiler = ''
$readBudget = 1MB          # bytes of one file per poll
$finalBudget = 4MB         # the end of a file that the last read shows
$longestLine = 64KB        # characters of an unfinished line that are kept
$cimTimeoutSeconds = 30 # for each question to Windows about its memory
$compiler = '(^|[\s\\/"''])(clang|clang\+\+|gcc|g\+\+|cc|nim)(\.exe)?["'']?\s+\S|^\s*CC: |\[Link\]'

function New-Follower([string]$Path) {
  @{ Path = $Path; Position = [long]0; Rest = ''; Dropped = [long]0; SkipToLine = $false; Decoder = [Text.Encoding]::UTF8.GetDecoder() }
}

# Print the whole lines a file gained. True when it gained more than heartbeats.
function Read-Follower($Follower, [switch]$Final) {
  $alive = $false
  try {
    $stream = [IO.File]::Open($Follower.Path, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
  } catch [IO.IOException], [UnauthorizedAccessException] {
    return $false
  }
  try {
    if ($stream.Length -lt $Follower.Position) { $Follower.Position = [long]0 }
    if ($Final -and $stream.Length - $Follower.Position -gt $finalBudget) {
      # The end is what tells where it stopped: show that, from a line start.
      $skip = $stream.Length - $finalBudget - $Follower.Position
      if ($Follower.Dropped) {
        [Console]::Out.WriteLine("($($Follower.Dropped + $Follower.Rest.Length) characters of one line in $($Follower.Path) are not shown)")
      }
      [Console]::Out.WriteLine("($skip bytes of $($Follower.Path) before its last $($finalBudget / 1MB) MiB are not shown)")
      $Follower.Position = $stream.Length - $finalBudget
      $Follower.Decoder.Reset()
      $Follower.Rest = ''
      $Follower.Dropped = [long]0
      $Follower.SkipToLine = $true
    }
    [void]$stream.Seek($Follower.Position, 'Begin')
    $bytes = [byte[]]::new(65536)
    $chars = [char[]]::new(65537)
    $read = [long]0
    $count = 0
    $budget = $(if ($Final) { $finalBudget } else { $readBudget })
    while ($read -lt $budget -and ($count = $stream.Read($bytes, 0, $bytes.Length)) -gt 0) {
      $read += $count
      $Follower.Position += $count
      $decoded = $Follower.Decoder.GetChars($bytes, 0, $count, $chars, 0)
      $Follower.Rest += [string]::new($chars, 0, $decoded)
      if ($Follower.SkipToLine) {
        $start = $Follower.Rest.IndexOf("`n")
        if ($start -lt 0) { $Follower.Rest = ''; continue }
        $Follower.Rest = $Follower.Rest.Substring($start + 1)
        $Follower.SkipToLine = $false
      }
      $cut = $Follower.Rest.LastIndexOf("`n")
      if ($cut -ge 0) {
        $lines = $Follower.Rest.Substring(0, $cut + 1)
        $Follower.Rest = $Follower.Rest.Substring($cut + 1)
        if ($Follower.Dropped) {
          # The end of a line whose start was left out: it is not shown either.
          $first = $lines.IndexOf("`n")
          $Follower.Dropped += $first
          [Console]::Out.WriteLine("($($Follower.Dropped) characters of one line in $($Follower.Path) are not shown)")
          $Follower.Dropped = [long]0
          $lines = $lines.Substring($first + 1)
          $alive = $true
        }
        foreach ($line in $lines.Split("`n")) {
          if ($line -match $compiler) { $script:lastCompiler = $line.Trim() }
          # What a terminal would show: the text after the last carriage return.
          $shown = $line.TrimEnd("`r").Split("`r")[-1]
          if ($shown.Trim() -and -not ($Heartbeat -and $shown.Contains($Heartbeat))) { $alive = $true }
        }
        [Console]::Out.Write($lines)
      }
      if ($Follower.Rest.Length -gt $longestLine) {
        $Follower.Dropped += $Follower.Rest.Length
        $Follower.Rest = ''
        $alive = $true
      }
      # An unfinished line, such as a compiler's progress dots, counts too,
      # unless it is the start of a heartbeat.
      $rest = $Follower.Rest
      if ($rest -and -not ($Heartbeat -and ($Heartbeat.StartsWith($rest) -or $rest.StartsWith($Heartbeat)))) {
        $alive = $true
      }
    }
    $atEnd = $count -eq 0
  } finally {
    $stream.Dispose()
  }
  if ($Final -and -not $atEnd) {
    # It grew while it was read. A line cut here is not printed.
    [Console]::Out.WriteLine("(what $($Follower.Path) gained while it was read last is not shown)")
    $Follower.Dropped = [long]0
    $Follower.Rest = ''
  }
  if ($Final -and $Follower.Dropped) {
    [Console]::Out.WriteLine("($($Follower.Dropped + $Follower.Rest.Length) characters of one line in $($Follower.Path) are not shown)")
    $Follower.Dropped = [long]0
    $Follower.Rest = ''
  }
  if ($Final -and $Follower.Rest) {
    [Console]::Out.WriteLine($Follower.Rest)
    $Follower.Rest = ''
  }
  [Console]::Out.Flush()
  $alive
}

# A Windows job object: every process that the command starts belongs to it,
# also one whose parent has ended.
$jobType = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public sealed class CommandJob {
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern IntPtr CreateJobObjectW(IntPtr attributes, string name);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool TerminateJobObject(IntPtr job, uint code);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool QueryInformationJobObject(IntPtr job, int kind, IntPtr buffer, uint size, IntPtr returned);
  readonly IntPtr job;
  public CommandJob(IntPtr process) {
    job = CreateJobObjectW(IntPtr.Zero, null);
    if (job == IntPtr.Zero || !AssignProcessToJobObject(job, process)) throw new Win32Exception();
  }
  public int[] ProcessIds() {
    const int room = 4096;                       // ids; a build has far fewer
    int size = 8 + room * IntPtr.Size;
    IntPtr buffer = Marshal.AllocHGlobal(size);  // two DWORDs, then the ids
    try {
      if (!QueryInformationJobObject(job, 3, buffer, (uint)size, IntPtr.Zero)) throw new Win32Exception();
      int[] ids = new int[Marshal.ReadInt32(buffer, 4)];
      for (int i = 0; i < ids.Length; i++) ids[i] = (int)Marshal.ReadIntPtr(buffer, 8 + i * IntPtr.Size);
      return ids;
    } finally { Marshal.FreeHGlobal(buffer); }
  }
  public void End() { if (!TerminateJobObject(job, 124)) throw new Win32Exception(); }
}
'@

# The guard thread. It uses no PowerShell and writes only from threads that it
# waits for a few seconds, because either can be what stands still.
$guardType = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
public sealed class LoopGuard {
  [DllImport("kernel32.dll")]
  static extern bool TerminateProcess(IntPtr process, uint code);
  readonly Process command;
  readonly Action endJob;
  readonly string evidence;
  readonly string[] files;
  readonly double stuckMs, totalMs;
  readonly long notAfter;
  readonly Stopwatch clock = Stopwatch.StartNew();
  long lastTurn;
  volatile bool over;
  volatile string at = "start";
  public LoopGuard(Process command, Action endJob, string evidence, string[] files, double stuckMinutes, double totalMinutes, long notAfter) {
    this.command = command; this.endJob = endJob; this.evidence = evidence; this.files = files;
    stuckMs = stuckMinutes * 60000; totalMs = totalMinutes * 60000; this.notAfter = notAfter;
    var thread = new Thread(Watch);
    thread.IsBackground = true;
    thread.Start();
  }
  public void Turn(string where) { at = where; Interlocked.Exchange(ref lastTurn, clock.ElapsedMilliseconds); }
  public void Stop() { over = true; }
  void Save(string line) { try { File.AppendAllText(evidence, line + "\n"); } catch (Exception) { } }
  void Watch() {
    while (true) {
      Thread.Sleep(500);
      if (over) return;
      double now = clock.ElapsedMilliseconds, still = now - Interlocked.Read(ref lastTurn);
      long late = notAfter == 0 ? 0 : DateTimeOffset.UtcNow.ToUnixTimeSeconds() - notAfter;
      if (still < stuckMs && now < totalMs + stuckMs && late * 1000 < stuckMs) continue;
      string first = "the limit's own loop stands still for " + Math.Round(still / 1000) + " s at: " + at + "; the guard ends the command";
      // Each part in a thread of its own, for a few seconds: none may keep the
      // end away, neither a file that does not answer nor an unread output.
      Bounded(() => {
        Save(first);
        foreach (string file in files) {
          var info = new FileInfo(file);
          Save("  " + info.Name + ": " + info.Length + " bytes, last written " + Math.Round((DateTime.UtcNow - info.LastWriteTimeUtc).TotalSeconds) + " s ago");
        }
        Save("  the command has " + (command.HasExited ? "ended" : "not ended"));
      });
      Bounded(() => { using (var output = Console.OpenStandardError()) { var text = System.Text.Encoding.UTF8.GetBytes("::error::" + first + "\n"); output.Write(text, 0, text.Length); } });
      Bounded(() => { if (endJob != null) endJob(); else command.Kill(true); }, 20000);
      Process self = Process.GetCurrentProcess();
      if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) TerminateProcess(self.Handle, 124);
      self.Kill();
      return;
    }
  }
  void Bounded(Action action, int milliseconds = 3000) {
    var thread = new Thread(() => { try { action(); } catch (Exception) { } });
    thread.IsBackground = true;
    thread.Start();
    thread.Join(milliseconds);
  }
}
'@

function Get-OwnProcessNames([int]$Root) {
  if ($script:job) {
    foreach ($id in $script:job.ProcessIds()) {
      $one = Get-Process -Id $id -ErrorAction SilentlyContinue
      if ($one) { "$($one.ProcessName) ($id)" }
    }
    return
  }
  $all = Get-Process | ForEach-Object {
    $parent = $_.Parent
    [pscustomobject]@{ Id = $_.Id; Parent = $(if ($parent) { $parent.Id } else { 0 }); Name = $_.ProcessName }
  }
  $own = [Collections.Generic.HashSet[int]]::new()
  [void]$own.Add($Root)
  do {
    $before = $own.Count
    foreach ($process in $all) { if ($own.Contains($process.Parent)) { [void]$own.Add($process.Id) } }
  } while ($own.Count -gt $before)
  $all | Where-Object { $own.Contains($_.Id) } | Sort-Object Id | ForEach-Object { "$($_.Name) ($($_.Id))" }
}

function Get-FolderBytes([string]$Folder) {
  $options = [IO.EnumerationOptions]::new()
  $options.RecurseSubdirectories = $true
  $options.IgnoreInaccessible = $true
  $options.AttributesToSkip = [IO.FileAttributes]::ReparsePoint   # count hidden files too
  $sum = [long]0
  $count = 0
  foreach ($file in [IO.DirectoryInfo]::new($Folder).EnumerateFiles('*', $options)) {
    $sum += $file.Length
    if (++$count % 2000 -eq 0) { $script:guard.Turn("measuring $Folder") }
  }
  $sum
}
function Get-FolderMiB([string]$Folder) { [math]::Round((Get-FolderBytes $Folder) / 1MB) }

function Stop-Command {
  if ($script:job) { $script:job.End() } else { $process.Kill($true) }
}

# One item of evidence, printed and saved at once. An item that fails says so
# and the others still come.
function Save-Evidence([string]$Line) {
  Write-Host $Line
  # A full disk must not keep the next item, or the end of the command, away.
  try { Add-Content -LiteralPath $evidenceFile -Value $Line } catch {
    Write-Host "  (not saved: $($_.Exception.Message))"
  }
}

function Add-Evidence([string]$Label, [scriptblock]$Read) {
  $script:guard.Turn("evidence: $Label")
  try { $value = @(& $Read) -join ', ' } catch { $value = "not available: $($_.Exception.Message)" }
  if (-not $value) { $value = 'none' }
  Save-Evidence "  ${Label}: $value"
}

function Write-Evidence([string]$Why, [int]$Root) {
  Save-Evidence "$Name is being ended: $Why"
  Add-Evidence 'its own running processes' { Get-OwnProcessNames $Root }
  Add-Evidence 'last compiler line of its log' {
    $script:lastCompiler.Substring(0, [math]::Min(2000, $script:lastCompiler.Length))
  }
  foreach ($folder in $Folders) {
    Add-Evidence "size of $folder" { "$(Get-FolderMiB $folder) MiB" }
    Add-Evidence "free on the disk of $folder" {
      "$([math]::Round([IO.DriveInfo]::new([IO.Path]::GetFullPath($folder)).AvailableFreeSpace / 1MB)) MiB"
    }
  }
  Add-Evidence 'memory in use' {
    if (-not $IsWindows) { throw 'read on Windows only' }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec $cimTimeoutSeconds -Property TotalVisibleMemorySize, FreePhysicalMemory
    "$([math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1KB)) of $([math]::Round($os.TotalVisibleMemorySize / 1KB)) MiB"
  }
  Add-Evidence 'page file' {
    if (-not $IsWindows) { throw 'read on Windows only' }
    Get-CimInstance -ClassName Win32_PageFileUsage -OperationTimeoutSec $cimTimeoutSeconds -Property AllocatedBaseSize, CurrentUsage |
      ForEach-Object { "$($_.CurrentUsage) of $($_.AllocatedBaseSize) MiB in use" }
  }
}

$start = @{
  FilePath               = $FilePath
  RedirectStandardOutput = $outFile
  RedirectStandardError  = $errFile
  PassThru               = $true
}
if ($ArgumentList.Count) {
  # Start-Process joins the arguments with spaces and quotes none of them.
  $start.ArgumentList = @(foreach ($argument in $ArgumentList) {
    if ($argument -match '"|\s.*\\$|^$') { throw "an argument like this is not supported: '$argument'" }
    if ($argument -match '\s') { "`"$argument`"" } else { $argument }
  })
}
if ($IsWindows) { $start.NoNewWindow = $true }
# Compiled first, so that the command joins its job as soon as it has started.
if ($IsWindows) { Add-Type -TypeDefinition $jobType }
Add-Type -TypeDefinition $guardType
$process = Start-Process @start
$null = $process.Handle   # without it ExitCode stays empty after the exit
$script:job = $null
if ($IsWindows) {
  try { $script:job = [CommandJob]::new($process.Handle) } catch {
    # It has ended already, or Windows refused: its parents' tree has to do.
    Write-Host "$Name runs without a job object: $($_.Exception.Message)"
  }
}
$endJob = if ($script:job) { [Action]$script:job.End } else { $null }
$script:guard = [LoopGuard]::new($process, $endJob, $evidenceFile, @($outFile, $errFile), $StuckMinutes, $TotalMinutes, $NotAfter)
try {
  $followers = [ordered]@{ $outFile = (New-Follower $outFile); $errFile = (New-Follower $errFile) }
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $lastGrowth = [timespan]::Zero
  $lastReport = [timespan]::Zero
  $why = ''
  $folderSize = -1
  $folderLook = [timespan]::Zero
  $folderMinutes = [math]::Min(1, $SilenceMinutes / 4)
  while ($true) {
    $script:guard.Turn('waiting for the command')
    $exited = $process.WaitForExit([int]($PollSeconds * 1000))
    if ($ShowFiles) {
      $script:guard.Turn('looking for files to show')
      foreach ($file in @(Get-ChildItem -Path $ShowFiles -File -ErrorAction SilentlyContinue)) {
        if (-not $followers.Contains($file.FullName)) { $followers[$file.FullName] = New-Follower $file.FullName }
      }
    }
    foreach ($follower in @($followers.Values)) {
      $script:guard.Turn("reading and printing $($follower.Path)")
      if (Read-Follower $follower) { $lastGrowth = $clock.Elapsed }
    }
    if ($exited) {
      # Outside Windows PowerShell itself copies the output into the files and
      # can still be at it when the command has ended: read until nothing comes,
      # for 30 seconds at most (a helper that outlives the command may write on).
      $drained = [Diagnostics.Stopwatch]::StartNew()
      do {
        Start-Sleep -Milliseconds 300
        $more = $false
        $script:guard.Turn('reading the last output')
        foreach ($follower in @($followers.Values)) { if (Read-Follower $follower) { $more = $true } }
      } while ($more -and $drained.Elapsed.TotalSeconds -lt 30)
      foreach ($follower in @($followers.Values)) { [void](Read-Follower $follower -Final) }
      break
    }
    if ($GrowingFolders -and ($clock.Elapsed - $lastGrowth).TotalMinutes -ge $folderMinutes -and
        ($clock.Elapsed - $folderLook).TotalMinutes -ge $folderMinutes) {
      $size = [long]0
      foreach ($folder in $GrowingFolders) {
        $script:guard.Turn("measuring $folder")
        try { $size += Get-FolderBytes $folder } catch { $size += 0 }   # not there yet, or changing
      }
      if ($folderSize -ge 0 -and $size -ne $folderSize) { $lastGrowth = $clock.Elapsed }
      $folderSize = $size
      $folderLook = $clock.Elapsed
    }
    if ($ReportMinutes -gt 0 -and ($clock.Elapsed - $lastReport).TotalMinutes -ge $ReportMinutes) {
      $script:guard.Turn('reporting')
      $lastReport = $clock.Elapsed
      try { $names = @(Get-OwnProcessNames $process.Id) -join ', ' } catch { $names = "not available: $($_.Exception.Message)" }
      Write-Host ("${Name}: running for {0:0.0} minutes, last output {1:0.0} minutes ago; its own processes: {2}" -f
        $clock.Elapsed.TotalMinutes, ($clock.Elapsed - $lastGrowth).TotalMinutes, $(if ($names) { $names } else { 'none' }))
    }
    if (($clock.Elapsed - $lastGrowth).TotalMinutes -ge $SilenceMinutes) {
      $why = "no output for $SilenceMinutes minutes"
    } elseif ($clock.Elapsed.TotalMinutes -ge $TotalMinutes) {
      $why = "not finished after $TotalMinutes minutes"
    }
    if ($NotAfter -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $NotAfter) {
      $why = 'the time of the whole job is used up'
    }
    if ($why) { break }
  }
  if (-not $why) {
    Write-Host "$Name ended with exit code $($process.ExitCode) after $([math]::Round($clock.Elapsed.TotalMinutes, 1)) minutes"
    exit $process.ExitCode
  }
  $script:guard.Turn('writing the evidence')
  Write-Evidence $why $process.Id
  $script:guard.Turn('ending the command')
  try {
    Stop-Command
    if (-not $process.WaitForExit(30000)) { Save-Evidence '  it did not end within 30 seconds' }
  } catch {
    Save-Evidence "  ending it failed: $($_.Exception.Message)"
  }
  foreach ($follower in @($followers.Values)) { [void](Read-Follower $follower -Final) }
  Write-Host "::error::${Name}: $why. It was ended and is not run again; the evidence is above."
  exit 124
} finally {
  # Also after an error in this script: the command does not run on without its
  # limits, and the guard does not end a caller that goes on.
  $script:guard.Stop()
  if (-not $process.HasExited) { try { Stop-Command } catch { Write-Host "ending $Name failed: $($_.Exception.Message)" } }
}

<#
  PSWorker - a persistent PowerShell runspace per Claude Code session.

  Each tool call is a fresh, short-lived pwsh process. Invoke-Worker sends the
  scriptblock to a long-lived worker instead, so variables, functions, modules,
  loaded assemblies and authenticated in-memory clients survive between calls.
#>

Set-StrictMode -Off

$script:WorkerScript = Join-Path $PSScriptRoot 'Worker.ps1'

# Seven properties would auto-format as a list - one block per call, hundreds of lines into
# a context this exists to keep small. Four keeps it a table; the rest stay reachable by name.
Update-TypeData -TypeName PSWorker.HistoryEntry -DefaultDisplayPropertySet Id, DurationMs, Ok, Code -Force

function Resolve-SessionId([string]$SessionId) {
    if ($SessionId) { return $SessionId }
    if ($env:CLAUDE_CODE_SESSION_ID) { return $env:CLAUDE_CODE_SESSION_ID }
    $null
}

function Get-PipeName([string]$SessionId) { "ClaudePSWorker-$SessionId" }

# The worker listens on a fresh pipe instance as soon as it accepts one, even while calls run, so
# the first attempt normally connects at once. When it does not, the worker's mutex decides: free
# means no worker ($null, nothing was sent); held means it is starting or its loop is occupied, and
# the connect waits.
# 15 s: a choice, far above the 0.9 s a worker took to start when measured.
function Send-Request([hashtable]$Request, [int]$WaitMs, [string]$Pipe, [int]$ConnectMs = 15000, [switch]$Look) {
    $session = $Pipe -replace '^ClaudePSWorker-', ''
    # a request to its own session's worker re-declares the live Claude process, which the worker
    # adopts; one aimed at another session's worker never does, or that worker would die with us.
    # Nor does -Look, a listing or a sweep: a claude started from a tool call inherits the outer
    # session's id, and would take the outer worker with it when it ends
    if (-not $Look -and $env:CLAUDE_PID -and $session -eq $env:CLAUDE_CODE_SESSION_ID) { $Request.parentPid = [int]$env:CLAUDE_PID }
    # serialized before connecting: the worker allows 5 s between accept and the request line
    $line = $Request | ConvertTo-Json -Depth 8 -Compress
    $client = [System.IO.Pipes.NamedPipeClientStream]::new('.', $Pipe, [System.IO.Pipes.PipeDirection]::InOut)
    try {
        try { $client.Connect(0) }
        catch {
            if (-not (Test-WorkerAlive $session)) { return $null }
            try { $client.Connect($ConnectMs) }
            catch {
                if (-not (Test-WorkerAlive $session)) { return $null }
                return [pscustomobject]@{ ok = $false; errors = @('worker process is present but did not accept a connection (busy or hung)') }
            }
        }
        $enc = [System.Text.UTF8Encoding]::new($false)
        $writer = [System.IO.StreamWriter]::new($client, $enc, 4096, $true); $writer.AutoFlush = $true
        $reader = [System.IO.StreamReader]::new($client, $enc, $false, 4096, $true)
        try { $writer.WriteLine($line) }
        catch { return [pscustomobject]@{ ok = $false; errors = @("worker dropped the connection before the request was sent: $($_.Exception.Message)") } }

        $read = $reader.ReadLineAsync()
        if (-not $read.Wait($WaitMs)) { return [pscustomobject]@{ ok = $false; errors = @('worker did not answer in time; connection abandoned') } }
        if (-not $read.Result) { return [pscustomobject]@{ ok = $false; errors = @('worker closed the connection without a response') } }
        # tells the worker the reply arrived; without it a held result stays held
        try { $writer.WriteLine('ack') } catch { }
        try { return ($read.Result | ConvertFrom-Json) }
        catch { return [pscustomobject]@{ ok = $false; errors = @("unparseable worker response: $_") } }
    } finally { $client.Dispose() }
}

# $null = no worker for this session. An object with ok=$false = worker present but busy/hung.
# ping is idempotent, so a lost response is safe to retry - unlike exec, which is never retried.
function Test-Worker([string]$SessionId) {
    $pipe = Get-PipeName $SessionId
    foreach ($attempt in 1..3) {
        $r = Send-Request @{ op = 'ping' } 8000 $pipe
        if ($null -eq $r -or $r.ok) { return $r }
        Start-Sleep -Milliseconds 200
    }
    $r
}

# A worker holds a mutex named after its session for as long as its process lives, killed included:
# the system frees it. Taking it here therefore means that no worker exists.
function Test-WorkerAlive([string]$SessionId) {
    $mutex = $null
    try {
        if (-not [System.Threading.Mutex]::TryOpenExisting("Global\$(Get-PipeName $SessionId)", [ref]$mutex)) { return $false }
        if (-not $mutex.WaitOne(0)) { return $true }
        $mutex.ReleaseMutex()
        $false
    }
    catch [System.Threading.AbandonedMutexException] { $mutex.ReleaseMutex(); $false }   # killed; the wait took it over
    catch [System.UnauthorizedAccessException] { $true }   # exists, but belongs to an elevated worker
    finally { if ($mutex) { $mutex.Dispose() } }
}

# Every live worker: the pipes name the sessions, each worker says the rest itself. One that does not
# answer is found by its command line. Its parent is then unknown (0): the command line names the
# first one, and it may have adopted another since.
function Get-WorkerProcess {
    $folder, $prefix = if ($IsWindows) { '\\.\pipe\', '' } else { [System.IO.Path]::GetTempPath(), 'CoreFxPipe_' }
    $start = $prefix + (Get-PipeName '')
    $sessions = [System.IO.Directory]::GetFiles($folder, "$start*") |
        ForEach-Object { [System.IO.Path]::GetFileName($_).Substring($start.Length) } | Sort-Object -Unique
    foreach ($session in $sessions) {
        $r = Send-Request @{ op = 'ping' } 1500 (Get-PipeName $session) -ConnectMs 1800 -Look
        if (-not $r) { continue }   # ended; off Windows a killed worker leaves its socket file behind
        if ($r.ok) {
            # a result nobody has collected yet counts as busy: a sweep must not lose it
            $state = if (@($r.running).Count -or @($r.unclaimed).Count) { 'busy' } else { 'idle' }
            [pscustomobject]@{ ProcessId = [int]$r.pid; SessionId = $session; ParentPid = [int]$r.parentPid; State = $state }
        }
        else { Find-WorkerProcess $session }
    }
}
function Find-WorkerProcess([string]$SessionId) {
    if ($IsWindows) { Import-ProcessNative }
    foreach ($p in Get-Process pwsh -ErrorAction SilentlyContinue) {
        # not Get-Process's CommandLine on Windows: it asks WMI, once per process
        $line = if ($IsWindows) { [PSWorkerNative.Processes]::CommandLine($p.Id) } else { $p.CommandLine }
        if ($line -notmatch "-SessionId `"?$([regex]::Escape($SessionId))`"? -PipeName ") { continue }
        [pscustomobject]@{ ProcessId = $p.Id; SessionId = $SessionId; ParentPid = 0; State = 'no answer' }
    }
}
function New-WorkerProcess([string]$SessionId, [bool]$NoWorkerProfile) {
    $argList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $script:WorkerScript, '-SessionId', $SessionId, '-PipeName', (Get-PipeName $SessionId))
    if ($env:CLAUDE_PID) { $argList += @('-ParentPid', $env:CLAUDE_PID) }
    if ($NoWorkerProfile) { $argList += '-NoWorkerProfile' }
    if ($IsWindows) {
        $proc = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList $argList -WindowStyle Hidden -PassThru
    } else {
        # No hidden window off Windows. Redirected, because a worker holding the caller's stdout
        # keeps the tool call from returning.
        $log = Join-Path ([System.IO.Path]::GetTempPath()) "pwsh-worker-$SessionId"
        $proc = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList $argList -PassThru `
            -RedirectStandardOutput "$log.out" -RedirectStandardError "$log.err"
    }

    # Ends when the pipe answers or the process exits. It also exits when a worker started at the
    # same moment by another call holds the session: the ping then reaches that one.
    $probe = [System.IO.Pipes.NamedPipeClientStream]::new('.', (Get-PipeName $SessionId), [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::Asynchronous)
    try { $null = [System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]@($probe.ConnectAsync(15000), $proc.WaitForExitAsync())) }
    finally { $probe.Dispose() }
    $p = Test-Worker $SessionId
    if ($p -and $p.ok) { $p }
}

# Parent pid by pid, for every process. Not Win32_Process: on a machine where that class was slow
# each query took 5-6 s, and Get-Process -Id n | % Parent about 70 ms per process.
function Get-ParentMap {
    if (-not $IsWindows) {
        $map = [System.Collections.Generic.Dictionary[int, int]]::new()
        foreach ($row in (& /bin/ps -A -o 'pid=,ppid=')) { $c, $p = -split $row; $map[[int]$c] = [int]$p }
        return $map
    }
    Import-ProcessNative
    [PSWorkerNative.Processes]::Parents()
}
function Import-ProcessNative {
    if (-not ('PSWorkerNative.Processes' -as [type])) {
        Add-Type -TypeDefinition @"
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
namespace PSWorkerNative {
    public static class Processes {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct Entry { public uint size, usage, pid; public IntPtr heap; public uint module, threads, parent; public int priority; public uint flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string exe; }
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr h, ref Entry e);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr h, ref Entry e);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        public static Dictionary<int, int> Parents() {
            var map = new Dictionary<int, int>();
            IntPtr h = CreateToolhelp32Snapshot(2, 0);
            if (h == new IntPtr(-1)) throw new System.ComponentModel.Win32Exception();
            try {
                var e = new Entry(); e.size = (uint)Marshal.SizeOf(typeof(Entry));
                for (bool ok = Process32FirstW(h, ref e); ok; ok = Process32NextW(h, ref e)) map[(int)e.pid] = (int)e.parent;
            } finally { CloseHandle(h); }
            return map;
        }
        [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
        [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int kind, IntPtr buffer, int size, out int needed);
        public static string CommandLine(int pid) {
            IntPtr h = OpenProcess(0x1000, false, pid);   // PROCESS_QUERY_LIMITED_INFORMATION
            if (h == IntPtr.Zero) return null;
            IntPtr buffer = IntPtr.Zero;
            try {
                int size;
                NtQueryInformationProcess(h, 60, IntPtr.Zero, 0, out size);   // ProcessCommandLineInformation
                if (size <= 0) return null;
                buffer = Marshal.AllocHGlobal(size);
                if (NtQueryInformationProcess(h, 60, buffer, size, out size) != 0) return null;
                // a UNICODE_STRING: length in bytes, then the text's address
                return Marshal.PtrToStringUni(Marshal.ReadIntPtr(buffer, IntPtr.Size), (ushort)Marshal.ReadInt16(buffer) / 2);
            } finally { if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer); CloseHandle(h); }
        }
    }
}
"@
    }
}

# Processes a worker's calls started (Start-Job children, native exes) are found by parent pid.
# A kill-on-close job object did not hold them: under this pwsh 7 (MSIX build) children landed
# outside the job, under Windows PowerShell 5.1 inside it. A child must be younger than its parent, so a reused
# pid never matches. Collect the tree before killing anything - a dead root has no tree.
function Get-ProcessTree([int]$RootPid) {
    $root = Get-Process -Id $RootPid -ErrorAction SilentlyContinue
    if (-not $root) { return @() }
    $children = @{}
    foreach ($e in (Get-ParentMap).GetEnumerator()) {
        if (-not $children.ContainsKey($e.Value)) { $children[$e.Value] = [System.Collections.Generic.List[int]]::new() }
        $children[$e.Value].Add($e.Key)
    }
    $found = [System.Collections.Generic.List[object]]::new()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([pscustomobject]@{ ProcessId = $RootPid; CreationDate = $root.StartTime })
    while ($queue.Count) {
        $p = $queue.Dequeue()
        foreach ($c in @($children[$p.ProcessId])) {
            if (-not $c -or $c -eq $p.ProcessId) { continue }
            $started = try { (Get-Process -Id $c -ErrorAction Stop).StartTime } catch { $null }   # exited, or not ours to stop
            if (-not $started -or $started -lt $p.CreationDate) { continue }
            $n = [pscustomobject]@{ ProcessId = $c; CreationDate = $started }
            $found.Add($n); $queue.Enqueue($n)
        }
    }
    $found
}
# Kills what Get-ProcessTree collected, skipping any pid that has since exited and been reused.
function Stop-ProcessTree([object[]]$Tree) {
    foreach ($n in $Tree) {
        try {
            $p = Get-Process -Id $n.ProcessId -ErrorAction Stop
            if ([Math]::Abs(($p.StartTime - $n.CreationDate).TotalSeconds) -lt 1) { $p | Stop-Process -Force -ErrorAction Stop }
        } catch { }
    }
}

function Remove-WorkerProcess([string]$SessionId) {
    # Teardown must fit SessionEnd's 30s hook budget. The worker answers shutdown even while a
    # call runs, but a hung one would not: bound the probe and the shutdown send hard, and
    # fall back to killing this session's worker process directly rather than waiting on it.
    $pipe = Get-PipeName $SessionId
    $ping = Send-Request @{ op = 'ping' } 1500 $pipe -ConnectMs 1800
    if ($ping -and $ping.ok) {
        $workerPid = $ping.pid
        $proc = Get-Process -Id $workerPid -ErrorAction SilentlyContinue
        # the worker stops its own children on the way out; this catches them if it is killed first
        $tree = @(Get-ProcessTree $workerPid)
        $null = Send-Request @{ op = 'shutdown' } 1500 $pipe -ConnectMs 1800
        $how = 'graceful'
        # 3 s: the worker's own exit compiles the process lister and walks its children first
        if ($proc -and -not $proc.WaitForExit(3000)) {
            $how = 'forced after graceful timeout'
            Stop-Process -Id $workerPid -Force -ErrorAction SilentlyContinue
            $null = $proc.WaitForExit(2000)
        }
        Stop-ProcessTree $tree
        return "stopped $workerPid ($how)"
    }
    # absent, busy, or hung: sweep only this session's worker process. A busy worker is
    # killed outright rather than waited on - the session is ending, so whatever it was
    # mid-running (a pac/az call, a Start-Job) is abandoned, same as any other timeout.
    $stale = @(if ($ping) { Find-WorkerProcess $SessionId })
    foreach ($s in $stale) {
        $tree = @(Get-ProcessTree $s.ProcessId)
        Stop-Process -Id $s.ProcessId -Force -ErrorAction SilentlyContinue
        Stop-ProcessTree $tree
    }
    $(if ($stale) { "busy/unresponsive; force-killed $($stale.ProcessId -join ',')" } else { 'no worker for this session' })
}

# $using:x, the Invoke-Command idiom for injecting a caller variable, has no meaning to the
# worker: it never sees the calling scope. Each one is resolved here and the reference is
# rewritten to an index into $global:__PwUsing, which the worker sets before the code runs.
# The rewrite is written as $(...) so it also works inside a double-quoted string.
function Expand-UsingVariable([string]$Body, [System.Management.Automation.SessionState]$Caller) {
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Body, [ref]$null, [ref]$null)
    $found = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.UsingExpressionAst] }, $true) |
            Sort-Object { $_.Extent.StartOffset })
    if (-not $found) { return @{ code = $Body; values = @() } }

    $values = @()
    foreach ($u in $found) {
        $sub = $u.SubExpression
        if ($sub -is [System.Management.Automation.Language.VariableExpressionAst]) {
            # the plain form, resolved directly so an undefined name gives a useful error
            $name = $sub.VariablePath.UserPath
            $var = $Caller.PSVariable.Get($name)
            if (-not $var) { throw "the value of the using variable '`$$name' cannot be retrieved because it is not defined here" }
            $values += , $var.Value
        } else {
            # $using:obj.Prop and friends: evaluate in the caller's scope. The extent still
            # carries the `using:` scope prefix, which only Invoke-Command may parse, so it
            # is dropped before the expression is rebuilt.
            $expr = $sub.Extent.Text -replace '(?i)\$using:', '$'
            $r = @($Caller.InvokeCommand.InvokeScript($Caller,
                    [scriptblock]::Create($expr), $null))
            $values += , $(if ($r.Count -eq 1) { $r[0] } elseif ($r.Count -eq 0) { $null } else { $r })
        }
    }

    # replace back-to-front so earlier extents keep their offsets
    for ($i = $found.Count - 1; $i -ge 0; $i--) {
        $e = $found[$i].Extent
        $Body = $Body.Substring(0, $e.StartOffset) + "`$(`$global:__PwUsing[$i])" + $Body.Substring($e.EndOffset)
    }
    @{ code = $Body; values = $values }
}

function Assert-SessionId([string]$SessionId) {
    $id = Resolve-SessionId $SessionId
    if (-not $id) { throw 'No session id: CLAUDE_CODE_SESSION_ID is unset and -SessionId was not given.' }
    $id
}

<#
.SYNOPSIS
  Run a scriptblock in this session's persistent worker runspace.
.DESCRIPTION
  The scriptblock is parsed by PowerShell in the calling process, so syntax errors fail
  before anything is dispatched, and its variables resolve in the worker rather than being
  expanded by the caller. Everything the runspace holds survives to the next call:
  variables, functions, aliases, imported modules, loaded assemblies, preferences, the
  working directory, $Error, and background jobs.

  Caller values reach the worker two ways: -ArgumentList, feeding $args or a param() block,
  and $using:x, resolved in the caller exactly as Invoke-Command resolves it.

  Metadata for the call - duration, worker pid, runspace id, lane, location - is left in
  $global:PwLastResult, and -Verbose prints a one-line summary of it.

  Lanes. Calls run on the main runspace, which holds the session's state. A call arriving
  while main is busy runs on a side runspace instead, seeded with main's global variables and
  its non-module functions; the reply warns when that happened. On a side lane:
    - assignments stay there and never reach main; changes made inside a shared object
      ($h.Add(...)) are seen by both lanes;
    - modules load fresh, never shared with main. An Exchange Online sign-in made on main was
      usable there, 40 concurrent calls clean; other modules' sign-ins (Connect-SPOService,
      PnP) are untested - run those with -Lane Main;
    - variables holding scriptblocks or module objects are not copied, since calling one
      would wait for main; code nested inside objects (class instances, script methods) is
      copied and has not been tested there;
    - a reused side lane is reset first: what an earlier side call assigned or defined is gone,
      though modules it imported stay loaded.
  All 4 side lanes busy: Auto is refused as BUSY, exit 1, and nothing runs.

  Background calls. -Background returns the call id at once. 'pw -Collect -Id n' waits for
  it; run under run_in_background with -TimeoutSec above the call's length it notifies when the
  call ends (the default 100 s returns STILL RUNNING first). A call that outlives -TimeoutSec
  keeps running the same way. Its result is held until a client receives it - at most 50
  results, and only while the worker lives: it exits 120 minutes after the last call or collect
  started or ended - pings, history reads and Get-Worker do not count. Processes a call started
  (Start-Job, native exes) are killed when the worker exits or is stopped by
  Stop-Worker, Restart-Worker, Clear-Worker or a session hook - not when it is killed by hand.

  Parameters
    -ScriptBlock      the code to run, positional, mandatory in the default parameter set.
                      Parsed in the caller, so a syntax error is reported here and nothing
                      is dispatched.
    -Command          the same code as a string, for code assembled at runtime. Mandatory in
                      its own parameter set, so it cannot be combined with -ScriptBlock. Parsed
                      and rejected on syntax error too; there is no unchecked-string path.
    -ArgumentList     values bound to the scriptblock's param() block, or to $args.
    -TimeoutSec       how long to wait for the result. Default 100, under Claude Code's 120 s
                      tool timeout. A command still running then is NOT stopped: it continues
                      in the worker and the call returns STILL RUNNING with its id and exit 0;
                      later calls run on a side lane meanwhile. Under -Collect, how long to wait.
    -Background       start the call and return its id without waiting. Exit 0.
    -Lane             Auto (default): main when idle, else a side lane. Main: main only, BUSY
                      when it is running. Side: always a side lane.
    -Collect          wait for a call and return its result: the one -Id names, or the oldest
                      unclaimed background result, or the oldest call reported still running.
                      With none, re-read the newest finished result (warned, with its call
                      id) - also the way to recover a result whose client was killed.
    -Stop             stop a running call (-Id, or as -Collect picks), keeping worker state. A
                      side call that ignores the stop for 15 s (or -TimeoutSec, if shorter) is
                      abandoned with its runspace, and every client waiting on it is told;
                      a main call that does keeps running, and Restart-Worker is the kill.
    -Id               the call id for -Collect or -Stop.
    -AsJson           return compressed JSON instead of formatted text.
    -Depth            serialization depth for -AsJson. Default 4.
    -SessionId        target another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
                      Only that own session's worker is started on demand; another session's
                      must exist (Start-Worker -SessionId), or the call is an error, exit 1.
    -NoWorkerProfile  do not dot-source $PROFILE.CurrentUserAllHosts when starting a new
                      worker. Ignored if the worker is already running.

  Returns  whatever the command produced, formatted as text, or compressed JSON under -AsJson,
  with a warning when it ran on a side lane or other results wait to be collected.
  -Background: one line 'call N started in the background on lane X', exit 0.
  STILL RUNNING: one line with the call id, exit 0; $PwLastResult.Running is then true.
  BUSY, an abandoned side call and a main call that ignored -Stop: an error, exit 1.
  $LASTEXITCODE is, as in a plain tool call, the exit code of the last native command the call
  ran; without one, 0 when the command succeeded and 1 when it did not, including on a parse
  failure and on a worker that would not start. A native command's stderr is printed as text
  and is not an error. Output written before a terminating error is returned with it.

  An error names the line of your code it came from, and a wrong parameter lists the ones the
  command takes. Warnings point out what PowerShell passes over in silence: an assignment to a
  variable an earlier call spelled in another case ($t and $T are one variable; $PwWas keeps a
  reference to the first value lost that way, $PwWas['T']), a result that
  is only $null, and columns a table left out. They do not cover variables changed through
  Set-Variable or inside a function.

  Example
    pw { $conn = Get-CrmConnection -InteractiveMode }
    pw { $conn.IsReady }        # same live object, a separate tool call later
.PARAMETER ScriptBlock
  The code to run in the worker. Parsed in the caller, so a syntax error is reported here
  and nothing is dispatched.
.PARAMETER Command
  Code as a string, for code assembled at runtime. Parsed and rejected on syntax error just
  like a scriptblock, so the unchecked-string path never exists.
.PARAMETER ArgumentList
  Values bound to the scriptblock's param() block, or to $args.
.PARAMETER TimeoutSec
  How long to wait for the result (default 100, under Claude Code's 120 s tool timeout). A
  command still running then is not stopped: it continues in the worker, the call returns
  STILL RUNNING with its id and exit 0, and later calls run on a side lane until it finishes.
  Restart-Worker is the kill. Under -Collect, how long to wait for the running call.
.PARAMETER Background
  Start the call and return its id at once, exit 0. Collect the result with 'pw -Collect -Id n'.
.PARAMETER Lane
  Auto (default) runs on main when it is idle, else on a side lane seeded with main's variables
  and functions but not its modules. Main waits for nothing: it is refused as BUSY while main
  runs. Side always uses a side lane.
.PARAMETER Collect
  Wait up to -TimeoutSec for a call and return its result, which is held until received even
  if later calls run: the call -Id names, else the oldest unclaimed background result, else the
  oldest call reported still running. With nothing to collect, re-read the newest finished
  result, with a warning naming its call id - also how to recover a result whose client was
  killed mid-wait. Output format was fixed when the call ran; -AsJson and -Depth here change
  nothing. A wait past 120 s needs the tool call's own timeout raised, or run_in_background.
.PARAMETER Stop
  Stop a running call and return what it produced, keeping the runspace and its variables.
  Without -Id: the call reported still running, else the only running call; with several and
  none reported, or none at all, an error and nothing is stopped. A side-lane call still running
  15 s later (or -TimeoutSec, if shorter) is abandoned with its runspace, and an error is
  returned; a main-lane one keeps running, and Restart-Worker or Stop-Worker kill it with all
  the worker's state.
.PARAMETER Id
  The call id for -Collect or -Stop, as returned by -Background or a STILL RUNNING reply.
.PARAMETER AsJson
  Return the result as compressed JSON instead of formatted text.
.PARAMETER Depth
  Serialization depth for -AsJson (default 4).
.PARAMETER SessionId
  Target another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID. A worker is started
  on demand only for that own session: another session's must already exist (Start-Worker
  -SessionId creates one), or the call is an error, exit 1, and nothing is started.
.PARAMETER NoWorkerProfile
  Do not dot-source $PROFILE.CurrentUserAllHosts when starting a new worker. Ignored if the
  worker is already running.
.EXAMPLE
  pw { $conn = Get-CrmConnection -InteractiveMode }
  pw { $conn.IsReady }        # same live object, a separate tool call later
.EXAMPLE
  pw { param($n) "hi $n" } -ArgumentList Ana
.EXAMPLE
  $solution = 'MySolution'
  pw { pac solution export --name $using:solution --path temp\x.zip } -TimeoutSec 500   # tool call timeout 600000
.EXAMPLE
  pw { Publish-Something }     # STILL RUNNING after 100s, call 7 - nothing is stopped
  pw { Get-ChildItem }         # runs meanwhile on a side lane
  pw -Collect -Id 7 -TimeoutSec 3600   # under run_in_background: notified when 7 ends
.EXAMPLE
  pw -Background { Publish-Something }   # returns 'call 8 started' at once
  pw -Background -Lane Main { Connect-ExchangeOnline -DisableWAM; Get-EXOMailbox -ResultSize Unlimited }
.LINK
  Get-Worker
.LINK
  Get-WorkerHistory
.LINK
  Restart-Worker
#>
function Invoke-Worker {
    [CmdletBinding(DefaultParameterSetName = 'Block')]
    [Alias('pw')]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Block')]
        [scriptblock]$ScriptBlock,

        # For code assembled at runtime. Parsed and rejected on syntax error just like a
        # scriptblock, so the unchecked-string path never exists.
        [Parameter(Mandatory, ParameterSetName = 'Text')]
        [string]$Command,

        # Wait for a call (-Id, else the oldest held result or reported-running call), or re-read the newest result.
        [Parameter(Mandatory, ParameterSetName = 'Collect')]
        [switch]$Collect,

        # Stop a running call (-Id, else the reported-running or only one), keeping the runspace and its state.
        [Parameter(Mandatory, ParameterSetName = 'Stop')]
        [switch]$Stop,

        [Parameter(ParameterSetName = 'Collect')]
        [Parameter(ParameterSetName = 'Stop')]
        [int]$Id,

        [Parameter(ParameterSetName = 'Block')]
        [Parameter(ParameterSetName = 'Text')]
        [switch]$Background,

        [Parameter(ParameterSetName = 'Block')]
        [Parameter(ParameterSetName = 'Text')]
        [ValidateSet('Auto', 'Main', 'Side')][string]$Lane = 'Auto',

        [object[]]$ArgumentList,
        # Under Claude Code's own 120 s tool timeout, so the still-running notice reaches the
        # caller before the tool call is killed.
        [ValidateRange(0, 86400)][int]$TimeoutSec = 100,
        [switch]$AsJson,
        [int]$Depth = 4,
        [string]$SessionId,
        [switch]$NoWorkerProfile
    )

    $sid = Assert-SessionId $SessionId

    if ($Collect -or $Stop) {
        $req = @{ op = 'collect'; timeoutMs = $TimeoutSec * 1000; stop = [bool]$Stop }
        if ($Id) { $req.id = $Id }
    } else {
        if ($PSCmdlet.ParameterSetName -eq 'Text') {
            $tokens = $null; $parseErrors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$parseErrors)
            if ($parseErrors) {
                $global:LASTEXITCODE = 1
                foreach ($e in $parseErrors) { Write-Error "ParserError: $($e.Message)" }
                return
            }
            $code = $Command
        } else {
            $code = $ScriptBlock.ToString()
        }

        $usingValues = @()
        try {
            $expanded = Expand-UsingVariable $code $PSCmdlet.SessionState
            $code = $expanded.code
            $usingValues = $expanded.values
        } catch {
            $global:LASTEXITCODE = 1
            Write-Error $_.Exception.Message
            return
        }


        $req = @{
            op        = 'exec'
            code      = $code
            args      = @($ArgumentList)
            using     = @($usingValues)
            timeoutMs = $(if ($Background) { 0 } else { $TimeoutSec * 1000 })
            lane      = $Lane.ToLowerInvariant()
            json      = [bool]$AsJson
            depth     = $Depth
            cwd       = $PWD.Path
        }
    }
    # $null means nothing was sent, so sending again after a start never runs a call twice
    $r = Send-Request $req (($TimeoutSec * 1000) + 15000) (Get-PipeName $sid)
    if (-not $r) {
        $problem = if ($Collect -or $Stop) { 'no worker for this session - nothing to collect' }
                   # Only the own session auto-starts: a worker for another id has no hook to end it.
                   elseif ($sid -ne $env:CLAUDE_CODE_SESSION_ID) { "no worker for session $sid - Start-Worker -SessionId $sid creates one" }
                   elseif (-not (New-WorkerProcess $sid $NoWorkerProfile.IsPresent)) { 'worker failed to start' }
        if ($problem) {
            $global:LASTEXITCODE = 1
            Write-Error $problem
            return
        }
        $r = Send-Request $req (($TimeoutSec * 1000) + 15000) (Get-PipeName $sid)
    }
    if (-not $r) {
        $global:LASTEXITCODE = 1
        Write-Error 'lost the worker mid-request; re-run to get a fresh one'
        return
    }

    # The response already carries duration, pid, runspace and location on every call;
    # keeping it lets the next call ask what the last one cost without re-running it.
    $global:PwLastResult = [pscustomobject]@{
        Id         = $r.id
        Ok         = [bool]$r.ok
        TimedOut   = [bool]$r.timedOut
        Running    = [bool]$r.stillRunning
        Busy       = [bool]$r.busy
        Lane       = $r.lane
        DurationMs = $r.durationMs
        WorkerPid  = $r.pid
        RunspaceId = $r.runspaceId
        Location   = $r.location
        Errors     = @($r.errors)
        ExitCode   = [int]$r.exitCode
        Stderr     = $r.stderr
        Warnings   = @($r.warnings)
    }
    Write-Verbose "call $($r.id): $($r.durationMs)ms  ok=$($r.ok)  lane=$($r.lane)  pid=$($r.pid)  at $($r.location)"

    if ($r.background) {
        "call $($r.id) started in the background on lane $($r.lane). 'pw -Collect -Id $($r.id) -TimeoutSec <n>' returns its result; under run_in_background it notifies on completion."
        $global:LASTEXITCODE = 0
        return
    }
    if ($AsJson -and $r.json) { $r.json } elseif (-not [string]::IsNullOrEmpty($r.output)) { $r.output }
    if ($r.stderr) { [Console]::Error.WriteLine($r.stderr) }
    foreach ($i in @($r.information)) { if ($i) { Write-Information $i -InformationAction Continue } }
    foreach ($v in @($r.verbose)) { if ($v) { Write-Verbose $v -Verbose } }
    if ($r.lane -and $r.lane -ne 'main' -and -not $r.stillRunning -and -not $Stop) {
        Write-Warning "ran on side lane $($r.lane): its assignments do not reach the main lane, and its modules were loaded fresh"
    }
    foreach ($w in @($r.warnings)) { if ($w) { Write-Warning $w } }
    foreach ($e in @($r.errors)) { if ($e) { Write-Error $e } }
    # Not an error: the call goes on and nothing about it is known to be wrong.
    $running = $r.stillRunning -and -not $r.errors
    if ($running) {
        ("STILL RUNNING after ${TimeoutSec}s - call $($r.runningId) was not stopped and continues on lane $($r.lane). " +
            "'pw -Collect -Id $($r.runningId) [-TimeoutSec n]' waits for its result (run_in_background to be notified); other pw calls run on a side lane meanwhile. 'pw -Stop -Id $($r.runningId)' stops it.")
    }
    if ($r.reread) { Write-Warning "nothing new to collect - this is a re-read of call $($r.id), which finished earlier" }

    # Claude Code carries the caller's location between tool calls, so following the
    # worker keeps `cd` in a worker call visible to every later call. Skipped off the
    # FileSystem provider, where the caller has nothing to follow it to.
    # Not after -Collect: its location is from whenever the collected call finished.
    if (-not ($Collect -or $Stop) -and $r.location -and $r.provider -eq 'FileSystem' -and $r.location -ne $PWD.Path) {
        Set-Location -LiteralPath $r.location -ErrorAction SilentlyContinue
    }

    $global:LASTEXITCODE = $(if ($r.ok -or $running) { 0 } elseif ($r.exitCode) { [int]$r.exitCode } else { 1 })
}

<#
.SYNOPSIS
  Report this session's worker: pid, runspace id, start time, running and held calls.
.DESCRIPTION
  A read, never a start: a session with no worker is reported, not given one.

  Parameters
    -SessionId  target another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
    -All        report every worker process on the machine instead, whatever session owns it.
                Ignores -SessionId.

  Returns  one status line: alive with pid, runspace, session, start time and whether the
  worker profile was loaded, then running=<id>@<lane> <n>s per running call and unclaimed=<ids>
  for results waiting to be collected, when there are any; or present but not accepting connections, which means busy or
  hung; or no worker for this session. Under -All, one object per worker process instead,
  carrying ProcessId, SessionId and ParentPid.

  Example
    Get-Worker
    Get-Worker -All
.PARAMETER SessionId
  Target another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
.PARAMETER All
  Report every worker process on the machine, whatever session owns it. Ignores -SessionId.
.EXAMPLE
  Get-Worker
.EXAMPLE
  Get-Worker -All
.LINK
  Start-Worker
#>
function Get-Worker {
    [CmdletBinding()]
    param([string]$SessionId, [switch]$All)

    if ($All) { return Get-WorkerProcess }
    $id = Assert-SessionId $SessionId
    $p = Test-Worker $id
    if ($p -and $p.ok) {
        $run = @($p.running | ForEach-Object { "$($_.id)@$($_.lane) $($_.seconds)s" }) -join ', '
        "alive  pid=$($p.pid)  runspace=$($p.runspaceId)  session=$($p.sessionId)  started=$($p.startedUtc)Z  profile=$($p.profile)" +
        $(if ($run) { "  running=$run" }) + $(if (@($p.unclaimed).Count) { "  unclaimed=$(@($p.unclaimed) -join ',')" })
    }
    elseif ($p) { "present but not accepting connections (busy or hung): $($p.errors -join '; ')" }
    else { 'no worker for this session' }
}

<#
.SYNOPSIS
  Idempotent start: reconnects to an existing worker, or reports a new one with no prior state.
.DESCRIPTION
  Rarely needed - Invoke-Worker starts a worker on its own. Call this when the distinction
  matters, because the return line says which of the two happened and so whether the state
  from earlier calls is still there.

  Parameters
    -SessionId        start or reconnect another session's worker. Defaults to
                      $env:CLAUDE_CODE_SESSION_ID.
    -NoWorkerProfile  do not dot-source $PROFILE.CurrentUserAllHosts in the new worker.
                      Ignored when reconnecting.

  Returns  one line, either reconnected with the pid and a note that in-memory state is
  intact, or started with the pid and a warning that prior state is gone. A worker that
  exists but is busy or hung is reported as such and not replaced; Restart-Worker replaces
  it. Throws if a new worker will not start.

  Example
    Start-Worker
.PARAMETER SessionId
  Start or reconnect another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
.PARAMETER NoWorkerProfile
  Do not dot-source $PROFILE.CurrentUserAllHosts in the new worker. Ignored when reconnecting.
.EXAMPLE
  Start-Worker
.LINK
  Restart-Worker
#>
function Start-Worker {
    [CmdletBinding()]
    param([string]$SessionId, [switch]$NoWorkerProfile)

    $id = Assert-SessionId $SessionId
    $p = Test-Worker $id
    if ($p -and $p.ok) { return "reconnected to worker pid=$($p.pid) - in-memory state intact" }
    if ($p) { return 'worker already exists for this session but is busy or hung; use Restart-Worker to replace it' }
    $p = New-WorkerProcess $id $NoWorkerProfile.IsPresent
    if (-not $p) { throw "worker failed to start ($script:WorkerScript)" }
    "started worker pid=$($p.pid) runspace=$($p.runspaceId) - NEW worker, prior in-memory state unavailable"
}

<#
.SYNOPSIS
  List the calls this session's worker has run: id, code, start time, duration, outcome.
.DESCRIPTION
  Held in memory in the worker and bounded to the last 200 calls, so it goes with the
  worker: /compact and /clear reset both together. Output is not recorded - the runspace
  still holds whatever the command produced. The Code property is a string, so re-running
  an earlier call is `pw ([scriptblock]::Create((Get-WorkerHistory -Last 1).Code))`.

  Parameters
    -Last       how many of the most recent calls to return. Default 25, so a bare call stays
                small. The ring holds 200, reachable with -Last 200.
    -SessionId  read another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.

  Returns  one object per call: Id, StartedUtc, DurationMs, Ok, Lane (main, side1...),
  State (running, done, abandoned), ErrorCount, Code.
  A session whose worker has never started warns and returns nothing.

  Example
    Get-WorkerHistory -Last 5 | Format-Table Id, DurationMs, Ok, Code
.PARAMETER Last
  How many of the most recent calls to return; 25 by default, so a bare call stays small.
  The ring holds 200, reachable with -Last 200.
.PARAMETER SessionId
  Target another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
.EXAMPLE
  Get-WorkerHistory -Last 5 | Format-Table Id, DurationMs, Ok, Code
.LINK
  Invoke-Worker
#>
function Get-WorkerHistory {
    [CmdletBinding()]
    param([int]$Last = 25, [string]$SessionId)

    $id = Assert-SessionId $SessionId
    if ($null -eq (Test-Worker $id)) { Write-Warning 'no worker for this session; nothing has run yet'; return }
    $req = @{ op = 'history' }
    if ($Last -gt 0) { $req.last = $Last }
    $r = Send-Request $req 15000 (Get-PipeName $id)
    if (-not ($r -and $r.ok)) { Write-Error "could not read history: $($r.errors -join '; ')"; return }
    foreach ($e in @($r.entries)) {
        [pscustomobject]@{
            PSTypeName = 'PSWorker.HistoryEntry'
            Id         = $e.id
            StartedUtc = [datetime]$e.startedUtc
            DurationMs = $e.durationMs
            Ok         = $e.ok
            Lane       = $e.lane
            State      = $e.state
            ErrorCount = $e.errors
            Code       = $e.code
        }
    }
}

<#
.SYNOPSIS
  Stop this session's worker. Graceful; force-killed only if it does not exit in ~3s.
.DESCRIPTION
  Everything the runspace held is gone afterwards: variables, live connections, loaded
  assemblies, background jobs. The next Invoke-Worker starts a worker with none of it.

  Parameters
    -SessionId  stop another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.

  Returns  one line naming the pid that was stopped and whether it went gracefully.

  Example
    Stop-Worker
.PARAMETER SessionId
  Stop another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
.EXAMPLE
  Stop-Worker
.LINK
  Restart-Worker
#>
function Stop-Worker {
    [CmdletBinding()]
    param([string]$SessionId)
    Remove-WorkerProcess (Assert-SessionId $SessionId)
}

<#
.SYNOPSIS
  Replace this session's worker. All prior in-memory state is discarded.
.DESCRIPTION
  Stop then start, unconditionally. This is the way out of a worker that is busy or hung,
  which Start-Worker reports and refuses to replace.

  Parameters
    -SessionId        replace another session's worker. Defaults to
                      $env:CLAUDE_CODE_SESSION_ID.
    -NoWorkerProfile  do not dot-source $PROFILE.CurrentUserAllHosts in the replacement.

  Returns  one line with the new pid and a warning that prior in-memory state is
  unavailable. Throws if the replacement will not start.

  Example
    Restart-Worker
.PARAMETER SessionId
  Replace another session's worker. Defaults to $env:CLAUDE_CODE_SESSION_ID.
.PARAMETER NoWorkerProfile
  Do not dot-source $PROFILE.CurrentUserAllHosts in the replacement worker.
.EXAMPLE
  Restart-Worker
.LINK
  Start-Worker
#>
function Restart-Worker {
    [CmdletBinding()]
    param([string]$SessionId, [switch]$NoWorkerProfile)

    $id = Assert-SessionId $SessionId
    $null = Remove-WorkerProcess $id
    $p = New-WorkerProcess $id $NoWorkerProfile.IsPresent
    if (-not $p) { throw 'worker failed to start' }
    "restarted worker pid=$($p.pid) - NEW worker, prior in-memory state unavailable"
}

<#
.SYNOPSIS
  Sweep workers whose Claude session is gone, and idle workers of other sessions under this same
  Claude process.
.DESCRIPTION
  The last rule catches a cleared session's worker whose SessionEnd hook did not stop it, and a
  worker started with Start-Worker -SessionId, which this sweeps once it is idle. A worker with a
  call running or a result waiting to be collected is kept. -All kills every worker including
  this session's.

  Parameters
    -SessionId  which session counts as the current one, and so is kept. Defaults to
                $env:CLAUDE_CODE_SESSION_ID. Ignored under -All.
    -All        kill every worker on the machine, including this session's and any busy one.

  Returns  one line per worker process, each starting killed or kept, with the pid, the
  session and the reason; a killed line adds how many child processes the worker's calls had
  started, which are killed with it. A machine with no worker processes returns a single line
  saying so.

  Example
    Clear-Worker
.PARAMETER SessionId
  Which session counts as the current one, and so is kept. Defaults to
  $env:CLAUDE_CODE_SESSION_ID. Ignored under -All.
.PARAMETER All
  Kill every worker on the machine, including this session's and any busy one.
.EXAMPLE
  Clear-Worker
#>
function Clear-Worker {
    [CmdletBinding()]
    param([string]$SessionId, [switch]$All)

    $id = Resolve-SessionId $SessionId
    $procs = @(Get-WorkerProcess)
    if (-not $procs) { return 'no worker processes found' }
    # The Claude process this sweep runs under: CLAUDE_PID, else the nearest claude ancestor.
    $claudePid = [int]$env:CLAUDE_PID
    if (-not $claudePid) {
        $parents = Get-ParentMap; $c = $PID
        for ($i = 0; $i -lt 8 -and $c; $i++) {
            if ((Get-Process -Id $c -ErrorAction SilentlyContinue).Name -eq 'claude') { $claudePid = $c; break }
            if (-not $parents.TryGetValue($c, [ref]$c)) { break }
        }
    }
    foreach ($proc in $procs) {
        $reason = $null
        if ($All) { $reason = '-All' }
        elseif ($proc.SessionId -eq $id) { "kept   pid=$($proc.ProcessId) session=$($proc.SessionId) (current session)"; continue }
        # it may be mid-command, and its parent is unknown
        elseif ($proc.State -eq 'no answer') { "kept   pid=$($proc.ProcessId) session=$($proc.SessionId) (no answer - not swept; use -All to force)"; continue }
        elseif ($proc.ParentPid -gt 0 -and -not (Get-Process -Id $proc.ParentPid -ErrorAction SilentlyContinue)) { $reason = 'owning Claude session gone' }
        # Another session's idle worker under this same Claude: its session was cleared or it was
        # started by id, and nothing else ends it before the idle limit.
        elseif ($claudePid -and $proc.ParentPid -eq $claudePid -and $proc.State -eq 'idle') { $reason = 'other session under this Claude, idle' }
        else { "kept   pid=$($proc.ProcessId) session=$($proc.SessionId) ($($proc.State))"; continue }
        $tree = @(Get-ProcessTree $proc.ProcessId)
        Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
        Stop-ProcessTree $tree
        "killed pid=$($proc.ProcessId) session=$($proc.SessionId) ($reason)" + $(if ($tree) { " and $($tree.Count) child process(es)" })
    }
}

<#
.SYNOPSIS
  SessionStart / SessionEnd entry point. Reads the hook payload from stdin.
.DESCRIPTION
  Wired into settings.json, not called by hand. The session id comes from the JSON payload on
  stdin, falling back to $env:CLAUDE_CODE_SESSION_ID. A session start or end is never failed
  over this: with no id at all it returns quietly.

  Parameters
    -Event  which hook is firing, mandatory. start or end. end stops the session's worker.
            start discards it after a clear or compact, because the conversation no longer
            holds the history explaining what the runspace contains, and keeps it on startup
            and resume; either way it then sweeps stale workers and starts nothing.

  Returns  on a clear or compact that discarded a worker, the one line the session sees
  saying prior in-memory state is gone. Otherwise nothing.

  Example
    Invoke-WorkerHook -Event start
.PARAMETER Event
  Which hook is firing. start or end.
.EXAMPLE
  Invoke-WorkerHook -Event start
#>
function Invoke-WorkerHook {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', 'Event', Justification = 'A parameter; no event action runs here')]
    param([Parameter(Mandatory)][ValidateSet('start', 'end')][string]$Event)

    $id = $null; $source = $null
    try {
        $raw = [Console]::In.ReadToEnd()
        if ($raw) {
            $payload = $raw | ConvertFrom-Json
            $id = $payload.session_id
            $source = if ($payload.source) { $payload.source } else { $payload.reason }
        }
    } catch { }
    if (-not $id) { $id = $env:CLAUDE_CODE_SESSION_ID }
    if (-not $id) { return }   # never fail a session start/end over this

    try {
        if ($Event -eq 'end') { $null = Remove-WorkerProcess $id; return }

        # `clear` and `compact` both leave the conversation without the history that
        # explains what the runspace holds, so the runspace is discarded rather than
        # silently reused. `startup` and `resume` keep whatever is there.
        # No worker is started here in any case - the next call starts one, so a session
        # that never uses it pays nothing.
        if ($source -in @('clear', 'compact') -and $null -ne (Test-Worker $id)) {
            $null = Remove-WorkerProcess $id
            "psworker: worker reset on $source - prior in-memory state is gone"
        }
        # The summary keeps the task but not the habit: sessions slid back to a fresh
        # process per call after a compaction. Restate the rule whether or not a worker ran.
        if ($source -in @('clear', 'compact')) {
            "psworker: keep shell calls in pw { ... } - rebuild only the globals still needed, under distinctive names, and project columns in every output"
        }

        $null = Clear-Worker -SessionId $id
    } catch { }
}

Export-ModuleMember -Function Invoke-Worker, Get-Worker, Get-WorkerHistory, Start-Worker,
Stop-Worker, Restart-Worker, Clear-Worker, Invoke-WorkerHook -Alias pw

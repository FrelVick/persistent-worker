<#
.SYNOPSIS
  Persistent PowerShell worker for one Claude Code session.
  Listens on a local named pipe and executes requests in one long-lived runspace, with side
  runspaces for calls that arrive while it is busy.
  Not intended to be launched by hand - the PSWorker module starts it.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SessionId,
    [Parameter(Mandatory)][string]$PipeName,
    [int]$ParentPid = 0,
    [int]$IdleTimeoutMinutes = 120,
    [switch]$NoWorkerProfile
)

$ErrorActionPreference = 'Stop'
$MaxOutputChars = 100000
$MaxFormatItems = 2000
# side runspaces beyond this refuse the call as BUSY; WaitAny also caps handles at 64
$MaxSideLanes = 4

# Native output is decoded with this. The hidden console starts on the OEM code page, where the
# UTF-8 of git, node or a child pwsh arrives garbled and a pattern holding such text never matches.
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

# --- the worker's state file ----------------------------------------------
# Says which process serves this session, so nobody has to search the process list. Held open for
# the worker's life and deleted by the system when the process ends, however it ends. Only one
# process can hold it: of two workers started at once for a session, the second one leaves.
# The retries, 2 s in all, cover a holder that has ended and whose handles are still being closed;
# waiting on a living one would make this process its successor long after its caller moved on.
# Off Windows two writers may open the state file together, FileShare.Read or not; only FileShare.None
# is a lock between processes there. So a lock file, released by the system when the process ends,
# decides, and the state file goes on a normal exit but survives a kill until the next read.
$self = [System.Diagnostics.Process]::GetCurrentProcess()
$null = [System.IO.Directory]::CreateDirectory((Join-Path $PSScriptRoot 'run'))
$statePath = Join-Path $PSScriptRoot 'run' ([uri]::EscapeDataString($SessionId) + '.json')
$stateFile = $null
$lockFile = $null
$lockPath = Join-Path ([System.IO.Path]::GetTempPath()) "pwsh-worker-$SessionId.lock"
foreach ($try in 1..40) {
    try {
        if (-not $IsWindows -and -not $lockFile) {
            $lockFile = [System.IO.FileStream]::new($lockPath, [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        $stateFile = [System.IO.FileStream]::new($statePath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::Read, 1024, [System.IO.FileOptions]::DeleteOnClose)
        break
    } catch {
        $holder = try {
            $r = [System.IO.StreamReader]::new([System.IO.FileStream]::new($statePath, [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete'))
            try { ($r.ReadToEnd() | ConvertFrom-Json).pid } finally { $r.Dispose() }
        } catch { $null }
        if ($holder -and (Get-Process -Id $holder -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 50
    }
}
if (-not $stateFile) { [System.Environment]::Exit(1) }

# Padded to one length, so a rewrite is a single write over the old text.
function Write-StateFile {
    $json = ([ordered]@{ sessionId = $SessionId; pid = $PID; parentPid = $ParentPid
            startTicks = $self.StartTime.ToUniversalTime().Ticks } | ConvertTo-Json -Compress).PadRight(512)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $stateFile.Position = 0
    $stateFile.Write($bytes, 0, $bytes.Length)
    $stateFile.Flush()
}
Write-StateFile

# --- the persistent execution context -------------------------------------
$init = @'
$ProgressPreference = 'SilentlyContinue'
$global:ClaudeWorker = [pscustomobject]@{
    SessionId  = '__SESSION__'
    PID        = $PID
    RunspaceId = [runspace]::DefaultRunspace.InstanceId.ToString()
    StartedUtc = [datetime]::UtcNow
}
$global:WorkerWarnings = [System.Collections.Generic.List[string]]::new()
'@ -replace '__SESSION__', $SessionId

# Only main loads the profile: a side lane is seeded with what main holds, and opening one runs
# on the loop thread, where a slow profile would stall every client.
$profileNote = 'skipped'
$mainInit = $init
if (-not $NoWorkerProfile) {
    $p = $PROFILE.CurrentUserAllHosts
    if ($p -and (Test-Path -LiteralPath $p)) {
        $mainInit += "`ntry { . '$($p -replace "'","''")' } catch { }"
        $profileNote = 'loaded'
    } else { $profileNote = 'none' }
}

function New-LaneRunspace([string]$Init = $init) {
    $r = [runspacefactory]::CreateRunspace()
    $r.Open()
    $b = [powershell]::Create(); $b.Runspace = $r
    $null = $b.AddScript($Init, $false).Invoke()
    $b.Dispose()
    $r
}

# The main lane holds the session's real state. Side lanes run calls that arrive while main is
# busy: seeded with main's variables and functions, never its modules - a module shared across
# two runspaces running at once corrupted the main one (docs/design.md, Lanes).
$rs = New-LaneRunspace $mainInit
$main = @{ name = 'main'; rs = $rs; call = $null }
$sideLanes = [System.Collections.Generic.List[hashtable]]::new()

# Call history, held in the worker process rather than the runspace so user code cannot
# clobber it. Bounded, and output is deliberately not stored - it can be large, and the
# runspace already holds whatever the command produced.
$history = [System.Collections.Generic.List[object]]::new()
$historyMax = 200
$historyNext = 1

$workerInfo = @{
    pid        = $PID
    runspaceId = $rs.InstanceId.ToString()
    sessionId  = $SessionId
    startedUtc = [datetime]::UtcNow.ToString('o')
    profile    = $profileNote
    parentPid  = $ParentPid
}

# How a reply reads: errors with their place, results, names that collide.
. (Join-Path $PSScriptRoot 'Reply.ps1')

function Get-StreamText([object]$Collection) {
    if (-not $Collection -or $Collection.Count -eq 0) { return @() }
    @($Collection | ForEach-Object { $_.ToString() })
}

function Limit-Text([string]$Text) {
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $MaxOutputChars) { return $Text }
    $Text.Substring(0, $MaxOutputChars) + "`n...[output truncated at $MaxOutputChars chars]"
}

# Housekeeping run in a lane's runspace, with its streams discarded: used for location sync,
# warning history and snapshots, never for user code. Local scope, so its param() names cannot
# bind over a user's global of the same name ($u wiped $global:U).
function Invoke-Quiet([runspace]$Runspace, [string]$Code, [object[]]$Arguments) {
    $p = [powershell]::Create(); $p.Runspace = $Runspace
    $null = $p.AddScript($Code, $true)
    foreach ($a in $Arguments) { $null = $p.AddArgument($a) }
    $out = @()
    try { $out = $p.Invoke() } catch { }
    $p.Dispose()
    $out
}

# The caller's location is adopted only when the runspace is sitting on a FileSystem
# path; a worker parked on HKLM: or another PSDrive keeps the location it chose.
$SyncLocation = @'
param($c)
if ($c -and (Get-Location).Provider.Name -eq 'FileSystem' -and
    (Get-Location).Path -ne $c -and (Test-Path -LiteralPath $c)) {
    Set-Location -LiteralPath $c
}
'@

# What a side lane inherits, read from main while main is idle - its SessionStateProxy throws
# once a call is running. The PSVariable objects themselves are kept, so a side call sees the
# current value of a variable main has since reassigned. Excluded: live lists both lanes would
# append to at once, worker plumbing, and scriptblocks, which stay bound to main's runspace and
# would block a side call until main is idle.
$SnapshotScript = @'
$skip = 'Error', 'PwWas', 'WorkerWarnings', 'ClaudeWorker', '__PwUsing', 'LASTEXITCODE', 'PWD', 'PID', 'Host',
    'HOME', 'ExecutionContext', 'args', 'input', 'MyInvocation', 'PSBoundParameters', 'PSCmdlet',
    'PSScriptRoot', 'PSCommandPath', 'ShellId', 'PSHOME', 'PSVersionTable', 'PSEdition', 'StackTrace',
    '_', 'foreach', 'Matches', 'NestedPromptLevel', 'PSCulture', 'PSUICulture', 'Event', 'EventArgs',
    'EventSubscriber', 'Sender', 'this', 'ConsoleFileName', 'EnabledExperimentalFeatures'
[pscustomobject]@{
    vars = @(Get-Variable -Scope Global | Where-Object {
            -not ($_.Options -band 11) -and $_.Name -notin $skip -and
            $_.Value -isnot [scriptblock] -and $_.Value -isnot [psmoduleinfo] })
    fns  = @(Get-ChildItem function: | Where-Object { -not $_.ModuleName } |
            ForEach-Object { [pscustomobject]@{ n = $_.Name; d = $_.Definition } })
}
'@
$SeedFunctions = 'param($f) foreach ($x in $f) { Set-Item -LiteralPath "function:global:$($x.n)" -Value $x.d }'
$snapshot = $null

# BeginInvoke with an output collection of our own: what a call wrote before it threw stays there,
# while EndInvoke hands back nothing once it throws. Generic, so bound once by reflection.
$BeginWithOutput = [powershell].GetMethods().Where({
        $_.Name -eq 'BeginInvoke' -and $_.IsGenericMethod -and $_.GetParameters().Count -eq 2 })[0].MakeGenericMethod([psobject], [psobject])

function Update-Snapshot {
    $s = @(Invoke-Quiet $main.rs $SnapshotScript)
    if ($s.Count) { $script:snapshot = $s[0] }
}

# Globals and functions a fresh lane starts with; anything else a side call left behind is
# removed before the next one, so a side call never depends on which lane it landed on.
$LaneBaseline = '[pscustomobject]@{ vars = @((Get-Variable -Scope Global).Name); fns = @((Get-ChildItem function:).Name) }'
$ResetLane = @'
param($keepVars, $keepFns)
Get-Variable -Scope Global | Where-Object { $_.Name -notin $keepVars -and -not ($_.Options -band 11) } |
    ForEach-Object { Remove-Variable -Name $_.Name -Scope Global -Force -ErrorAction SilentlyContinue }
Get-ChildItem function: | Where-Object { -not $_.ModuleName -and $_.Name -notin $keepFns } |
    ForEach-Object { Remove-Item -LiteralPath "function:$($_.Name)" -Force -ErrorAction SilentlyContinue }
$global:Error.Clear()
'@

function Initialize-SideLane([hashtable]$Lane) {
    # main idle: its last call may have added state since the snapshot was taken
    if (-not $main.call) { Update-Snapshot }
    if (-not $snapshot) { return }
    if ($Lane.used) {
        $keepVars = @($Lane.baseline.vars) + @($snapshot.vars.Name)
        $keepFns = @($Lane.baseline.fns) + @($snapshot.fns.n)
        $null = Invoke-Quiet $Lane.rs $ResetLane @($keepVars, $keepFns)
        $Lane.clashes = $null
    }
    $Lane.used = $true
    $proxy = $Lane.rs.SessionStateProxy
    foreach ($v in $snapshot.vars) { try { $proxy.SetVariable($v.Name, $v.Value) } catch { } }
    $null = Invoke-Quiet $Lane.rs $SeedFunctions @(, $snapshot.fns)
}

# Idle side lane, or a new one; $null when all are busy and the cap is reached.
$sideNext = 1
function Get-SideLane {
    foreach ($l in $sideLanes) { if (-not $l.call) { return $l } }
    if ($sideLanes.Count -ge $MaxSideLanes) { return $null }
    $r = New-LaneRunspace
    $l = @{ name = "side$sideNext"; rs = $r; call = $null; used = $false
            baseline = @(Invoke-Quiet $r $LaneBaseline)[0] }
    $script:sideNext++
    $sideLanes.Add($l)
    $l
}

# Running calls by id; finished results of calls someone was told are still running, held
# until collected; and the newest finished result, so a caller whose client died can re-read it.
$calls = [System.Collections.Generic.SortedDictionary[int,object]]::new()
$unclaimed = [System.Collections.Generic.SortedDictionary[int,object]]::new()
$lastResult = $null
# Open connections waiting for a call: kind exec | collect | stop, each with a deadline.
$waiters = [System.Collections.Generic.List[hashtable]]::new()

# Responses are mutated (op, worker info) on the way out; hand out copies of stored ones.
function Copy-Result($Result) {
    $c = [ordered]@{}
    foreach ($k in $Result.Keys) { $c[$k] = $Result[$k] }
    $c
}

function Get-TimeoutMs($Request) {
    if ($null -ne $Request.timeoutMs) { [Math]::Max(0, [int]$Request.timeoutMs) } else { 100000 }
}

function Start-Call([hashtable]$Lane, [string]$Code, [object[]]$Arguments, [bool]$AsJson, [int]$Depth, [string]$Cwd, [object[]]$Using) {
    if ($Lane -eq $main) { Update-Snapshot } else { Initialize-SideLane $Lane }
    if ($Cwd) { $null = Invoke-Quiet $Lane.rs $SyncLocation @($Cwd) }
    # values the client resolved for $using:x, addressed by index from the rewritten code
    $null = Invoke-Quiet $Lane.rs 'param($u) $global:__PwUsing = @($u)' @(, $Using)
    $clashes = @(Get-NameClash $Lane $Code)
    # A native command sets an [int]. An earlier call's code is kept readable but as a [long], so
    # the type says whether this call set it.
    $proxy = $Lane.rs.SessionStateProxy
    $code0 = $proxy.GetVariable('LASTEXITCODE')
    if ($code0 -is [int]) { $proxy.SetVariable('LASTEXITCODE', [long]$code0) }

    $ps = [powershell]::Create()
    $ps.Runspace = $Lane.rs
    $null = $ps.AddScript($Code, $false)
    foreach ($a in $Arguments) { $null = $ps.AddArgument($a) }

    $noInput = [System.Management.Automation.PSDataCollection[psobject]]::new(); $noInput.Complete()
    $out = [System.Management.Automation.PSDataCollection[psobject]]::new()
    $call = @{ ps = $ps; async = $null; fatal = $null; json = $AsJson; depth = $Depth; lane = $Lane
               out = $out; code = $Code; clashes = $clashes
               sw = [Diagnostics.Stopwatch]::StartNew(); startedUtc = [datetime]::UtcNow }
    try { $call.async = $BeginWithOutput.Invoke($ps, @($noInput, $out)) } catch { $call.fatal = $_ }
    $Lane.call = $call
    $call
}

# What a reply says about a call that is still running: nothing was stopped.
function Get-RunningResponse([hashtable]$Call) {
    [ordered]@{
        ok = $false; timedOut = $true; stillRunning = $true; runningId = $Call.id; lane = $Call.lane.name
        output = ''; json = $null; errors = @(); warnings = @(); verbose = @(); information = @()
        durationMs = [int]$Call.sw.ElapsedMilliseconds; location = $null; provider = $null
    }
}

function Complete-Call([hashtable]$Call) {
    $ps = $Call.ps
    $lrs = $Call.lane.rs
    $fatal = $Call.fatal
    if ($Call.async) {
        try { $null = $ps.EndInvoke($Call.async) } catch { $fatal = $_ }
    }
    $results = $Call.out.ReadAll()
    $Call.sw.Stop()
    $AsJson = $Call.json; $Depth = $Call.depth

    # A native command's stderr arrives in the error stream, but is only text: git reports
    # progress and warnings there. Whether the command failed is its exit code.
    $stderr = @(); $errors = @()
    foreach ($rec in $ps.Streams.Error) {
        if ($rec.FullyQualifiedErrorId -in 'NativeCommandError', 'NativeCommandErrorMessage') { $stderr += $rec.ToString() }
        else { $errors += Get-ErrorText $rec $Call.code }
    }
    $exit = $lrs.SessionStateProxy.GetVariable('LASTEXITCODE')
    $nativeExit = if ($exit -is [int]) { $exit } else { 0 }
    if ($fatal) {
        # A terminating error arrives wrapped in the EndInvoke method-call exception, whose
        # own message reads "Exception calling EndInvoke...". Strip those layers so the caller
        # sees what the command actually reported.
        $ex = $fatal.Exception
        while ($ex -is [System.Management.Automation.MethodInvocationException] -and $ex.InnerException) { $ex = $ex.InnerException }
        $errors += $(if ($ex -is [System.Management.Automation.IContainsErrorRecord]) { Get-ErrorText $ex.ErrorRecord $Call.code } else { $ex.Message })
    }
    $errors = @(Group-Repeat $errors)
    $warnings = @(Get-StreamText $ps.Streams.Warning) + $Call.clashes
    $verbose  = @(Get-StreamText $ps.Streams.Verbose)
    $info     = @(Get-StreamText $ps.Streams.Information)

    $text = ''
    $jsonOut = $null
    # $null -ne, not a plain truth test: a one-element collection is unwrapped for boolean
    # conversion, so a command returning $false, 0 or '' would look like no output at all.
    if ($null -ne $results -and $results.Count -gt 0) {
        # formatting runs on the loop thread: bound it before it starts, not after
        if ($results.Count -gt $MaxFormatItems) {
            $warnings += "output has $($results.Count) objects; only the first $MaxFormatItems were formatted - keep the rest in a variable and page it"
            $results = @($results)[0..($MaxFormatItems - 1)]
        }
        if ($AsJson) {
            try { $jsonOut = ($results | ConvertTo-Json -Depth $Depth -Compress -WarningAction SilentlyContinue) }
            catch { $jsonOut = $null }
        }
        try {
            $f = Format-Result $results
            $text = $f.text
            $warnings += $f.warnings
        } catch { $text = '<output could not be formatted>' }
    }

    $ps.Dispose()

    # keep a worker-side warning history (error history is the runspace's own $Error)
    if ($warnings.Count -gt 0) {
        $null = Invoke-Quiet $lrs 'param($w) $global:WorkerWarnings.AddRange([string[]]$w)' @(, $warnings)
    }

    $loc = @(Invoke-Quiet $lrs '[pscustomobject]@{ path = (Get-Location).Path; provider = (Get-Location).Provider.Name }')

    [ordered]@{
        ok          = ($errors.Count -eq 0 -and $nativeExit -eq 0)
        exitCode    = $nativeExit
        stderr      = (Limit-Text ($stderr -join "`n").TrimEnd())
        # true when the caller was told it was still running; its result is final
        timedOut    = [bool]$Call.detached
        lane        = $Call.lane.name
        output      = (Limit-Text $text)
        json        = $jsonOut
        errors      = $errors
        warnings    = $warnings
        verbose     = $verbose
        information = $info
        durationMs  = [int]$Call.sw.ElapsedMilliseconds
        location    = $(if ($loc.Count) { $loc[0].path } else { $null })
        provider    = $(if ($loc.Count) { $loc[0].provider } else { $null })
    }
}

function Update-History([int]$Id, [string]$State, $Resp) {
    $e = $history | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if (-not $e) { return }
    $e.state = $State
    if ($Resp) { $e.durationMs = $Resp.durationMs; $e.ok = $Resp.ok; $e.errors = $Resp.errors.Count }
}

# --- pipe server ----------------------------------------------------------
# Unlimited instances: a new one listens as soon as a client is accepted, so a caller waiting
# on a long call never stops another from connecting.
function New-PipeServer {
    if (-not $IsWindows) {
        # A Unix domain socket; CurrentUserOnly makes it owner-only. Pipe ACLs are Windows-only.
        return [System.IO.Pipes.NamedPipeServerStream]::new(
            $PipeName, [System.IO.Pipes.PipeDirection]::InOut,
            [System.IO.Pipes.NamedPipeServerStream]::MaxAllowedServerInstances,
            [System.IO.Pipes.PipeTransmissionMode]::Byte,
            [System.IO.Pipes.PipeOptions]::Asynchronous -bor [System.IO.Pipes.PipeOptions]::CurrentUserOnly, 4096, 4096)
    }
    $sec = [System.IO.Pipes.PipeSecurity]::new()
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $sec.AddAccessRule([System.IO.Pipes.PipeAccessRule]::new(
            $me, [System.IO.Pipes.PipeAccessRights]::FullControl,
            [System.Security.AccessControl.AccessControlType]::Allow))
    [System.IO.Pipes.NamedPipeServerStreamAcl]::Create(
        $PipeName, [System.IO.Pipes.PipeDirection]::InOut,
        [System.IO.Pipes.NamedPipeServerStream]::MaxAllowedServerInstances,
        [System.IO.Pipes.PipeTransmissionMode]::Byte,
        [System.IO.Pipes.PipeOptions]::Asynchronous, 4096, 4096, $sec)
}

$enc = [System.Text.UTF8Encoding]::new($false)

# Connections the loop is still talking to, never blocked on: reading the request, writing the
# reply, or reading the client's 'ack' that it took the reply. Each stage is an async task the
# loop waits on beside everything else, with a deadline.
$pending = [System.Collections.Generic.List[hashtable]]::new()
$RequestReadMs = 5000
$ReplyMs = 30000

function Get-Payload($Resp) {
    foreach ($k in $workerInfo.Keys) { $Resp[$k] = $workerInfo[$k] }
    try { $Resp | ConvertTo-Json -Depth 6 -Compress } catch { '{"ok":false,"errors":["worker could not serialize response"]}' }
}

# Queues the reply. A reply counts as delivered only when the client acknowledges it; $Group
# (mode hold | release, id, resp, pending, ok) decides what happens to a held result once every
# reply in it has been acknowledged or has failed.
function Send-Response([hashtable]$Conn, $Resp, [hashtable]$Group) {
    try {
        $bytes = $enc.GetBytes((Get-Payload $Resp) + "`n")
        $task = $Conn.pipe.WriteAsync($bytes, 0, $bytes.Length)
        $pending.Add(@{ conn = $Conn; stage = 'write'; task = $task; group = $Group; deadline = [datetime]::UtcNow.AddMilliseconds($ReplyMs) })
    } catch { Complete-Send @{ conn = $Conn; group = $Group } $false }
}

# Only for the shutdown reply, sent as the process ends: a small payload fits the pipe buffer, and
# the drain waits for the client to take it (Disconnect would discard it).
function Send-ResponseNow([hashtable]$Conn, $Resp) {
    try {
        $Conn.writer.WriteLine((Get-Payload $Resp))
        try { $Conn.pipe.WaitForPipeDrain() } catch { }
    } catch { } finally { Close-Connection $Conn }
}

function Complete-Send([hashtable]$P, [bool]$Ok) {
    $null = $pending.Remove($P)
    Close-Connection $P.conn
    $g = $P.group
    if (-not $g) { return }
    $g.pending--
    if ($Ok) { $g.ok = $true }
    if ($g.pending -gt 0) { return }
    if ($g.mode -eq 'hold' -and -not $g.ok) { Add-Unclaimed $g.id $g.resp }
    if ($g.mode -eq 'release' -and $g.ok) { $null = $unclaimed.Remove($g.id) }
}

function Step-Pending([hashtable]$P) {
    $t = $P.task
    $failed = $t.IsFaulted -or $t.IsCanceled
    switch ($P.stage) {
        'request' {
            $null = $pending.Remove($P)
            if ($failed -or $null -eq $t.Result) { Close-Connection $P.conn; return }
            try { Invoke-Request $P.conn $t.Result }
            catch { Send-Response $P.conn ([ordered]@{ ok = $false; op = 'error'; errors = @("worker request handling failed: $_") }) }
        }
        'write' {
            if ($failed) { return Complete-Send $P $false }
            $P.stage = 'ack'
            $P.task = $P.conn.reader.ReadLineAsync()
            $P.deadline = [datetime]::UtcNow.AddMilliseconds($ReplyMs)
        }
        'ack' { Complete-Send $P (-not $failed -and $t.Result -eq 'ack') }
    }
}

function Stop-Pending([hashtable]$P) {
    if ($P.stage -eq 'request') { $null = $pending.Remove($P); Close-Connection $P.conn }
    else { Complete-Send $P $false }
}

function Close-Connection([hashtable]$Conn) {
    try { $Conn.reader.Dispose(); $Conn.writer.Dispose() } catch { }
    try { if ($Conn.pipe.IsConnected) { $Conn.pipe.Disconnect() } } catch { }
    try { $Conn.pipe.Dispose() } catch { }
}

# The parent's exit is a wait handle in the loop, not a periodic check.
function Get-ParentHandle {
    if ($ParentPid -le 0) { return $null }
    try { ([System.IAsyncResult][System.Diagnostics.Process]::GetProcessById($ParentPid).WaitForExitAsync()).AsyncWaitHandle }
    catch { $null }   # already gone: the loop's first check ends the worker
}
$parentHandle = Get-ParentHandle
$parentGone = ($ParentPid -gt 0 -and -not $parentHandle)

function Add-Waiter([hashtable]$Conn, [string]$Kind, [hashtable]$Call, [int]$TimeoutMs) {
    $waiters.Add(@{ conn = $Conn; kind = $Kind; call = $Call; deadline = [datetime]::UtcNow.AddMilliseconds($TimeoutMs) })
}

function Get-UnclaimedNote {
    if ($unclaimed.Count) { "call(s) $(@($unclaimed.Keys) -join ', ') finished in the background; 'pw -Collect -Id <n>' returns each result" }
}

# A finished call's result goes to whoever is waiting on it, else it is held until collected.
$MaxUnclaimed = 50
function Complete-Running([hashtable]$Call) {
    # remove first: a throw below must not leave a signalled call in the loop's wait set
    $Call.lane.call = $null
    $null = $calls.Remove($Call.id)
    $idle.Restart()
    $resp = try { Complete-Call $Call } catch {
        [ordered]@{ ok = $false; timedOut = [bool]$Call.detached; lane = $Call.lane.name; output = ''; json = $null
            errors = @("worker failed to collect the call's result: $_"); warnings = @(); verbose = @(); information = @()
            durationMs = [int]$Call.sw.ElapsedMilliseconds; location = $null; provider = $null }
    }
    $resp.id = $Call.id
    Update-History $Call.id 'done' $resp
    $script:lastResult = Copy-Result $resp
    $mine = @($waiters | Where-Object { $_.call -eq $Call })
    foreach ($w in $mine) { $null = $waiters.Remove($w) }
    # a waiter killed mid-wait (tool call reaped, Ctrl+C) loses only its notification: with no
    # reply acknowledged, the result is held
    if (-not $mine.Count) { return Add-Unclaimed $Call.id $resp }
    $group = @{ mode = 'hold'; id = $Call.id; resp = $resp; pending = $mine.Count; ok = $false }
    foreach ($w in $mine) {
        $r = Copy-Result $resp
        $r.op = $(if ($w.kind -eq 'exec') { 'exec' } else { 'collect' })
        if ($w.kind -eq 'exec' -and ($n = Get-UnclaimedNote)) { $r.warnings = @($r.warnings) + $n }
        Send-Response $w.conn $r $group
    }
}

function Add-Unclaimed([int]$Id, $Resp) {
    $unclaimed[$Id] = $Resp
    while ($unclaimed.Count -gt $MaxUnclaimed) { $null = $unclaimed.Remove(@($unclaimed.Keys)[0]) }
}

function Complete-Expired([hashtable]$Waiter) {
    $call = $Waiter.call
    # finished since the completion pass: the next pass delivers it to this waiter too
    if ($call.async -and $call.async.IsCompleted) { return }
    if (-not $waiters.Remove($Waiter)) { return }
    if ($Waiter.kind -eq 'stop' -and $call.lane -ne $main) {
        # A side call deaf to Stop() is abandoned with its runspace, which is neither disposed
        # (that can block on the same wait) nor reused. Main's state is untouched. Every client
        # waiting on the call hears it, not only the one that asked for the stop.
        $call.lane.call = $null
        $null = $sideLanes.Remove($call.lane)
        $null = $calls.Remove($call.id)
        Update-History $call.id 'abandoned' $null
        $all = @($Waiter) + @($waiters | Where-Object { $_.call -eq $call })
        foreach ($w in $all) {
            $null = $waiters.Remove($w)
            $null = Send-Response $w.conn ([ordered]@{ ok = $false; op = $(if ($w.kind -eq 'exec') { 'exec' } else { 'collect' })
                    id = $call.id; lane = $call.lane.name; abandoned = $true; errors = @(
                        "call $($call.id) did not stop; its side runspace $($call.lane.name) was abandoned. The main lane is untouched.") })
        }
        return
    }
    $call.detached = $true
    $resp = Get-RunningResponse $call
    $resp.id = $call.id
    $resp.op = $(if ($Waiter.kind -eq 'exec') { 'exec' } else { 'collect' })
    if ($Waiter.kind -eq 'stop') {
        $resp.errors = @("call $($call.id) did not stop and keeps running on the main lane; Restart-Worker ends the worker and all its state.")
    }
    $null = Send-Response $Waiter.conn $resp
}

function Invoke-Exec([hashtable]$Conn, $req) {
    $want = if ($req.lane) { ([string]$req.lane).ToLowerInvariant() } else { 'auto' }
    $lane = $null
    if ($want -ne 'side' -and -not $main.call) { $lane = $main }
    elseif ($want -ne 'main') { $lane = Get-SideLane }
    if (-not $lane) {
        $busy = if ($want -eq 'main') { $main.call } else { @($sideLanes | ForEach-Object { $_.call })[0] }
        $ago = [int]$busy.sw.Elapsed.TotalSeconds
        $what = if ($want -eq 'main') { 'the main lane is' } else { "all $MaxSideLanes side lanes are" }
        return Send-Response $Conn ([ordered]@{ ok = $false; op = 'exec'; busy = $true; runningId = $busy.id; errors = @(
                    "BUSY - $what running (call $($busy.id), ${ago}s); nothing was run. 'pw -Collect -Id $($busy.id)' waits for it; 'pw -Stop -Id $($busy.id)' stops it.") })
    }

    $t = Get-TimeoutMs $req
    $d = if ($req.depth) { [int]$req.depth } else { 4 }
    $a = if ($null -ne $req.args) { @($req.args) } else { @() }
    $u = if ($null -ne $req.using) { @($req.using) } else { @() }
    $call = Start-Call $lane $req.code $a ([bool]$req.json) $d ([string]$req.cwd) $u
    $call.id = $script:historyNext
    $script:historyNext++
    $calls[$call.id] = $call
    $history.Add([ordered]@{
            id         = $call.id
            code       = $req.code
            lane       = $lane.name
            state      = 'running'
            startedUtc = $call.startedUtc.ToString('o')
            durationMs = $null
            ok         = $null
            errors     = 0
        })
    while ($history.Count -gt $historyMax) { $history.RemoveAt(0) }

    if ($t -eq 0) {
        # -Background: the reply is the call id; the result waits for a collect
        $call.detached = $true
        $resp = Get-RunningResponse $call
        $resp.id = $call.id; $resp.op = 'exec'; $resp.background = $true
        return Send-Response $Conn $resp
    }
    Add-Waiter $Conn 'exec' $call $t
}

function Invoke-Collect([hashtable]$Conn, $req) {
    $t = Get-TimeoutMs $req
    $id = if ($req.id) { [int]$req.id } else { 0 }
    if (-not $id -and $req.stop) {
        # a stop without an id targets a running call only - never a held or re-read result
        $running = @($calls.Values)
        $c = @($running | Where-Object { $_.detached })[0]
        if (-not $c -and $running.Count -eq 1) { $c = $running[0] }
        if (-not $c) {
            $msg = if ($running.Count) { "several calls are running ($(@($running.id) -join ', ')); name one with -Id" } else { 'nothing is running - nothing was stopped' }
            return Send-Response $Conn ([ordered]@{ ok = $false; op = 'collect'; errors = @($msg) })
        }
        $id = $c.id
    }
    elseif (-not $id) {
        # oldest finished-but-unclaimed first, then the oldest call someone was told is running
        if ($unclaimed.Count) { $id = @($unclaimed.Keys)[0] }
        else { $c = @($calls.Values | Where-Object { $_.detached })[0]; if ($c) { $id = $c.id } }
    }
    if ($id -and $unclaimed.ContainsKey($id)) {
        # removed only once the client has taken it - a collector killed mid-reply loses nothing
        $r = Copy-Result $unclaimed[$id]; $r.op = 'collect'
        return Send-Response $Conn $r @{ mode = 'release'; id = $id; pending = 1; ok = $false }
    }
    if ($id -and $calls.ContainsKey($id)) {
        $call = $calls[$id]
        if ($req.stop) {
            # BeginStop, never Stop(): a call deaf to it would otherwise freeze the whole loop
            try { $null = $call.ps.BeginStop($null, $null) } catch { }
            return Add-Waiter $Conn 'stop' $call ([Math]::Min([Math]::Max($t, 1000), 15000))
        }
        if ($t -eq 0) { $call.detached = $true; $r = Get-RunningResponse $call; $r.id = $id; $r.op = 'collect'; return Send-Response $Conn $r }
        return Add-Waiter $Conn 'collect' $call $t
    }
    if ($lastResult -and (-not $req.id -or $lastResult.id -eq $id)) {
        $r = Copy-Result $lastResult; $r.reread = $true; $r.op = 'collect'
        return Send-Response $Conn $r
    }
    $msg = if ($req.id) { "no call $id is running or held - it was collected already or is unknown" } else { 'nothing to collect - no call has finished in this worker' }
    $null = Send-Response $Conn ([ordered]@{ ok = $false; op = 'collect'; errors = @($msg) })
}

function Invoke-Request([hashtable]$Conn, [string]$Line) {
    $req = $Line | ConvertFrom-Json
    # Adopt the caller's Claude process, but only from a caller in this worker's own session (the
    # client sends parentPid only then): a ping from another session must never re-parent it. A
    # pid whose handle cannot be taken keeps the current watch.
    if ($req.parentPid -and [int]$req.parentPid -gt 0 -and [int]$req.parentPid -ne $ParentPid) {
        $old = $ParentPid
        $script:ParentPid = [int]$req.parentPid
        if ($h = Get-ParentHandle) { $script:parentHandle = $h; $workerInfo.parentPid = $ParentPid; Write-StateFile }
        else { $script:ParentPid = $old }
    }
    # Only use counts toward the idle limit. A ping, a history read or a sweep's liveness check
    # must not, or every session start's sweep would keep an orphaned worker alive forever.
    if ($req.op -in 'exec', 'collect') { $idle.Restart() }
    switch ($req.op) {
        'ping' {
            $running = @($calls.Values | ForEach-Object { [ordered]@{ id = $_.id; lane = $_.lane.name; seconds = [int]$_.sw.Elapsed.TotalSeconds } })
            $null = Send-Response $Conn ([ordered]@{ ok = $true; op = 'ping'; running = $running; unclaimed = @($unclaimed.Keys) })
        }
        'shutdown' { Send-ResponseNow $Conn ([ordered]@{ ok = $true; op = 'shutdown' }); $script:keepRunning = $false }
        'exec' { Invoke-Exec $Conn $req }
        'collect' { Invoke-Collect $Conn $req }
        'history' {
            $n = if ($req.last) { [int]$req.last } else { $history.Count }
            $take = [Math]::Min($n, $history.Count)
            $null = Send-Response $Conn ([ordered]@{ ok = $true; op = 'history'; entries = @($history | Select-Object -Last $take) })
        }
        default { Send-Response $Conn ([ordered]@{ ok = $false; op = 'unknown'; errors = @("unknown op '$($req.op)'") }) }
    }
}

function Receive-Connection {
    $pipe = $script:listener
    try { $pipe.EndWaitForConnection($script:acceptAr) } catch { try { $pipe.Dispose() } catch { }; $pipe = $null }
    # listen again before handling anything, so the next caller never finds the pipe busy
    $script:listener = New-PipeServer
    $script:acceptAr = $listener.BeginWaitForConnection($null, $null)
    if (-not $pipe) { return }

    $conn = @{ pipe = $pipe
               reader = [System.IO.StreamReader]::new($pipe, $enc, $false, 4096, $true)
               writer = [System.IO.StreamWriter]::new($pipe, $enc, 4096, $true) }
    $conn.writer.AutoFlush = $true
    # read in the loop like any other wait: a client that connects and never writes costs nothing
    $pending.Add(@{ conn = $conn; stage = 'request'; task = $conn.reader.ReadLineAsync(); group = $null
                    deadline = [datetime]::UtcNow.AddMilliseconds($RequestReadMs) })
}

Update-Snapshot
$listener = New-PipeServer
$acceptAr = $listener.BeginWaitForConnection($null, $null)
$idle = [Diagnostics.Stopwatch]::StartNew()
$keepRunning = -not $parentGone

# One thread owns all state. It sleeps in WaitAny on: a client connecting, the parent exiting,
# and every running call finishing. Its timeout is the nearest waiter deadline, or the idle
# limit when nothing is running - a timer, not a poll.
while ($keepRunning) {
    try {
        $handles = [System.Collections.Generic.List[System.Threading.WaitHandle]]::new()
        $handles.Add($acceptAr.AsyncWaitHandle)
        if ($parentHandle) { $handles.Add($parentHandle) }
        foreach ($c in $calls.Values) { if ($c.async) { $handles.Add($c.async.AsyncWaitHandle) } }
        # WaitAny takes at most 64 handles; a connection past that is still served on each pass
        # and by its deadline
        foreach ($p in $pending) { if ($handles.Count -lt 64) { $handles.Add(([System.IAsyncResult]$p.task).AsyncWaitHandle) } }

        $timeoutMs = [double]::PositiveInfinity
        foreach ($w in @($waiters) + @($pending)) { $timeoutMs = [Math]::Min($timeoutMs, ($w.deadline - [datetime]::UtcNow).TotalMilliseconds) }
        if (-not $calls.Count -and -not $waiters.Count -and -not $pending.Count) {
            $timeoutMs = [Math]::Min($timeoutMs, $IdleTimeoutMinutes * 60000 - $idle.ElapsedMilliseconds)
        }
        $ms = if ([double]::IsInfinity($timeoutMs)) { -1 } else { [int][Math]::Max(0, [Math]::Min($timeoutMs, [int]::MaxValue)) }
        $null = [System.Threading.WaitHandle]::WaitAny($handles.ToArray(), $ms)

        if ($parentHandle -and $parentHandle.WaitOne(0)) { break }
        if ($acceptAr.IsCompleted) { $null = Receive-Connection }
        foreach ($p in @($pending)) { if ($p.task.IsCompleted) { Step-Pending $p } }
        foreach ($c in @($calls.Values)) { if (-not $c.async -or $c.async.IsCompleted) { Complete-Running $c } }
        $now = [datetime]::UtcNow
        foreach ($w in @($waiters)) { if ($w.deadline -le $now) { Complete-Expired $w } }
        foreach ($p in @($pending)) { if ($p.deadline -le $now -and -not $p.task.IsCompleted) { Stop-Pending $p } }
        if (-not $calls.Count -and -not $waiters.Count -and -not $pending.Count -and $idle.Elapsed.TotalMinutes -ge $IdleTimeoutMinutes) { break }
    } catch {
        # a channel fault must never take the worker down; replace a broken listener
        try { if (-not $acceptAr -or $acceptAr.IsCompleted) { try { $listener.Dispose() } catch { }; $listener = New-PipeServer; $acceptAr = $listener.BeginWaitForConnection($null, $null) } } catch { break }
    }
}

try { $listener.Dispose() } catch { }
# Whatever the calls started - Start-Job children, native exes - goes with the worker, on every
# way out: shutdown, idle, parent exit. The tree walk lives in the module (Get-ProcessTree).
try {
    $m = Import-Module (Join-Path $PSScriptRoot 'PSWorker.psd1') -PassThru
    & $m { Stop-ProcessTree @(Get-ProcessTree $args[0]) } $PID
} catch { }
# Environment.Exit, not `exit`: with calls still running, `exit 0` left the process alive past
# the caller's 1.5 s shutdown wait. No runspace is closed first - that could block the same way.
if (-not $IsWindows) { try { $stateFile.Dispose() } catch { } }   # deletes it; on Windows the exit does
[System.Environment]::Exit(0)

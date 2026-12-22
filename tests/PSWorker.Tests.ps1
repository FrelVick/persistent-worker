# Tests the worker's replies and lifecycle against real workers under their own session ids; the
# calling session's worker is never touched. Pester 3.4 to 4 syntax. Run through ./check.ps1.

$modulePath = Join-Path $PSScriptRoot '..\module\PSWorker\PSWorker.psd1' | Resolve-Path | ForEach-Object Path
Import-Module $modulePath -Force
$sid = "pester-$PID"
# This process plays Claude: its workers end with it, and no other session's sweep takes them for idle ones.
$env:CLAUDE_PID = $PID

# One call: its text, console stderr, warnings, errors and exit code.
function Invoke-Probe([scriptblock]$Block, [hashtable]$With = @{}) {
    $keep = [Console]::Error; $sw = [IO.StringWriter]::new(); [Console]::SetError($sw)
    try { $all = @(Invoke-Worker $Block -SessionId $sid @With 2>&1 3>&1) } finally { [Console]::SetError($keep) }
    [pscustomobject]@{
        Exit     = $LASTEXITCODE
        Text     = (@($all | Where-Object { $_ -is [string] }) -join "`n")
        Errors   = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() })
        Warnings = @($all | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { $_.Message })
        Stderr   = $sw.ToString().Trim()
    }
}

# Is there a worker, as the client decides it when nothing answers.
function Test-Alive([string]$Session) { & (Get-Module PSWorker) { Test-WorkerAlive $args[0] } $Session }
function Suspend-Process([int]$Id) {
    if (-not $IsWindows) { /bin/kill -STOP $Id; return }
    if (-not ('PSWorkerTest.Nt' -as [type])) {
        Add-Type -Namespace PSWorkerTest -Name Nt -MemberDefinition '[DllImport("ntdll.dll")] public static extern int NtSuspendProcess(System.IntPtr h);'
    }
    $null = [PSWorkerTest.Nt]::NtSuspendProcess((Get-Process -Id $Id).Handle)
}

$null = Start-Worker -SessionId $sid
if (-not $IsWindows) {
    # the tests' native commands are written for cmd; elsewhere sh plays its part
    $null = Invoke-Probe { function global:cmd { /bin/sh -c ($args[-1] -replace ' & ', '; ') } }
}
try {
    Describe 'native commands' {
        It 'prints stderr as text and succeeds on exit 0' {
            $r = Invoke-Probe { cmd /c "echo note 1>&2 & exit 0" }
            $r.Exit | Should Be 0
            $r.Errors.Count | Should Be 0
            $r.Stderr | Should Be 'note'
        }
        It 'returns the exit code of a silent failure' {
            (Invoke-Probe { cmd /c "exit 3" }).Exit | Should Be 3
        }
        It 'does not carry an exit code into the next call, but keeps it readable' {
            $null = Invoke-Probe { cmd /c "exit 3" }
            $r = Invoke-Probe { "was $LASTEXITCODE" }
            $r.Exit | Should Be 0
            $r.Text | Should Be 'was 3'
        }
        It 'reports a repeat of the same exit code' {
            $null = Invoke-Probe { cmd /c "exit 3" }
            (Invoke-Probe { cmd /c "exit 3" }).Exit | Should Be 3
        }
        It 'still fails on a PowerShell error beside a clean native command' {
            $r = Invoke-Probe { cmd /c "exit 0"; Write-Error 'soft' }
            $r.Exit | Should Be 1
            $r.Errors[0] | Should Match '^soft'
        }
        It 'decodes UTF-8 output' {
            $r = Invoke-Probe { pwsh -NoProfile -Command "[Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false); [string][char]0xE9 + [char]0x2716 + [char]0x416" }
            $r.Text | Should Be ([string][char]0xE9 + [char]0x2716 + [char]0x416)
        }
        It 'decodes a console tool that follows the code page' {
            (Invoke-Probe { cmd /c "echo $([char]0xE9)" }).Text | Should Be ([string][char]0xE9)
        }
    }

    Describe 'errors' {
        It 'returns the output written before a terminating error' {
            $r = Invoke-Probe { 'before'; throw 'boom' }
            $r.Text | Should Be 'before'
            $r.Errors[0] | Should Match '^boom'
            $r.Exit | Should Be 1
        }
        It 'names the line and statement' {
            $r = Invoke-Probe {
                'a'
                $nothing.Trim()
            }
            $r.Errors[0] | Should Match 'null-valued expression\. \[line 3: \$nothing\.Trim\(\)\]'
        }
        It 'names the caller line when a function raised the error' {
            $r = Invoke-Probe {
                Get-Item 'C:\no\such\file'
            }
            $r.Errors[0] | Should Match "\[line 2: Get-Item"
        }
        It 'says a repeated error once, with its count' {
            $r = Invoke-Probe { foreach ($n in 1..13) { $nothing.Trim() } }
            $r.Errors.Count | Should Be 1
            $r.Errors[0] | Should Match '\(x13\)$'
        }
        It 'lists the parameters after a wrong one' {
            $r = Invoke-Probe { function Get-Thing { [CmdletBinding()] param($Path, $Since) }; Get-Thing -Form 1 }
            $r.Errors[0] | Should Match 'Get-Thing takes: -Path, -Since \[line'
        }
        It 'returns partial output of a stopped background call' {
            $null = Invoke-Probe { 'early'; Start-Sleep 60 } @{ Background = $true }
            $id = (Get-WorkerHistory -SessionId $sid -Last 1).Id
            Start-Sleep -Milliseconds 500
            $out = @(Invoke-Worker -Stop -Id $id -SessionId $sid 2>$null)
            $out -contains 'early' | Should Be $true
        }
    }

    Describe 'names that differ only in case' {
        It 'warns once when a call assigns over an earlier variable' {
            $null = Invoke-Probe { $Turns = 1..5 }
            $r = Invoke-Probe { $turns = 'x' }
            $r.Warnings.Count | Should Be 1
            $r.Warnings[0] | Should Match '\$turns and \$Turns are one variable'
            (Invoke-Probe { $turns = 'y' }).Warnings.Count | Should Be 0
        }
        It 'warns on a loop variable that is its own collection' {
            (Invoke-Probe { $Keys1 = 1, 2; foreach ($keys1 in $Keys1) { $keys1 } }).Warnings[0] | Should Match 'one variable'
        }
        It 'warns on the loop alone, over a variable from an earlier call' {
            $null = Invoke-Probe { $Rows9 = 1, 2 }
            (Invoke-Probe { foreach ($rows9 in $Rows9) { } }).Warnings.Count | Should Be 1
        }
        It 'keeps the value that was assigned over, the first one only' {
            $null = Invoke-Probe { $Keep7 = 'precious' }
            (Invoke-Probe { $keep7 = 'x' }).Warnings[0] | Should Match "\`$PwWas\['Keep7'\]"
            $null = Invoke-Probe { $KEEP7 = 'y' }
            (Invoke-Probe { $PwWas['Keep7'] }).Text | Should Be 'precious'
        }
        It 'keeps the collection a loop variable replaced' {
            $null = Invoke-Probe { $Rows8 = 1, 2, 3 }
            $null = Invoke-Probe { foreach ($rows8 in $Rows8) { } }
            (Invoke-Probe { $PwWas['Rows8'] -join ',' }).Text | Should Be '1,2,3'
        }
        It 'sees an assignment inside an expandable string' {
            $null = Invoke-Probe { $Inner6 = 1 }
            (Invoke-Probe { "$($inner6 = 2; $inner6)" }).Warnings.Count | Should Be 1
        }
        It 'does not share kept values between lanes' {
            $null = Invoke-Probe { $Lane5 = 'main' }
            $null = Invoke-Probe { $lane5 = 'side' } @{ Lane = 'Side' }
            (Invoke-Probe { [string]$PwWas.ContainsKey('Lane5') }).Text | Should Be 'False'
        }
        It 'stays silent for the same spelling, a function local, a child scope and a built-in name' {
            $null = Invoke-Probe { $Cache = 1 }
            (Invoke-Probe { $Cache = 2 }).Warnings.Count | Should Be 0
            (Invoke-Probe { function f { $cache = 3 }; f; & { $cache = 4 }; $Cache }).Warnings.Count | Should Be 0
            (Invoke-Probe { $matches = 1; $error1 = 2 }).Warnings.Count | Should Be 0
        }
    }

    Describe 'a call that outlives the wait' {
        It 'is reported as running, not as an error, and collects later' {
            $r = Invoke-Probe { Start-Sleep 3; 'finished' } @{ TimeoutSec = 1 }
            $r.Exit | Should Be 0
            $r.Errors.Count | Should Be 0
            $r.Text | Should Match '^STILL RUNNING after 1s - call (\d+)'
            $PwLastResult.Running | Should Be $true
            $id = [int][regex]::Match($r.Text, 'call (\d+)').Groups[1].Value
            $c = @(Invoke-Worker -Collect -Id $id -TimeoutSec 1 -SessionId $sid 2>&1)
            $LASTEXITCODE | Should Be 0
            $c[0] | Should Match '^STILL RUNNING'
            @(Invoke-Worker -Collect -Id $id -TimeoutSec 20 -SessionId $sid) -contains 'finished' | Should Be $true
        }
        It 'still refuses a busy lane as an error' {
            $null = Invoke-Probe { Start-Sleep 60 } @{ Background = $true; Lane = 'Main' }
            $r = Invoke-Probe { 1 } @{ Lane = 'Main' }
            $null = Invoke-Worker -Stop -SessionId $sid 2>&1
            $r.Exit | Should Be 1
            $r.Errors[0] | Should Match '^BUSY'
        }
    }

    Describe 'finding and ending a worker' {
        It 'lists this worker' {
            $w = @(Get-Worker -All | Where-Object SessionId -eq $sid)
            $w.Count | Should Be 1
            $w[0].ProcessId | Should Be $PwLastResult.WorkerPid
            $w[0].State | Should Be 'idle'
        }
        It 'reports a session without a worker as such' {
            Get-Worker -SessionId "none-$PID" | Should Be 'no worker for this session'
            $e = @(Invoke-Worker { 1 } -SessionId "none-$PID" 2>&1)
            $LASTEXITCODE | Should Be 1
            "$($e[0])" | Should Match 'no worker for session'
            "$(@(Invoke-Worker -Collect -SessionId "none-$PID" 2>&1)[0])" | Should Match 'nothing to collect'
        }
        It 'writes nothing beside the module' {
            @(Get-ChildItem (Split-Path $modulePath)).Count | Should Be 4
        }
        It 'ends with one worker when two calls start it at once, and restarts, stops and is killed cleanly' {
            $race = "race-$PID"
            $jobs = 1..2 | ForEach-Object { Start-ThreadJob { Import-Module $using:modulePath; Start-Worker -SessionId $using:race } }
            $out = @($jobs | Wait-Job -Timeout 40 | Receive-Job); $jobs | Remove-Job -Force
            $out.Count | Should Be 2
            @($out | ForEach-Object { [regex]::Match($_, 'pid=(\d+)').Groups[1].Value } | Select-Object -Unique).Count | Should Be 1
            # a child the worker started goes with it
            $child = [int](Invoke-Worker { $hide = if ($IsWindows) { @{ WindowStyle = 'Hidden' } } else { @{} }; (Start-Process pwsh -ArgumentList '-NoProfile -Command Start-Sleep 90' @hide -PassThru).Id } -SessionId $race)
            Restart-Worker -SessionId $race | Should Match '^restarted worker'
            Get-Process -Id $child -ErrorAction SilentlyContinue | Should BeNullOrEmpty
            Stop-Worker -SessionId $race | Should Match 'graceful'
            Get-Worker -SessionId $race | Should Be 'no worker for this session'
            Test-Alive $race | Should Be $false
            $null = Start-Worker -SessionId $race
            Test-Alive $race | Should Be $true
            $w = Get-Worker -All | Where-Object SessionId -eq $race
            $p = Get-Process -Id $w.ProcessId; $p.Kill(); $null = $p.WaitForExit(5000)
            Test-Alive $race | Should Be $false
            @(Get-Worker -All | Where-Object SessionId -eq $race).Count | Should Be 0
            Start-Worker -SessionId $race | Should Match '^started'
            Stop-Worker -SessionId $race | Should Match 'graceful'
        }
        It 'does not hand a worker to a Claude that only lists or sweeps' {
            # a claude started from a tool call inherits the outer session id but has a pid of its own
            $outer = "outer-$PID"; $keepId = $env:CLAUDE_CODE_SESSION_ID; $keepPid = $env:CLAUDE_PID
            $null = Start-Worker -SessionId $outer
            $hide = if ($IsWindows) { @{ WindowStyle = 'Hidden' } } else { @{} }
            $inner = Start-Process pwsh -ArgumentList '-NoProfile -Command Start-Sleep 60' @hide -PassThru
            try {
                $env:CLAUDE_CODE_SESSION_ID = $outer; $env:CLAUDE_PID = $inner.Id
                $null = Clear-Worker -SessionId "inner-$PID"
                (Get-Worker -All | Where-Object SessionId -eq $outer).ParentPid | Should Be $PID
            } finally { $env:CLAUDE_CODE_SESSION_ID = $keepId; $env:CLAUDE_PID = $keepPid; $inner.Kill() }
            Stop-Worker -SessionId $outer | Should Match 'graceful'
        }
        It 'keeps a worker that does not answer in time, as its parent is unknown' {
            $slow = "slow-$PID"
            $null = Start-Worker -SessionId $slow
            $id = (Get-Worker -All | Where-Object SessionId -eq $slow).ProcessId
            Suspend-Process $id
            $found = Get-Worker -All | Where-Object SessionId -eq $slow
            $found.ProcessId | Should Be $id
            $found.ParentPid | Should Be 0
            $found.State | Should Be 'no answer'
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            Clear-Worker -SessionId $sid | Where-Object { $_ -match $slow } | Should Match '^kept .*no answer'
            $clock.Elapsed.TotalSeconds | Should BeLessThan 10   # the hook that sweeps has 30 s
            Stop-Worker -SessionId $slow | Should Match "force-killed $id"
        }
        It 'finds and stops a frozen worker, which cannot answer' {
            $frozen = "frozen-$PID"
            $null = Start-Worker -SessionId $frozen
            $id = (Get-Worker -All | Where-Object SessionId -eq $frozen).ProcessId
            Suspend-Process $id
            Test-Alive $frozen | Should Be $true
            Stop-Worker -SessionId $frozen | Should Match "force-killed $id"
            $null = (Get-Process -Id $id -ErrorAction SilentlyContinue)?.WaitForExit(5000)
            Get-Process -Id $id -ErrorAction SilentlyContinue | Should BeNullOrEmpty
        }
    }
    Describe 'results' {
        It 'gives unrelated shapes their own tables' {
            $r = Invoke-Probe { [pscustomobject]@{ A = 1 }; [pscustomobject]@{ B = 2; C = 3 } }
            $r.Text | Should Match 'A\s'
            $r.Text | Should Match 'B\s+C'
            $r.Warnings.Count | Should Be 0
        }
        It 'names the columns a table left out' {
            $r = Invoke-Probe { [pscustomobject]@{ A = 1 }; [pscustomobject]@{ A = 2; Extra = 3 } }
            $r.Warnings[0] | Should Match 'first row lacks them: Extra$'
        }
        It 'keeps files and folders in one table' {
            $r = Invoke-Probe { Get-ChildItem $PSHOME | Select-Object -First 60 }
            ([regex]::Matches($r.Text, 'LastWriteTime')).Count | Should Be 1
        }
        It 'keeps pre-formatted output intact' {
            (Invoke-Probe { [pscustomobject]@{ A = 1 } | Format-Table; [pscustomobject]@{ B = 2 } | Format-List }).Text | Should Match 'B : 2'
        }
        It 'says so when the result is only $null' {
            $r = Invoke-Probe { $o = [pscustomobject]@{ Value = 1 }; $o.Valeu }
            $r.Warnings[0] | Should Match 'the result is \$null'
            $r.Exit | Should Be 0
        }
        It 'does not take no output, $false, 0 or an empty string for $null' {
            foreach ($b in { $x = 1 }, { $false }, { 0 }, { '' }) { (Invoke-Probe $b).Warnings.Count | Should Be 0 }
            (Invoke-Probe { $false }).Text | Should Be 'False'
        }
        It 'returns one JSON document' {
            (Invoke-Probe { [pscustomobject]@{ A = 1 } } @{ AsJson = $true }).Text | Should Be '{"A":1}'
        }
    }
}
finally { foreach ($name in $sid, "race-$PID", "outer-$PID", "slow-$PID", "frozen-$PID") { Stop-Worker -SessionId $name | Out-Null } }

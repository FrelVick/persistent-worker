# Design

## Install: why one file on the module path

Claude Code runs each tool call as `pwsh -NoProfile`, so a profile entry never executes. Module autoloading
does, so `install.ps1` writes a one-file manifest whose `RootModule` is the absolute path of the plugin's
`PSWorker.psm1`. `Get-Alias pw` finds nothing until the module has loaded; check with `pw { 1 }`.

## Transport

- A local named pipe, `\\.\pipe\ClaudePSWorker-<session id>`, one JSON line per request, one connection per
  request. A new pipe instance listens as soon as one is accepted, so a client waiting on a long call never
  blocks another.
- `run/<session id>.json` beside `Worker.ps1` says which process serves a session: pid, start time, parent pid.
  The worker holds it open and only one process can, so two calls starting a worker at once end with one.
  Windows deletes it when the process ends, killed included. On Linux a lock file in the temp folder does the
  excluding, and a killed worker's state file stays until the next read finds its process gone. Each copy of
  the module lists only its own workers, but reaches any worker by its pipe.
- A failed connect with no state file means there is no worker, and nothing was sent. With one, the client waits
  up to 15 s, then reports the worker as hung.
- Parent pids come from a Toolhelp snapshot, or `ps` on Linux, not `Win32_Process`: a query of that class was
  seen to take 5-6 s.
- The worker is one thread sleeping in `WaitHandle.WaitAny` on a client connecting, the parent Claude process
  exiting, and each running call finishing. Reading a request, writing a reply and reading the client's `ack`
  are async tasks with deadlines, so no client can hold the loop. A reply counts as delivered only on the ack.

## Execution

- Calls run in reused runspaces, dot-sourced into global scope, so plain assignments persist without `$global:`.
  The worker's own housekeeping runs in local scope and never overwrites a user's variable.
- `pw` takes a scriptblock, not a string: syntax errors fail in the caller before anything is sent, and variables
  resolve in the worker rather than being expanded by the caller.
- `$using:x` and `-ArgumentList` carry caller values. The rewrite follows the syntax tree, so a literal `$using:` in
  a single-quoted string is untouched.
- Both sides adopt each other's working directory, on the file system only.
- `$global:PwLastResult` holds each call's metadata in the caller; `pw -Verbose` prints it.
- A type constraint persists: after `[xml]$x = ...`, a later `$x = 'text'` in any call fails.

The same-name warning does not see `Set-Variable`, `param()` names, or assignments inside functions. It is given
once per pair and lane. `$PwWas` keeps the first value lost, as a reference, until `$PwWas.Clear()`.

## Session lifecycle

Requests are routed by `CLAUDE_CODE_SESSION_ID`, so a call reaches only its own session's worker. Each one also
names the live `CLAUDE_PID`, which the worker watches: it exits when that process does, so state does not survive
a Claude restart, `--resume` included.

| Event | What happens |
|---|---|
| SessionStart after startup or resume | No worker is started until first use |
| SessionStart after compact | The worker is discarded and one line says so: the conversation no longer explains what the runspace held |
| SessionEnd, `/clear` included | The worker stops, by force if it does not answer |

Every SessionStart also sweeps: a worker is stopped when its pipe or its Claude process is gone, or when it
belongs to another session under the same Claude process and is idle. Subagents carry their parent's session id
and share its worker. Agent-team teammates were not tested.

The hooks start nothing, so a session that never calls `pw` runs no worker. Without them the worker still starts
on first use and still ends with its Claude process or after 120 idle minutes. Only running and collecting calls
restart the idle clock.

Processes a call started die with the worker. They are found by parent pid, so one started outside the worker's
process tree survives, and a worker killed by hand leaves them running.

One process serves one session. Several sessions in one process, a runspace each, would share environment
variables, loaded assemblies, the .NET current directory and statics. A process each cost about 92 MB of working
set, 39 MB private.

## Lanes

The main runspace holds the session's state. A call arriving while it is busy runs on a side runspace, up to 4,
seeded with main's variables and non-module functions; the reply says so. A sixth concurrent call is refused with
`BUSY`.

- Assignments on a side lane stay there. A change made inside a shared object is seen by both.
- Modules load fresh on a side lane. Sharing a module object between two runspaces that ran at once broke both,
  seen with ExchangeOnlineManagement. Whether a sign-in reaches a side lane depends on where the module keeps it;
  an Exchange Online one did. Use `-Lane Main` when unsure.
- `$Error`, and variables holding a scriptblock or a module, are not copied.
- A side lane is reset before each call; modules it imported stay loaded.

`pw -Background { ... }` returns the call id at once. A result is held until a client has received it, at most 50
of them. `pw -Stop -Id n` stops a call; a side-lane call that ignores it for 15 s is abandoned with its runspace.

`pw` never stops a call on timeout: that can cut an operation between its steps, and a retry then meets a
half-finished one.

## Limits

- Live .NET objects do not cross the process boundary. Keep them in the worker and send it more code.
- The worker has no console. `Read-Host`, GUI sign-ins and native handles may not behave as in a terminal.
- The pipe's access rule is set but was not read back to confirm it.
- macOS is untested. Its socket path is likely over the system's length limit.

## Figures

Measured on one Windows 10 PC with PowerShell 7.6:

| What | Time |
|---|---|
| Warm call, median of 100 | about 20 ms |
| Side call while main is busy | 100 ms |
| New worker answering after `Start-Worker` | 1.1-1.2 s |
| `Stop-Worker` with a child process | 1.4-2.3 s |
| 2,000 new objects as a table | about 245 ms |

## Known problems

- **A main-lane call in a native wait cannot be stopped.** `Restart-Worker` ends it and loses the state. Seen with
  `pw { Connect-ExchangeOnline }`, which showed no sign-in window; `-DisableWAM` opened the browser and worked.
- **`pw -Stop` had not returned within 120 s** on a loop throwing a non-terminating error at full speed. Whether it
  took effect later is unknown.
- **A command that ends in a fresh process ran past 20 minutes in the worker**, once. The cause was not found.

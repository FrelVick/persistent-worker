# persistent-worker

[![ci](https://github.com/FrelVick/persistent-worker/actions/workflows/ci.yml/badge.svg)](https://github.com/FrelVick/persistent-worker/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/FrelVick/persistent-worker)](https://github.com/FrelVick/persistent-worker/releases)
[![licence](https://img.shields.io/badge/licence-MIT-blue)](LICENSE)

A Claude Code plugin that gives each session one long-lived PowerShell worker.

Every PowerShell tool call Claude Code makes is a fresh `pwsh` process, so a sign-in, a parsed file or a
lookup table built in one call is gone in the next, and gets rebuilt and often re-printed. Claude runs
code in the worker with `pw { ... }` instead, and everything the runspace holds survives between calls:

```powershell
pw { $Rows = Import-Csv big.csv }                       # parse once
pw { $Rows | Where-Object Status -eq Failed | Select-Object Id, Name -First 20 }   # query later
```

## Requirements

- PowerShell 7.2+ (`pwsh` on PATH), on Windows or Linux. macOS is untested.
- Claude Code with the PowerShell tool, or any shell that can run `pwsh -Command`.

## Install

1. In Claude Code:
   ```
   /plugin marketplace add FrelVick/persistent-worker
   /plugin install persistent-worker@persistent-worker
   ```
   This adds the hooks and the skill.
2. Once, so `pw` resolves in every tool call, run the plugin's `install.ps1`. The installed copy is in
   `~/.claude/plugins/cache/persistent-worker/persistent-worker/<version>/`:
   ```powershell
   pwsh -File <that folder>/install.ps1
   ```
   A plugin cannot do this step itself. After an update the hook points the file at the new version.
3. Restart Claude Code. Check: ask Claude to run `pw { 1 }`; it prints `1`.

## What it runs and writes

| Part | What it does |
|---|---|
| `install.ps1` (you run it) | Writes one file, `<first PSModulePath folder>/PSWorker/PSWorker.psd1`, pointing at the plugin's module. No profile, registry or PATH change. |
| SessionStart hook | If you ran `install.ps1`, points that file at the current plugin version. After `/clear` or `/compact`, stops this session's worker and tells Claude so. Stops workers whose Claude process is gone, and idle ones of other sessions under the same Claude process. Starts nothing. |
| SessionEnd hook | Stops this session's worker and the processes its calls started. |
| `pw { ... }` | Starts the worker on first use: a hidden `pwsh` process running `module/PSWorker/Worker.ps1`, as you, not elevated. |
| Skill `using-a-persistent-powershell-worker` | Tells Claude when to use `pw` and how to keep outputs small. |

How the worker behaves:

- It talks over a local named pipe, `\\.\pipe\ClaudePSWorker-<session id>`, created with an access rule for
  the current user only (on Linux a Unix socket with owner-only access). It opens no network port.
- It runs whatever Claude sends it, with your rights, like Claude's own PowerShell tool. It is not a
  sandbox. If you rely on a permission rule, test it with the command inside `pw { ... }`: it was written for
  the command alone.
- It loads your `$PROFILE.CurrentUserAllHosts` if that file exists (`-NoWorkerProfile` skips it).
- It keeps the last 200 calls' **code**, not their output, in memory, readable with `Get-WorkerHistory`.
  Pass secrets with `$using:x` or `-ArgumentList`, whose values are not kept, never as literals in the code.
- It exits when its Claude Code process exits, on SessionEnd, or after 120 idle minutes, and kills the
  processes its calls started, unless something started them outside its process tree.
- It keeps one small state file while it runs, `module/PSWorker/run/<session id>.json`: its process id,
  start time and parent. On Linux it also leaves `pwsh-worker-<session id>.out`, `.err` and `.lock` in the
  temp folder.

## Commands

| Command | Effect |
|---|---|
| `pw { … }` / `Invoke-Worker` | Run in this session's worker, starting it if absent. `-ArgumentList`, `$using:x`, `-TimeoutSec`, `-Background`, `-Lane Main\|Side`, `-AsJson` |
| `pw -Collect -Id n` / `pw -Stop -Id n` | Wait for, or stop, a background or still-running call |
| `Get-Worker` | Worker pid, start time, running and unclaimed calls. `-All` lists every worker |
| `Get-WorkerHistory` | The calls this worker ran: id, duration, outcome, code |
| `Start-Worker` / `Stop-Worker` / `Restart-Worker` | Reconnect or start / stop / replace (state is lost) |
| `Clear-Worker` | Stop workers whose session is gone; `-All` stops every worker |

`Get-Help Invoke-Worker` documents every parameter.

## What a reply tells Claude

Native commands behave as in a plain tool call: stderr is text, not an error, and `$LASTEXITCODE` is that of
the last native command. An error names the line of the caller's code, comes with the output written
before it, and is printed once with a count when it repeats. A wrong parameter is followed by the ones the
command takes.

Mistakes PowerShell passes over in silence come back as warnings:

| Warning | When |
|---|---|
| `$t and $T are one variable` | A call assigned over a variable that already held a value, under another casing. `$PwWas['T']` still holds the lost value |
| `the result is $null` | Everything the call returned is `$null`, as a misspelt property gives |
| `columns not shown` | Later rows have columns the first row lacks |

## Worth knowing

- **Long calls are not killed.** After `-TimeoutSec` (default 100 s, under Claude Code's 120 s tool limit)
  `pw` returns `STILL RUNNING` with the call id, and the command carries on. Meanwhile other calls run on a
  side runspace (up to 4) seeded with the main one's variables and functions; their own assignments stay
  there.
- **The working directory follows** between the caller and the worker.
- **Output is text.** Live objects stay in the worker; what comes back is formatted text, or JSON with
  `-AsJson`, cut at 100,000 characters, formatting at most 2,000 objects.
- **No console**: `Read-Host`, `Get-Credential` and sign-ins that need a parent window may hang. Prefer
  browser or device-code sign-in; `Restart-Worker` ends a stuck call.
- On Linux the worker inherits the caller's environment. On Windows it starts with a clean one, PATH included.

How it works, its limits, measured figures and known problems: [docs/design.md](docs/design.md).

## Remove

```powershell
pwsh -File <plugin folder>/install.ps1 -Uninstall     # removes only the file install.ps1 wrote
```
then `/plugin uninstall persistent-worker@persistent-worker` and `/plugin marketplace remove persistent-worker`.
A running worker ends with its session; `Clear-Worker -All` ends every worker at once.

## Contributing

`./check.ps1` runs every check CI runs. The rules, and what enforces each, are in [AGENTS.md](AGENTS.md).
Security reports: [SECURITY.md](SECURITY.md).

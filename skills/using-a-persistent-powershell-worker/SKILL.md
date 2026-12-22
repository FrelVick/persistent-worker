---
name: using-a-persistent-powershell-worker
description: Use when running PowerShell tool calls that would rebuild state an earlier call had - a sign-in, an API token or client, a parsed file, a lookup table, an imported module - or when about to parse or list something large. Run them in pw { ... }, one persistent runspace per session, and print only the columns needed.
---

# Using a persistent PowerShell worker

## Overview

Each PowerShell tool call is a fresh process: everything the last call built is gone, so the next
call signs in again, re-parses the file, and often re-prints it. `pw { ... }` sends the scriptblock
to one long-lived worker per Claude Code session instead. Variables, functions, modules, sign-ins and
the working directory survive between calls. Fewer rebuilds and smaller outputs mean fewer tokens.

## When to Use

- A second call needs what a first call built: an auth header, a connected client, a resolved id, a
  parsed JSON/CSV/log, a module that takes seconds to import.
- Large data: parse once into a variable, then query it in later calls.
- Long commands: `pw` returns `STILL RUNNING` after 100 s without stopping them.

**Don't use for:** a single self-contained command with small output - a plain call is as cheap.
Interactive prompts (`Read-Host`, `Get-Credential`): the worker has no console.

## Procedure

1. **Check it is available:** `pw { 1 }` prints `1`. If `pw` is not found, the user has not run the
   plugin's `install.ps1`; tell them, and run plain calls meanwhile.
2. **Build state once, under distinctive names.** `pw { $GraphToken = Get-Token ... }`. Variable names
   are case-insensitive and persist: a later `$g = ...` in a loop overwrites a cached `$G`. Done when
   the next call reads it back: `pw { $GraphToken.Length }`.
3. **Query, projecting columns.** `pw { $Rows | Where-Object Status -eq 'Failed' | Select-Object Id, Name -First 20 }`.
   Objects can carry dozens of properties; never print them whole. Output over 100,000 characters is
   cut.
4. **Pass caller values** with `$using:x` or `-ArgumentList`, not by pasting secrets into the code:
   call text is kept in `Get-WorkerHistory`, values passed these ways are not.
5. **Long calls.** On `STILL RUNNING ... call N`, the call keeps running; other `pw` calls run on a side
   lane meanwhile. `pw -Collect -Id N -TimeoutSec 500` waits for it; `pw -Stop -Id N` stops it.
   `pw -Background { ... }` starts one and returns at once.
6. **After `/clear` or `/compact`** the worker is reset (the conversation no longer explains what it
   held). Rebuild only the state still needed.

## Common Pitfalls

1. **A short scratch name shadowing cached state** (`$p` vs `$P`). Fix: descriptive names for state.
2. **Assigning on a side lane and expecting it on main.** A call that ran while another was busy warns
   "ran on side lane"; its assignments stay there. Fix: `-Lane Main`, or re-run once main is idle.
3. **A typed variable** (`[xml]$x = ...`) keeps its type in later calls; `$x = 'text'` then fails.
4. **Native waits that never return** (a sign-in waiting for a window the worker cannot show): use a
   browser/device-code sign-in option, or `Restart-Worker` (loses state).

## Commands

`pw`/`Invoke-Worker`, `Get-Worker`, `Get-WorkerHistory`, `Start-Worker`, `Stop-Worker`,
`Restart-Worker`, `Clear-Worker`. `Get-Help Invoke-Worker` documents every parameter.

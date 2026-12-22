# Changelog

## 1.3.0 - 2026-12-22

First public release.

- One persistent PowerShell worker per Claude Code session: `pw { ... }`, background calls, side lanes, history.
- Replies that carry partial output, line numbers and exit codes, and warn about silent mistakes: variables that
  differ only in case, a `$null` result, hidden columns.
- SessionStart and SessionEnd hooks, a skill, and an installer that makes `pw` resolve under `-NoProfile`.
- Windows and Linux. On Windows the worker writes nothing to disk.

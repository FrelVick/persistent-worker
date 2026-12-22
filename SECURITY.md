# Security

Report a vulnerability privately through
[GitHub's report form](https://github.com/FrelVick/persistent-worker/security/advisories/new), not in a public
issue. Fixes go into the latest version only.

## What to expect of the worker

- It runs the code it is sent with your rights. It is not a sandbox and not a security boundary.
- Its pipe is created for the current user only and it opens no network port. Another process running as
  you can reach it, as it can reach anything else of yours.
- Call text is kept in memory for `Get-WorkerHistory`; values passed with `$using:` or `-ArgumentList` are not.

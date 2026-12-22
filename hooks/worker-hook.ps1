<#
  SessionStart / SessionEnd hook of the persistent-worker plugin.
  start: if install.ps1 was run once, re-point the autoload manifest at this plugin copy (it moves
         on every plugin update); then discard this session's worker after /clear or /compact and
         stop orphaned workers. Starts nothing.
  end:   stop this session's worker and the processes its calls started.
  Never fails a session start or end.
#>
param([Parameter(Mandatory)][ValidateSet('start', 'end')][string]$Event)

try {
    Import-Module (Join-Path $PSScriptRoot '..\module\PSWorker\PSWorker.psd1') -Force
    if ($Event -eq 'start') { & (Join-Path $PSScriptRoot '..\install.ps1') -Refresh }
    Invoke-WorkerHook -Event $Event   # reads the hook payload (session id, source) from stdin
} catch { }
exit 0

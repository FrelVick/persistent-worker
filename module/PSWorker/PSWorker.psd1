@{
    RootModule        = 'PSWorker.psm1'
    ModuleVersion     = '1.3.0'
    GUID              = 'b7c4e1a2-5d38-4f96-9a10-2e6c8b4d7f31'
    Author            = 'Viktor Frelikh'
    Description       = 'Persistent PowerShell runspace per Claude Code session, addressed over a local named pipe.'
    PowerShellVersion = '7.2'

    # Listed so PowerShell can autoload the module by command name with no Import-Module.
    FunctionsToExport = @('Invoke-Worker', 'Get-Worker', 'Get-WorkerHistory', 'Start-Worker',
        'Stop-Worker', 'Restart-Worker', 'Clear-Worker', 'Invoke-WorkerHook')
    AliasesToExport   = @('pw')
    CmdletsToExport   = @()
    VariablesToExport = @()
    PrivateData       = @{ PSData = @{
        LicenseUri = 'https://github.com/FrelVick/persistent-worker/blob/main/LICENSE'
        ProjectUri = 'https://github.com/FrelVick/persistent-worker'
    } }
}

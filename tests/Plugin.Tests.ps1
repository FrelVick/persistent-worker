# Tests what a user installs: install.ps1 and the hooks, on copies of the plugin in the temp folder,
# with a module folder of their own. Nothing in the user's module path is touched. Run through
# ./check.ps1.

$repo = Resolve-Path (Join-Path $PSScriptRoot '..') | ForEach-Object Path
$temp = Join-Path ([System.IO.Path]::GetTempPath()) "persistent-worker-plugin-$PID"
$modules = Join-Path $temp 'modules'
$manifest = Join-Path $modules 'PSWorker/PSWorker.psd1'
$id = "plugin-$PID"
$null = New-Item -ItemType Directory $modules -Force
# two versions of the plugin side by side, as in Claude Code's plugin cache
foreach ($v in 'old', 'new') {
    $null = New-Item -ItemType Directory (Join-Path $temp $v)
    foreach ($part in 'module', 'hooks', 'install.ps1') { Copy-Item (Join-Path $repo $part) (Join-Path $temp $v) -Recurse }
    $state = Join-Path $temp "$v/module/PSWorker/run"
    if (Test-Path $state) { Remove-Item $state -Recurse -Force }
}
$keepPath = $env:PSModulePath; $keepId = $env:CLAUDE_CODE_SESSION_ID
$env:PSModulePath = $modules + [System.IO.Path]::PathSeparator + $env:PSModulePath
$env:CLAUDE_CODE_SESSION_ID = $id

function Invoke-Pwsh([string]$Code) { (pwsh -NoProfile -NonInteractive -Command $Code 2>&1 | Out-String).Trim() }
function Install-Copy([string]$Version, [string[]]$With) { (pwsh -NoProfile -File (Join-Path $temp "$Version/install.ps1") @With 2>&1 | Out-String).Trim() }
function Invoke-Hook([string]$Version, [string]$Event, [string]$Payload) {
    ($Payload | pwsh -NoProfile -NonInteractive -File (Join-Path $temp "$Version/hooks/worker-hook.ps1") $Event 2>&1 | Out-String).Trim()
}
function Get-Payload([string]$Source) { @{ session_id = $id; source = $Source } | ConvertTo-Json -Compress }

try {
    Describe 'install.ps1' {
        It 'does not install on -Refresh' {
            Install-Copy old '-Refresh' | Should Be ''
            Test-Path $manifest | Should Be $false
        }
        It 'makes pw resolve in a fresh pwsh -NoProfile' {
            Install-Copy old | Should Match 'installed'
            Get-Content $manifest -Raw | Should Match 'old'
            Invoke-Pwsh 'pw { $Kept = 41; $Kept }' | Should Be '41'
        }
        It 'keeps state between processes' {
            Invoke-Pwsh 'pw { $Kept + 1 }' | Should Be '42'
        }
        It 'leaves a manifest it did not write alone' {
            $keep = Get-Content $manifest -Raw
            Set-Content $manifest '@{ ModuleVersion = "0.1" }'
            Install-Copy old | Should Match 'was not written by this script'
            Install-Copy old '-Uninstall' | Should Match 'left .* alone'
            Get-Content $manifest -Raw | Should Match '0\.1'
            Set-Content $manifest $keep -NoNewline
        }
    }

    Describe 'hooks' {
        It 'keeps the worker on startup and follows a plugin update' {
            Invoke-Hook new start (Get-Payload startup) | Should Be ''
            Get-Content $manifest -Raw | Should Match 'new'
            # the new copy of the module reaches the worker the old one started
            Invoke-Pwsh 'pw { $Kept + 1 }' | Should Be '42'
        }
        It 'resets the worker after a compact and says so' {
            Invoke-Hook new start (Get-Payload compact) | Should Match 'worker reset on compact'
            Invoke-Pwsh 'pw { "[$Kept]" }' | Should Be '[]'
        }
        It 'stops the worker at the end of the session' {
            Invoke-Pwsh 'Get-Worker | Out-String' | Should Not Match 'no worker'
            Invoke-Hook new end (Get-Payload other) | Should Be ''
            Invoke-Pwsh 'Get-Worker' | Should Be 'no worker for this session'
        }
        It 'never fails a session over a bad payload' {
            $null = Invoke-Hook new start 'not json'
            $LASTEXITCODE | Should Be 0
        }
    }

    Describe 'uninstall' {
        It 'removes the file it wrote' {
            Install-Copy new '-Uninstall' | Should Match 'removed'
            Test-Path (Split-Path $manifest) | Should Be $false
        }
    }
}
finally {
    foreach ($v in 'old', 'new') {
        $null = pwsh -NoProfile -Command "Import-Module '$temp/$v/module/PSWorker/PSWorker.psd1'; Stop-Worker -SessionId '$id'"
    }
    $env:PSModulePath = $keepPath; $env:CLAUDE_CODE_SESSION_ID = $keepId
    Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue
}

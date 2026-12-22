# Proves each check in check.ps1 can fail: a copy of the repo gets one planted mistake, and the
# check must name it. A check no mistake can fail is not evidence. Run through ./check.ps1.

$repo = Resolve-Path (Join-Path $PSScriptRoot '..') | ForEach-Object Path
$copy = Join-Path ([System.IO.Path]::GetTempPath()) "persistent-worker-check-$PID"

function Reset-Copy {
    if (Test-Path $copy) { Remove-Item $copy -Recurse -Force }
    $null = New-Item -ItemType Directory $copy
    foreach ($f in git -C $repo ls-files --cached --others --exclude-standard) {
        if (-not (Test-Path (Join-Path $repo $f))) { continue }   # deleted, not yet committed
        $to = Join-Path $copy $f
        $null = New-Item -ItemType Directory -Force (Split-Path $to)
        Copy-Item (Join-Path $repo $f) $to
    }
    git -C $copy init --quiet
}
function Invoke-Check([string]$Name, [scriptblock]$Mistake) {
    Reset-Copy
    if ($Mistake) { & $Mistake }
    $out = pwsh -NoProfile -NonInteractive -File (Join-Path $copy 'check.ps1') -Only $Name 2>&1 | Out-String
    [pscustomobject]@{ Exit = $LASTEXITCODE; Text = $out }
}
function Edit-Copy([string]$File, [string]$From, [string]$To) {
    $path = Join-Path $copy $File
    $text = [System.IO.File]::ReadAllText($path)
    if (-not $text.Contains($From)) { throw "nothing to plant in ${File}: '$From' is not there" }
    [System.IO.File]::WriteAllText($path, $text.Replace($From, $To))
}
function Add-ToCopy([string]$File, [string]$Text) { [System.IO.File]::AppendAllText((Join-Path $copy $File), "`n$Text`n") }
function Publish-Copy {
    git -C $copy add -A
    git -C $copy -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit --quiet -m one
    git -C $copy tag "persistent-worker--v$((Get-Content (Join-Path $copy '.claude-plugin/plugin.json') -Raw | ConvertFrom-Json).version)"
}

try {
    Describe 'check.ps1' {
        It 'passes on the repo as it is' {
            $r = Invoke-Check 'syntax,version,released,exports,docs,links,skill,private'
            $r.Text | Should Match '8 checks: 0 failed, 0 not run'
            $r.Exit | Should Be 0
        }
        It 'fails on a script that does not parse' {
            $r = Invoke-Check syntax { Add-ToCopy 'install.ps1' 'if (' }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'install\.ps1:\d+'
        }
        It 'fails when the versions disagree' {
            $r = Invoke-Check version { Edit-Copy 'module/PSWorker/PSWorker.psd1' 'ModuleVersion     = ''' 'ModuleVersion     = ''9' }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'PSWorker\.psd1 says 9'
        }
        It 'fails when the changelog lacks the version' {
            $r = Invoke-Check version { Edit-Copy 'CHANGELOG.md' '## ' '### ' }
            $r.Exit | Should Be 1
        }
        It 'fails when a released file changed under the same version, not when a doc did' {
            $r = Invoke-Check released { Publish-Copy; Add-ToCopy 'README.md' 'x' }
            $r.Exit | Should Be 0
            $r = Invoke-Check released { Publish-Copy; Add-ToCopy 'install.ps1' '# x' }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'install\.ps1'
            $r = Invoke-Check released { Publish-Copy; Add-ToCopy 'hooks/new.ps1' '# x' }
            $r.Exit | Should Be 1
        }
        It 'fails when the manifest and the module export different commands' {
            $r = Invoke-Check exports { Edit-Copy 'module/PSWorker/PSWorker.psd1' "'Get-WorkerHistory', " '' }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'Get-WorkerHistory'
        }
        It 'fails on a command or switch the docs invent' {
            $r = Invoke-Check docs { Add-ToCopy 'README.md' ('Run `Reset-' + 'Worker` or `pw -Colect -Id 3`.') }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'Reset-Worker'
            $r.Text | Should Match 'pw -Colect'
        }
        It 'fails on a dead link' {
            $r = Invoke-Check links { Add-ToCopy 'README.md' '[x](docs/none.md)' }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'docs/none\.md'
        }
        It 'fails when a skill is not named after its folder' {
            $r = Invoke-Check skill { Edit-Copy 'skills/using-a-persistent-powershell-worker/SKILL.md' 'name: using-a' 'name: a' }
            $r.Exit | Should Be 1
        }
        It 'fails on a home folder and on a token' {
            $r = Invoke-Check private { Add-ToCopy 'README.md' ('C:\Use' + "rs\someone\x`ngh" + 'p_' + ('a' * 36)) }
            $r.Exit | Should Be 1
            $r.Text | Should Match 'a home folder'
            $r.Text | Should Match 'a token'
        }
        It 'refuses an unknown check name' {
            (Invoke-Check nosuch).Exit | Should Be 1
        }
        It 'reports a missing tool as not run, and fails on it under -Strict' {
            Reset-Copy
            $pwsh = (Get-Process -Id $PID).Path; $path = $env:PATH
            try {
                $env:PATH = Split-Path (Get-Command git).Source   # no claude here
                if (Get-Command claude -ErrorAction SilentlyContinue) { throw 'claude sits beside git; this test cannot hide it' }
                $out = & $pwsh -NoProfile -File (Join-Path $copy 'check.ps1') -Only manifests | Out-String
                $LASTEXITCODE | Should Be 0
                $out | Should Match 'NOT RUN  manifests'
                $null = & $pwsh -NoProfile -File (Join-Path $copy 'check.ps1') -Only manifests -Strict
                $LASTEXITCODE | Should Be 1
            } finally { $env:PATH = $path }
        }
    }
}
finally { if (Test-Path $copy) { Remove-Item $copy -Recurse -Force } }

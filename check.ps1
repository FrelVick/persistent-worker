<#
.SYNOPSIS
  The one check command. CI runs exactly this; run it before every commit.

.DESCRIPTION
  Each check ends as PASS, FAIL or NOT RUN. A check whose tool is missing is NOT RUN, never PASS.
  Exit 0 only without a FAIL; with -Strict (CI) a NOT RUN fails too.

  Parameters
    -Only    names of the checks to run; the others are left out of the report.
    -Strict  a check that could not run fails the command.

.EXAMPLE
  ./check.ps1
.EXAMPLE
  ./check.ps1 -Only version, links
#>
[CmdletBinding()]
param([string[]]$Only, [switch]$Strict)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$module = Join-Path $root 'module/PSWorker'
# what a user's installed copy runs or reads; a change here needs a new version
$shipped = 'module', 'hooks', 'skills', 'install.ps1', '.claude-plugin'

class NotRun : System.Exception { NotRun([string]$Why) : base($Why) { } }

function Get-RepoFile([string]$Pattern = '.') {
    # tracked files and new ones, never ignored ones
    git -C $root ls-files --cached --others --exclude-standard | Where-Object { $_ -match $Pattern -and (Test-Path -LiteralPath (Join-Path $root $_)) }
    if ($LASTEXITCODE) { throw 'git ls-files failed' }
}
function Read-RepoFile([string]$Path) { [System.IO.File]::ReadAllText((Join-Path $root $Path)) }
function Get-Changelog {
    foreach ($m in [regex]::Matches((Read-RepoFile 'CHANGELOG.md'), '(?ms)^## (\d+\.\d+\.\d+)[^\n]*\n(.*?)(?=^## |\z)')) {
        [pscustomobject]@{ Version = $m.Groups[1].Value; Notes = $m.Groups[2].Value.Trim() }
    }
}

# Each check returns one string per problem. No string is a pass.
$checks = [ordered]@{
    syntax = {
        foreach ($f in Get-RepoFile '\.(ps1|psm1|psd1)$') {
            $errors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $f), [ref]$null, [ref]$errors)
            foreach ($e in $errors) { "${f}:$($e.Extent.StartLineNumber) $($e.Message)" }
        }
    }
    analyzer = {
        if (-not (Get-Module PSScriptAnalyzer -ListAvailable)) { throw [NotRun]'PSScriptAnalyzer is not installed' }
        # the tests' scriptblocks run in the worker, and some hold a mistake on purpose
        $notForTests = 'PSUseDeclaredVarsMoreThanAssignments', 'PSReviewUnusedParameter', 'PSAvoidAssignmentToAutomaticVariable'
        foreach ($f in Get-RepoFile '\.(ps1|psm1|psd1)$') {
            Invoke-ScriptAnalyzer -Path (Join-Path $root $f) -Settings (Join-Path $root 'PSScriptAnalyzerSettings.psd1') |
                Where-Object { $f -notlike 'tests/*' -or $_.RuleName -notin $notForTests } |
                ForEach-Object { "${f}:$($_.Line) $($_.RuleName) $($_.Message)" }
        }
    }
    version = {
        $plugin = (Read-RepoFile '.claude-plugin/plugin.json' | ConvertFrom-Json).version
        $manifest = (Import-PowerShellDataFile (Join-Path $module 'PSWorker.psd1')).ModuleVersion
        $log = @(Get-Changelog)[0]
        if ($manifest -ne $plugin) { "PSWorker.psd1 says $manifest, plugin.json $plugin" }
        if ($log.Version -ne $plugin) { "the first CHANGELOG entry is $($log.Version), plugin.json says $plugin" }
        elseif (-not $log.Notes) { "the CHANGELOG entry $plugin is empty" }
    }
    released = {
        # Claude Code offers an update only when the version changes
        $plugin = (Read-RepoFile '.claude-plugin/plugin.json' | ConvertFrom-Json).version
        $tag = "persistent-worker--v$plugin"
        if (-not (git -C $root tag --list $tag)) { return }
        $changed = @(git -C $root diff --name-only $tag -- $shipped)
        if ($LASTEXITCODE) { throw "git diff against $tag failed" }
        $changed += @(git -C $root ls-files --others --exclude-standard -- $shipped)
        if ($changed) { "$plugin is released, yet these changed without a new version: $($changed -join ', ')" }
    }
    exports = {
        $data = Import-PowerShellDataFile (Join-Path $module 'PSWorker.psd1')
        $m = Import-Module (Join-Path $module 'PSWorker.psm1') -PassThru -Force -DisableNameChecking
        try {
            Compare-Object @($data.FunctionsToExport) @($m.ExportedFunctions.Keys) | ForEach-Object { "function $($_.InputObject) is exported in only one of psd1 and psm1" }
            Compare-Object @($data.AliasesToExport) @($m.ExportedAliases.Keys) | ForEach-Object { "alias $($_.InputObject) is exported in only one of psd1 and psm1" }
            foreach ($name in $data.FunctionsToExport) {
                $command = $m.ExportedFunctions[$name]
                if (-not $command) { continue }
                $help = Get-Help $name
                if (-not $help.description) { "$name has no help description" }
                if (-not $help.examples) { "$name has no help example" }
            }
        } finally { Remove-Module $m -Force }
    }
    docs = {
        # commands and pw switches the docs name must exist
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $module 'PSWorker.psm1'), [ref]$null, [ref]$errors)
        $invoke = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Worker' }, $true)
        $switches = @($invoke.Body.ParamBlock.Parameters.Name.VariablePath.UserPath) + 'Verbose'
        $commands = (Import-PowerShellDataFile (Join-Path $module 'PSWorker.psd1')).FunctionsToExport
        foreach ($f in Get-RepoFile '\.md$') {
            $text = Read-RepoFile $f
            foreach ($name in [regex]::Matches($text, '\b[A-Z][a-z]+-Worker[A-Za-z]*').Value | Sort-Object -Unique) {
                if ($name -cnotin $commands) { "$f names $name, which the module does not export" }
            }
            foreach ($call in [regex]::Matches($text, '\bpw((?: +-[A-Za-z]+(?: +(?!-)[\w$:]+)?)+)')) {
                foreach ($s in [regex]::Matches($call.Groups[1].Value, ' -([A-Za-z]+)')) {
                    if ($s.Groups[1].Value -notin $switches) { "$f uses pw -$($s.Groups[1].Value), which does not exist" }
                }
            }
        }
    }
    links = {
        foreach ($f in Get-RepoFile '\.md$') {
            foreach ($m in [regex]::Matches((Read-RepoFile $f), '\]\((?!https?:|mailto:|#)([^)#\s]+)')) {
                $target = Join-Path (Split-Path (Join-Path $root $f)) $m.Groups[1].Value
                if (-not (Test-Path -LiteralPath $target)) { "$f links to $($m.Groups[1].Value), which is missing" }
            }
        }
    }
    skill = {
        foreach ($f in Get-RepoFile '^skills/.+/SKILL\.md$') {
            $head = [regex]::Match((Read-RepoFile $f), '\A---\r?\n(.*?)\r?\n---', 'Singleline').Groups[1].Value
            $name = [regex]::Match($head, '(?m)^name: *(\S+)').Groups[1].Value
            $folder = Split-Path (Split-Path $f) -Leaf
            if ($name -ne $folder) { "$f is named '$name' in a folder named '$folder'" }
            $description = [regex]::Match($head, '(?m)^description: *(.+?)\r?$').Groups[1].Value
            if (-not $description) { "$f has no description" }
            elseif ($description.Length -gt 1024) { "$f has a description of $($description.Length) characters; the limit is 1024" }
        }
    }
    private = {
        # a home folder or a secret pasted in with an example
        $patterns = [ordered]@{
            'a home folder' = '(?i)([A-Z]:[\\/]Users[\\/]|/home/|/Users/)(?!runner|you\b|<)\w+'
            'a token'       = '\b(gh[pousr]_\w{30,}|github_pat_\w{30,}|sk-ant-[\w-]{20,}|AKIA[0-9A-Z]{16})'
            'a private key' = '-----BEGIN [A-Z ]*PRIVATE KEY'
        }
        foreach ($f in Get-RepoFile | Where-Object { $_ -notmatch '\.png$' }) {
            $text = Read-RepoFile $f
            foreach ($p in $patterns.GetEnumerator()) {
                foreach ($m in [regex]::Matches($text, $p.Value)) { "${f}:$(($text.Substring(0, $m.Index) -split "`n").Count) holds $($p.Key)" }
            }
        }
    }
    manifests = {
        if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { throw [NotRun]'the claude command is not installed' }
        # covers the marketplace manifest and the plugin in the same folder
        $out = claude plugin validate $root --strict 2>&1 | Out-String
        if ($LASTEXITCODE) { $out.Trim() }
    }
    tests = {
        $pester = Get-Module Pester -ListAvailable | Where-Object { $_.Version -lt [version]'5.0' } | Sort-Object Version -Descending | Select-Object -First 1
        if (-not $pester) { throw [NotRun]'Pester 3.4 to 4 is not installed (5 has another syntax)' }
        # Side by side, each in a process of its own: the files share no worker and no folder, and the
        # module under test must not stay loaded here.
        $runs = Get-RepoFile '^tests/.+\.Tests\.ps1$' | ForEach-Object -ThrottleLimit 4 -Parallel {
            $pesterPath = ($using:pester).Path -replace "'", "''"
            $file = (Join-Path $using:root $_) -replace "'", "''"
            $code = "Import-Module '$pesterPath'; `$r = Invoke-Pester '$file' -PassThru; if (`$r.FailedCount -or -not `$r.PassedCount) { exit 1 }"
            $out = pwsh -NoProfile -NonInteractive -Command $code 2>&1 | Out-String
            [pscustomobject]@{ File = $_; Out = $out.Trim(); Exit = $LASTEXITCODE }
        }
        if (-not $runs) { 'no test files found' }
        foreach ($run in $runs) {
            Write-Host $run.Out
            if ($run.Exit) { "$($run.File) failed" }
        }
    }
}

# -File passes "a,b" as one string
$Only = @($Only -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($unknown = $Only | Where-Object { $_ -notin $checks.Keys }) { throw "no such check: $($unknown -join ', '). Checks: $($checks.Keys -join ', ')" }

$results = foreach ($name in $checks.Keys) {
    if ($Only -and $name -notin $Only) { continue }
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $state = 'PASS'; $problems = @()
    try {
        $problems = @(& $checks[$name])
        if ($problems) { $state = 'FAIL' }
    } catch {
        $state = if ($_.Exception -is [NotRun]) { 'NOT RUN' } else { 'FAIL' }
        $problems = @("$_")
    }
    Write-Host ('{0,-8} {1,-10} {2,5:n1}s' -f $state, $name, $clock.Elapsed.TotalSeconds)
    foreach ($p in $problems) { Write-Host "           $p" }
    $state
}
$failed = @($results | Where-Object { $_ -eq 'FAIL' }).Count
$notRun = @($results | Where-Object { $_ -eq 'NOT RUN' }).Count
Write-Host "$(@($results).Count) checks: $failed failed, $notRun not run"
if ($failed -or ($Strict -and $notRun)) { exit 1 }
exit 0

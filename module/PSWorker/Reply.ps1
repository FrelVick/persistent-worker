# How a reply reads. Dot-sourced by Worker.ps1. PowerShell passes over some mistakes in silence -
# a cached variable overwritten through another casing, a table that drops columns, a misspelt
# property that reads as $null - and each costs the caller another call to notice. The worker sees
# them, so the reply says so.

# The caller's own line, from the last stack frame that has no file, with the text at the error
# when the error arose on that line itself.
function Get-ErrorPlace($Record, [string]$Code) {
    $frame = [regex]::Matches([string]$Record.ScriptStackTrace, '<No file>: line (\d+)')
    $inv = $Record.InvocationInfo
    $line = if ($frame.Count) { [int]$frame[$frame.Count - 1].Groups[1].Value }
            elseif ($inv -and -not $inv.ScriptName) { $inv.ScriptLineNumber } else { 0 }
    $lines = $Code -split "`r?`n"
    if ($line -lt 1 -or $line -gt $lines.Count) { return '' }
    $src = $lines[$line - 1]
    if ($inv -and -not $inv.ScriptName -and $inv.ScriptLineNumber -eq $line -and
        $inv.OffsetInLine -gt 1 -and $inv.OffsetInLine -le $src.Length) { $src = $src.Substring($inv.OffsetInLine - 1) }
    $src = $src.Trim()
    # 100: a choice - enough to find the statement in a one-line call
    if ($src.Length -gt 100) { $src = $src.Substring(0, 100) + '...' }
    " [line ${line}: $src]"
}

$CommonParameters = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
function Get-ErrorText($Record, [string]$Code) {
    $text = $Record.ToString()
    if ($Record -isnot [System.Management.Automation.ErrorRecord]) { return $text }
    $ex = $Record.Exception
    if ($ex -is [System.Management.Automation.ParameterBindingException] -and
        $Record.FullyQualifiedErrorId -match '^(NamedParameterNotFound|PositionalParameterNotFound|AmbiguousParameter|MissingMandatoryParameter)') {
        $cmd = $ex.CommandInvocation.MyCommand
        $names = @(try { $cmd.Parameters.Keys | Where-Object { $_ -notin $CommonParameters } } catch { })
        if ($names.Count) { $text += " $($cmd.Name) takes: $(@($names | ForEach-Object { "-$_" }) -join ', ')" }
    }
    $text + (Get-ErrorPlace $Record $Code)
}

# A loop repeats one error once per item: say it once, with the count.
function Group-Repeat([string[]]$Lines) {
    $prev = $null; $count = 0
    foreach ($l in @($Lines) + $null) {
        if ($count -and $l -ceq $prev) { $count++; continue }
        if ($count) { if ($count -gt 1) { "$prev (x$count)" } else { $prev } }
        $prev = $l; $count = [int]($null -ne $l)
    }
}

# Out-String prints every object under the first one's columns. Rows that share no column with the
# table before them start their own; columns that only later rows have are named in a warning.
# Only property objects without a format view are looked at: their first row decides for all.
# Runs on the loop thread for every row, so a row with the columns of the one before costs no more
# than reading its property names.
function Format-Result($Results) {
    $any = $false
    foreach ($item in $Results) { if ($null -ne $item) { $any = $true; break } }
    if (-not $any) {
        return @{ text = ''; warnings = @('the result is $null - a misspelt or missing property reads as $null without an error') }
    }
    $warnings = @()
    $groups = [System.Collections.Generic.List[object]]::new()
    $group = [System.Collections.Generic.List[object]]::new()
    $columns = $null; $lastShape = $null
    $hidden = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $Results) {
        if ($null -ne $item -and $item.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
            $shape = ''
            foreach ($p in $item.PSObject.Properties) { $shape += $p.Name + "`n" }
            if ($shape -cne $lastShape) {
                $lastShape = $shape
                # read here, not per row: TypeNames is built per object on first read
                $type = $item.PSObject.TypeNames[0]
                if ($type -like 'Selected.*' -or $type -like '*.PSCustomObject') {
                    $names = @($item.PSObject.Properties.Name)
                    if ($null -eq $columns) { $columns = $names }
                    elseif ($names.Count -and -not @($names | Where-Object { $_ -in $columns }).Count) {
                        $groups.Add($group); $group = [System.Collections.Generic.List[object]]::new(); $columns = $names
                    }
                    # from 5 properties on PowerShell prints a list, which shows every row's own
                    elseif ($columns.Count -lt 5) {
                        foreach ($n in $names) { if ($n -notin $columns -and $n -notin $hidden) { $hidden.Add($n) } }
                    }
                }
            }
        }
        $group.Add($item)
    }
    $groups.Add($group)
    if ($hidden.Count) { $warnings += "columns not shown, because the first row lacks them: $($hidden -join ', ')" }
    $text = @(foreach ($g in $groups) { ($g | Out-String -Width 200).TrimEnd() }) -join "`n"
    @{ text = $text; warnings = $warnings }
}
# Variables this code assigns in the call's own scope, which is where they outlive the call.
# Functions, and scriptblocks run with & or as a job, keep theirs.
function Get-AssignedName([System.Management.Automation.Language.ScriptBlockAst]$Ast) {
    $assigns = $Ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -or
            $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)
    foreach ($a in $assigns) {
        $own = $true
        for ($p = $a.Parent; $p; $p = $p.Parent) {
            if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $own = $false; break }
            if ($p -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and
                $p.Parent -is [System.Management.Automation.Language.CommandAst] -and
                ($p.Parent.InvocationOperator -eq 'Ampersand' -or $p.Parent.GetCommandName() -in 'Start-Job', 'Start-ThreadJob', 'Invoke-Command' -or
                 $p.Parent.CommandElements.Where({ $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Parallel' }))) { $own = $false; break }
        }
        if (-not $own) { continue }
        if ($a -is [System.Management.Automation.Language.ForEachStatementAst]) {
            $targets = @($a.Variable)
            # foreach ($k in $K) leaves the collection holding its own last item
            $read = @($a.Condition.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))
        } else {
            $left = $a.Left; $read = @()
            while ($left -is [System.Management.Automation.Language.AttributedExpressionAst]) { $left = $left.Child }
            $targets = @(if ($left -is [System.Management.Automation.Language.ArrayLiteralAst]) { $left.Elements } else { $left })
        }
        foreach ($v in @($read) + $targets) {
            if ($v -isnot [System.Management.Automation.Language.VariableExpressionAst] -or $v.VariablePath.IsDriveQualified) { continue }
            [pscustomobject]@{ name = $v.VariablePath.UserPath -replace '^(global|script|local):', ''; assigned = $v -in $targets }
        }
    }
}

# Names PowerShell itself defines are nobody's cached state.
[string[]]$builtin = @([powershell]::Create().AddScript('(Get-Variable).Name').Invoke()) + @('Matches', 'LASTEXITCODE', '_', 'null', 'PwWas')
$BuiltinNames = [System.Collections.Generic.HashSet[string]]::new($builtin, [StringComparer]::OrdinalIgnoreCase)

# True when some variable in the code is spelled in another case than elsewhere in it or than the
# lane holds it. Reads tokens only: nearly every call stops here, and walking a long script's
# syntax tree costs far more.
function Test-CaseMix([System.Management.Automation.Language.Token[]]$Tokens, $LaneVariables) {
    $seen = @{}
    $stack = [System.Collections.Generic.Stack[System.Management.Automation.Language.Token]]::new($Tokens)
    while ($stack.Count) {
        $t = $stack.Pop()
        if ($t -is [System.Management.Automation.Language.VariableToken]) {
            $name = $t.Name
            if ($name.Contains(':')) { $name = $name -replace '^(global|script|local):', '' }
            $first = $seen[$name]
            if ($null -eq $first) {
                $seen[$name] = $name
                $held = $LaneVariables.Get($name)
                $first = if ($held) { $held.Name } else { $name }
            }
            if ($first -cne $name -and -not $BuiltinNames.Contains($name)) { return $true }
        }
        elseif ($t -is [System.Management.Automation.Language.StringExpandableToken] -and $t.NestedTokens) {
            foreach ($n in $t.NestedTokens) { $stack.Push($n) }
        }
    }
    $false
}

# A variable keeps the casing it was first given, so an assignment in another casing is most
# likely a new name that PowerShell takes for the old one. Each pair is reported once per lane.
# Runs before the call, so the value about to be lost is still there: it is kept in $PwWas, the
# first one only - a later one may already be the overwritten value.
function Get-NameClash([hashtable]$Lane, [string]$Code) {
    try {
        $tokens = $null; $bad = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Code, [ref]$tokens, [ref]$bad)
        $laneVars = $Lane.rs.SessionStateProxy.PSVariable
        if (-not (Test-CaseMix $tokens $laneVars)) { return }
        if (-not $Lane.clashes) { $Lane.clashes = [System.Collections.Generic.HashSet[string]]::new() }
        $spelled = @{}
        foreach ($v in @(Get-AssignedName $ast)) {
            if ($BuiltinNames.Contains($v.name)) { continue }
            $held = $laneVars.Get($v.name)
            if ($held -and $null -eq $held.Value) { $held = $null }
            if ($spelled.ContainsKey($v.name)) { $first = $spelled[$v.name]; $what = 'they share one value in this call' }
            elseif ($held) { $first = $held.Name; $what = "this call assigned over what `$$first held" }
            else { $first = $v.name }
            if (-not $spelled.ContainsKey($v.name)) { $spelled[$v.name] = $v.name }
            if ($v.assigned -and $first -cne $v.name -and $Lane.clashes.Add("$first/$($v.name)")) {
                $kept = ''
                if ($held) {
                    $was = $laneVars.GetValue('PwWas')
                    if ($was -isnot [hashtable]) { $was = @{}; $Lane.rs.SessionStateProxy.SetVariable('PwWas', $was) }
                    if (-not $was.ContainsKey($held.Name)) {
                        $was[$held.Name] = $held.Value
                        $kept = "; the value from before this call is `$PwWas['$($held.Name)']"
                    }
                }
                "`$$($v.name) and `$$first are one variable (names ignore case): $what$kept"
            }
        }
    } catch { }   # a hint must never cost the call
}

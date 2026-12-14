# Static check: every Az cmdlet call (and splatted Search-AzGraph key) in the scripts must use parameters that really exist
# in the installed Az modules. The mock accepts anything, so this closes that gap.
param([Parameter(ValueFromRemainingArguments)][string[]]$Scripts)
Import-Module Az.Accounts, Az.ResourceGraph, Az.Storage, Az.Resources, Az.Network -ErrorAction Stop
$common = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
$bad = 0
foreach ($f in $Scripts) {
    $t = $null; $e = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$t, [ref]$e)
    $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
    $seen = @{}
    foreach ($c in $calls) {
        $name = $c.GetCommandName(); if (-not $name) { continue }
        if ($name -notmatch '^(Get|New|Remove|Add|Select|Connect|Search)-Az') { continue }
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if (-not $cmd) { "  {0}: line {1}: cmdlet '{2}' does not exist" -f (Split-Path $f -Leaf), $c.Extent.StartLineNumber, $name; $bad++; continue }
        $valid = @($cmd.Parameters.Keys) + @($cmd.Parameters.Values | ForEach-Object { $_.Aliases }) + $common
        foreach ($p in $c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }) {
            $key = "$name -$($p.ParameterName)"
            if ($valid -notcontains $p.ParameterName) { "  {0}: line {1}: {2} has no parameter -{3}" -f (Split-Path $f -Leaf), $p.Extent.StartLineNumber, $name, $p.ParameterName; $bad++ }
            else { $seen[$key] = $true }
        }
    }
    # splatted hashtable for Search-AzGraph
    $sp = (Get-Command Search-AzGraph).Parameters.Keys
    $keys = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true) | ForEach-Object { $_.KeyValuePairs | ForEach-Object { $_.Item1.Extent.Text } }
    foreach ($k in ($keys | Where-Object { $_ -in 'Query','Subscription','First','SkipToken' })) { if ($k -notin $sp) { "  splat key $k not valid for Search-AzGraph"; $bad++ } }
    "{0}: checked {1} distinct cmdlet/parameter uses, {2} command calls" -f (Split-Path $f -Leaf), $seen.Count, $calls.Count
}
"signature problems: $bad"
exit $(if ($bad) { 1 } else { 0 })

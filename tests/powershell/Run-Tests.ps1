# Runs every scenario against the BASELINE (tests/powershell/baseline) and the FIXED scripts (repo root), each in its own pwsh process.
# Usage: pwsh -NoProfile -File Run-Tests.ps1 [-Only M03,M04]     Exit code 1 if any FIXED result is wrong.
param([string[]]$Only, [string]$ResultsFile)
$ErrorActionPreference = 'Continue'
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
. "$PSScriptRoot/Scenarios.ps1"
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("nsptests_" + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $tmp | Out-Null
$rows = @(); $fixedFail = 0
foreach ($s in $S) {
    if ($Only -and $s.Id -notin $Only) { continue }
    $res = @{}
    foreach ($ver in 'orig', 'fixed') {
        if ($s.Only -and $s.Only -ne $ver) { $res[$ver] = @{ Good = $null; Detail = 'n/a (new capability)' }; continue }
        $out = Join-Path $tmp "$($s.Id)-$ver.out"; $world = Join-Path $tmp "$($s.Id)-$ver.json"
        $env:NSP_WORLD_FILE = $world
        $console = & pwsh -NoProfile -File "$PSScriptRoot/Run-One.ps1" -Id $s.Id -Version $ver -OutFile $out 2>&1 | Out-String
        $text = (Test-Path $out) ? (Get-Content $out -Raw) : ''
        $done = (Test-Path "$out.done") ? (Get-Content "$out.done" -Raw) : $null
        $exit = $null; if ($done -match 'exit=(\d+)') { $exit = [int]$Matches[1] }
        $aborted = if ($null -eq $done) { ($console -replace '\x1b\[[0-9;]*m', '' -replace '\s+', ' ').Trim() } else { $null }
        $global:W = Get-Content $world -Raw | ConvertFrom-Json -AsHashtable
        $r = [pscustomobject]@{ Out = ($text + $console); Aborted = $aborted; Exit = $exit }
        try { $res[$ver] = & $s.Check $r } catch { $res[$ver] = @{ Good = $false; Detail = "check error: $($_.Exception.Message)" } }
        if ($aborted) { $res[$ver].Detail += " [SCRIPT ABORTED]" }
    }
    if ($res.fixed.Good -ne $true) { $fixedFail++ }
    $rows += [pscustomobject]@{ Id = $s.Id; Scenario = $s.Title; Original = $(if ($null -eq $res.orig.Good) { 'n/a' } elseif ($res.orig.Good) { 'ok' } else { 'DEFECT' }); OrigDetail = $res.orig.Detail
        Fixed = $(if ($res.fixed.Good) { 'PASS' } else { 'FAIL' }); FixedDetail = $res.fixed.Detail }
}
$rows | ForEach-Object { "{0,-4} {1,-8} {2,-5} {3}`n       original: {4}`n       fixed:    {5}" -f $_.Id, $_.Original, $_.Fixed, $_.Scenario, $_.OrigDetail, $_.FixedDetail }
$od = @($rows | Where-Object Original -eq 'DEFECT').Count; $oo = @($rows | Where-Object Original -eq 'ok').Count
"`nORIGINAL: $oo scenarios correct, $od defective (of $($oo + $od) applicable)"
"FIXED:    $(@($rows | Where-Object Fixed -eq 'PASS').Count) of $($rows.Count) pass"
if ($ResultsFile) { $rows | ConvertTo-Json -Depth 3 | Set-Content $ResultsFile }
Remove-Item $tmp -Recurse -Force
exit $(if ($fixedFail) { 1 } else { 0 })

# 'orig' = tests/powershell/baseline (upstream scripts before the fix), 'fixed' = the scripts in the repo root.
# Runs ONE scenario against ONE script version as a top-level script (no enclosing try/catch), so PowerShell's real
# error semantics apply. State is journaled to $env:NSP_WORLD_FILE by the mock, output goes to $OutFile.
param([Parameter(Mandatory)]$Id, [Parameter(Mandatory)]$Version, [Parameter(Mandatory)]$OutFile)
$ErrorActionPreference = 'Continue'
$RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$ScriptDir = if ($Version -eq 'orig') { Join-Path $PSScriptRoot 'baseline' } else { $RepoRoot }
. "$PSScriptRoot/MockAzure.ps1"
. "$PSScriptRoot/Scenarios.ps1"
$s = $S | Where-Object { $_.Id -eq $Id }
New-World; & $s.Setup
$p = @{}; $base = if ($s.Script -like 'nsp-check*') { $CheckBase } else { $MigrateBase }
foreach ($k in $base.Keys) { if ($Version -eq 'orig' -and $k -in $FixedOnlyParams) { continue }; $p[$k] = $base[$k] }
foreach ($k in $s.Params.Keys) { $p[$k] = $s.Params[$k] }
Save-World
$global:LASTEXITCODE = $null
& "$ScriptDir/$($s.Script)" @p *>&1 | ForEach-Object { [IO.File]::AppendAllText($OutFile, ($_ | Out-String)) }
[IO.File]::WriteAllText("$OutFile.done", "exit=$global:LASTEXITCODE")

<#
.SYNOPSIS
    Read-only check: finds Azure Storage accounts that still need action for the Databricks serverless NSP migration.
    Hardened revision of the community nsp-check.ps1 (same parameters; adds a status per account and exit codes).
.PARAMETER Subscription_Id
    The Azure Subscription ID to scan.
.PARAMETER Storage_Account_Names
    Optional account names to check (array or comma separated). Only accounts that carry a Databricks serverless subnet rule are reported.
.DESCRIPTION
    Status per account:
      NOT_MIGRATED          legacy serverless subnet rule and no NSP association
      UNSAFE_NO_TAG         associated with an NSP whose profile has no inbound AzureDatabricksServerless rule (the community check calls this "done")
      WARN_REGION_MISMATCH  profile only allows other regions' tags
      WARN_ENFORCED         NSP in enforced mode (Databricks recommends transition mode)
      WARN_PENDING          association is still provisioning
      UNSAFE_SECURED_BY_PERIMETER  associated, but public access is 'Secured by perimeter' (breaks serverless access to Unity Catalog external locations)
      INFO_RULES_INERT      legacy rules exist but the firewall default is Allow or public access is Disabled, so they have no effect
      REVIEW_UNKNOWN_SUBNET subnet rule looks like Databricks serverless but its subscription is not in the known list (never removed automatically)
      OK_LEFTOVER           migrated correctly; legacy subnet rules are still present (cleanup optional)
      DBFS_MANAGED          Databricks-managed workspace storage, skipped
      UNKNOWN_ERROR         a lookup failed; the account was NOT evaluated
    Exit code: 0 = nothing to do (warnings are printed but do not fail), 1 = action needed (NOT_MIGRATED, UNSAFE_*), 2 = errors (a failed lookup or query is never reported as "nothing to do").
.EXAMPLE
    ./nsp-check.ps1 -Subscription_Id "<subscription id>"
#>
param([Parameter(Mandatory)]$Subscription_Id, $Storage_Account_Names)

$ErrorActionPreference = 'Stop'

$ServerlessSubscriptionIds = @(
    "8453a5d5-9e9e-40c7-87a4-0ab4cc197f48","31ef391b-7908-48ec-8c74-e432113b607b","6c0d042c-6733-4420-a3cc-4175d0439b29",
    "23a8c420-c354-43f9-91f5-59d08c6b3dff","9d5fffc7-7640-44a1-ba2b-f77ada7731d4","56beece1-dbc8-40ca-8520-e1d514fb2ccc",
    "653c13e3-a85b-449b-9d14-e3e9c4b0d391","b96a1dc5-559f-4249-a30c-5b5a98023c45","b4f59749-ad17-4573-95ef-cc4c63a45bdf",
    "d31d7397-093d-4cc4-abd6-28b426c0c882","d4a2f931-8db7-49ba-a9ea-18016369fbcb","60baf026-ba3d-4d3d-a247-83c4e16439b7",
    "41a3b376-d525-4439-bd68-0d601a09e702","6e628db8-cfec-4cd9-9b3c-789331b89103","c10cf0cd-8008-4327-9402-46aa2337a1c9",
    "87ff4ec0-9212-4ce0-880d-1b479c031b8e")
$TagPrefix = "AzureDatabricksServerless"
$script:ExitCode = 0

function Get-GraphRows {
    param([Parameter(Mandatory)][string]$Query)
    $rows = New-Object System.Collections.Generic.List[object]
    $token = $null
    do {
        $p = @{ Query = $Query; Subscription = $Subscription_Id; First = 1000 }
        if ($token) { $p.SkipToken = $token }
        $page = Search-AzGraph @p
        foreach ($r in @($page)) { if ($null -ne $r) { $rows.Add($r) } }
        $token = $null
        if ($null -ne $page -and $page.PSObject.Properties['SkipToken']) { $token = $page.SkipToken }
    } while ($token)
    return , $rows.ToArray()
}

function Test-WorkspaceStorage([string]$ResourceId) {
    $da = @(Get-AzDenyAssignment -Scope $ResourceId -ErrorAction Stop)
    return ($da.Count -gt 0)
}

function Get-NspState {
    param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Location)
    $parts = $ResourceId -split '/'
    $cfgs = @(Get-AzStorageNetworkSecurityPerimeterConfiguration -ResourceGroupName $parts[4] -AccountName $parts[8] -SubscriptionId $parts[2] -ErrorAction Stop)
    if ($cfgs.Count -eq 0) { return [pscustomobject]@{ State = 'NONE'; Detail = '' } }
    $c = $cfgs[0]
    $tags = @($c.ProfileAccessRule | Where-Object { $_.Direction -eq 'Inbound' } | ForEach-Object { @($_.ServiceTag) } | Where-Object { $_ -like "$TagPrefix*" })
    $want = "$TagPrefix.$($Location -replace '\s','')"
    $detail = "NSP profile '$($c.ProfileName)', mode '$($c.ResourceAssociationAccessMode)', tags [$($tags -join ', ')]"
    if ($tags.Count -eq 0) { return [pscustomobject]@{ State = 'UNSAFE_NO_TAG'; Detail = $detail } }
    if (-not (@($tags | Where-Object { $_ -ieq $TagPrefix -or $_ -ieq $want }).Count)) { return [pscustomobject]@{ State = 'WARN_REGION_MISMATCH'; Detail = $detail } }
    if ($c.ResourceAssociationAccessMode -eq 'Enforced') { return [pscustomobject]@{ State = 'WARN_ENFORCED'; Detail = $detail } }
    if ($c.ProvisioningState -and $c.ProvisioningState -ne 'Succeeded') { return [pscustomobject]@{ State = 'WARN_PENDING'; Detail = $detail } }
    return [pscustomobject]@{ State = 'OK'; Detail = $detail }
}


# One row per account: counts of known (Databricks serverless subscription) and suspect (looks like one, subscription not in the list) rules.
function Group-Accounts {
    param($Rows)
    foreach ($g in @($Rows | Group-Object -Property id)) {
        $f = $g.Group[0]
        [pscustomobject]@{ id = $f.id; name = $f.name; location = $f.location; pe = $f.pe; publicAccess = $f.publicAccess; defaultAction = $f.defaultAction
            known = @($g.Group | Where-Object { $_.isKnown -eq $true }).Count
            suspect = @($g.Group | Where-Object { $_.isSuspect -eq $true -and $_.isKnown -ne $true }).Count }
    }
}

# Final status of an account from its rules, firewall settings and NSP state.
function Get-AccountStatus {
    param([Parameter(Mandatory)]$Acct, [Parameter(Mandatory)]$Nsp)
    if ($Nsp.State -eq 'NONE') {
        if ($Acct.known -eq 0 -and $Acct.suspect -gt 0) { return 'REVIEW_UNKNOWN_SUBNET' }
        if ($Acct.known -gt 0 -and ($Acct.publicAccess -eq 'Disabled' -or $Acct.defaultAction -eq 'Allow')) { return 'INFO_RULES_INERT' }
        return 'NOT_MIGRATED'
    }
    if ($Acct.publicAccess -eq 'SecuredByPerimeter') { return 'UNSAFE_SECURED_BY_PERIMETER' }
    if ($Nsp.State -eq 'OK') { return 'OK_LEFTOVER' }
    return $Nsp.State
}

function Invoke-Main {
    $names = @()
    if ($Storage_Account_Names) {
        $names = @($Storage_Account_Names | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })
        foreach ($n in $names) { if ($n -notmatch '^[a-z0-9]{3,24}$') { throw "'$n' is not a valid storage account name." } }
    }
    if (-not (Get-AzContext)) { Connect-AzAccount -Subscription $Subscription_Id | Out-Null }
    Select-AzSubscription -SubscriptionId $Subscription_Id | Out-Null

    $guidList = ($ServerlessSubscriptionIds | ForEach-Object { '"' + $_ + '"' }) -join ','
    $ruleRegex = '(?i)/resourcegroups/prod-[^/]*-snp-|/virtualnetworks/kaas-vnet/'
    $rulePart = "| where array_length(properties.networkAcls.virtualNetworkRules) > 0 | mv-expand vnr = properties.networkAcls.virtualNetworkRules | extend ruleId = tostring(vnr.id) | extend isKnown = ruleId has_any (dynamic([$guidList])), isSuspect = ruleId matches regex '$ruleRegex' | where isKnown or isSuspect"
    $projection = "| project id, name, location, isKnown, isSuspect, pe = array_length(properties.privateEndpointConnections), publicAccess = tostring(properties.publicNetworkAccess), defaultAction = tostring(properties.networkAcls.defaultAction)"
    $nameFilter = ''
    if ($names.Count -gt 0) { Write-Host -ForegroundColor Green "Filtering for specified Storage Accounts: $($names -join ', ')"; $nameFilter = "| where name in~ ($(($names | ForEach-Object { "'$_'" }) -join ',')) " }
    else { Write-Host -ForegroundColor Green "No specific Storage Accounts provided; querying all Storage Accounts with Databricks serverless subnet rules." }
    $kql = "resources | where type =~ 'microsoft.storage/storageaccounts' $nameFilter$rulePart $projection"
    $rows = Get-GraphRows -Query $kql
    $found = @(Group-Accounts $rows)

    $report = New-Object System.Collections.Generic.List[object]
    foreach ($ssa in $found) {
        Write-Host -ForegroundColor Green "Evaluating Storage Account: $($ssa.name) in location $($ssa.location)"
        $row = [ordered]@{ Account = $ssa.name; Region = $ssa.location; Status = ''; Notes = '' }
        try {
            if (Test-WorkspaceStorage $ssa.id) { $row.Status = 'DBFS_MANAGED'; $row.Notes = 'Databricks-managed workspace storage'; $report.Add([pscustomobject]$row); continue }
            $st = Get-NspState -ResourceId $ssa.id -Location $ssa.location
            $row.Status = Get-AccountStatus -Acct $ssa -Nsp $st
            $row.Notes = switch ($row.Status) {
                'INFO_RULES_INERT'      { "legacy rules have no effect (public access '$($ssa.publicAccess)', default action '$($ssa.defaultAction)'); cleanup optional" }
                'REVIEW_UNKNOWN_SUBNET' { 'subnet rule looks like Databricks serverless but its subscription is not in the known list; confirm before removing' }
                'UNSAFE_SECURED_BY_PERIMETER' { "public network access is SecuredByPerimeter: serverless access to Unity Catalog external locations fails. $($st.Detail)" }
                default { $st.Detail }
            }
        } catch { $row.Status = 'UNKNOWN_ERROR'; $row.Notes = $_.Exception.Message }
        if ($ssa.pe -and $ssa.pe -gt 0) { $row.Notes = ("$($row.Notes) has $($ssa.pe) private endpoint connection(s): review them").Trim() }
        $report.Add([pscustomobject]$row)
    }

    Write-Host "`nResult for $($report.Count) Storage Account(s) with Databricks serverless subnet rules:"
    if ($report.Count) { $report | Format-Table -AutoSize -Wrap | Out-String -Width 250 | Write-Host }
    $statuses = @($report | ForEach-Object { $_.Status })
    if ($statuses -contains 'UNKNOWN_ERROR') { $script:ExitCode = 2 }
    elseif (@($statuses | Where-Object { $_ -in 'NOT_MIGRATED','UNSAFE_NO_TAG','UNSAFE_SECURED_BY_PERIMETER' }).Count) { $script:ExitCode = 1 }
    if ($script:ExitCode -eq 0) { Write-Host -ForegroundColor Green "No NSP work required." }
}

$logDir = $PSScriptRoot; if (-not $logDir -or -not (Test-Path $logDir -PathType Container)) { $logDir = [System.IO.Path]::GetTempPath() }
$logPath = Join-Path -Path $logDir -ChildPath ("nsp-migrate-log_{0}.log" -f (Get-Date -Format yyyyMMdd_HHmmss))
$transcribing = $false
try { Start-Transcript -Path $logPath -Append | Out-Null; $transcribing = $true } catch { Write-Host "Transcript not started: $($_.Exception.Message)" }
try { Invoke-Main }
catch { Write-Host -ForegroundColor Red "ERROR: $($_.Exception.Message)"; $script:ExitCode = 2 }
finally { if ($transcribing) { Stop-Transcript | Out-Null } }
exit $script:ExitCode

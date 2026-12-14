<#
.SYNOPSIS
    Migrates Azure Storage accounts that allowlist Databricks serverless subnet IDs to a Network Security Perimeter (NSP).
    Hardened revision of the community nsp-migrate-script.ps1 (same parameters, same defaults, stricter behavior).
.PARAMETER Subscription_Id
    The Azure Subscription ID to scan and where the NSP will be created.
.PARAMETER Resource_Group
    The Resource Group where the NSP will be created.
.PARAMETER Azure_Region
    The Azure region where the NSP will be created.
.PARAMETER Interactive
    $true (default) prompts for each association; $false runs unattended. Accepts true/false/1/0/yes/no. Anything else is rejected.
.PARAMETER NSP_Name
    Name of the NSP. Default "databricks-nsp".
.PARAMETER NSP_Profile
    Profile name prefix. Default "adb-profile" (profiles are "<prefix>-<Region>" and "<prefix>-global").
.PARAMETER Use_Global_Profile
    Use the global profile (service tag AzureDatabricksServerless) instead of the regional one. Honored in unattended mode too.
.PARAMETER Storage_Account_Names
    Optional account names to target (array or comma separated). Without it, every account with a Databricks serverless subnet rule is processed.
.PARAMETER Remove_Serverless_ServiceEndpoints
    Remove the legacy Databricks serverless subnet rules. Removal only happens after the NSP association has been re-read and verified,
    and it also applies to accounts that were migrated by an earlier run and still carry legacy rules.
.PARAMETER Dry_Run_Mode
    Report what would happen; change nothing. Accepts true/false/1/0/yes/no. Anything else is rejected.
.PARAMETER Propagation_Wait_Seconds
    Seconds to wait after the association is verified and before legacy rules are removed. Default 60.
.PARAMETER Verify_Timeout_Seconds
    How long to wait for a new association to show up as safe before treating it as failed. Default 120.
.DESCRIPTION
    Differences from the community script (each was reproduced and tested; see tests/powershell/README.md):
      * Boolean parameters are validated (the original treated -Dry_Run_Mode 1/yes as "real run" and -Interactive 1/yes as "unattended").
      * Resource Graph is paged (the original returned at most 100 accounts) and a failed query is an error, not "nothing to do".
      * Lookup failures (deny assignment, NSP configuration) skip that account with an error instead of silently continuing.
      * "Already associated" is classified: an association without an inbound AzureDatabricksServerless rule, or with another region's
        tag only, is reported as needing manual action instead of being treated as migrated.
      * A profile that exists without its service-tag rule is repaired.
      * Legacy rules are removed only after the association is verified; a failed association never removes anything.
      * Exact region -> service-tag matching (the original mapped southwestus to WestUS) and no silent fallback to the global tag.
      * Accounts whose rules are inert (firewall default Allow, or public access Disabled) are skipped; accounts with public access SecuredByPerimeter
        are reported as needing manual action; Databricks-looking subnets from unlisted subscriptions are reported for review and never touched.
      * One account failing does not stop the others; the transcript is always closed; exit code 0 = clean, 1 = manual action needed, 2 = errors.
.EXAMPLE
    ./nsp-migrate-script.ps1 -Subscription_Id "<sub>" -Resource_Group "<rg>" -Azure_Region "<region>" -Dry_Run_Mode true -Interactive false
.EXAMPLE
    ./nsp-migrate-script.ps1 -Subscription_Id "<sub>" -Resource_Group "<rg>" -Azure_Region "<region>" -Interactive false -Remove_Serverless_ServiceEndpoints true
#>
param(
    [Parameter(Mandatory)]$Subscription_Id,
    [Parameter(Mandatory)]$Resource_Group,
    [Parameter(Mandatory)]$Azure_Region,
    $NSP_Name = "databricks-nsp",
    $NSP_Profile = "adb-profile",
    $Storage_Account_Names,
    $Interactive = $true,
    $Dry_Run_Mode = $false,
    $Remove_Serverless_ServiceEndpoints = $false,
    $Use_Global_Profile = $false,
    [int]$Propagation_Wait_Seconds = 60,
    [int]$Verify_Timeout_Seconds = 120
)

$ErrorActionPreference = 'Stop'

# Databricks serverless compute subscriptions that appear in legacy subnet rules.
$ServerlessSubscriptionIds = @(
    "8453a5d5-9e9e-40c7-87a4-0ab4cc197f48","31ef391b-7908-48ec-8c74-e432113b607b","6c0d042c-6733-4420-a3cc-4175d0439b29",
    "23a8c420-c354-43f9-91f5-59d08c6b3dff","9d5fffc7-7640-44a1-ba2b-f77ada7731d4","56beece1-dbc8-40ca-8520-e1d514fb2ccc",
    "653c13e3-a85b-449b-9d14-e3e9c4b0d391","b96a1dc5-559f-4249-a30c-5b5a98023c45","b4f59749-ad17-4573-95ef-cc4c63a45bdf",
    "d31d7397-093d-4cc4-abd6-28b426c0c882","d4a2f931-8db7-49ba-a9ea-18016369fbcb","60baf026-ba3d-4d3d-a247-83c4e16439b7",
    "41a3b376-d525-4439-bd68-0d601a09e702","6e628db8-cfec-4cd9-9b3c-789331b89103","c10cf0cd-8008-4327-9402-46aa2337a1c9",
    "87ff4ec0-9212-4ce0-880d-1b479c031b8e")

# Fallback region list, used only if the live service-tag list cannot be read.
$StaticLocations = @("AustraliaCentral","AustraliaCentral2","AustraliaEast","AustraliaSoutheast","AustriaEast","BelgiumCentral","BrazilSouth","BrazilSoutheast","CanadaCentral","CanadaEast","CentralIndia","CentralUS","CentralUSEUAP","ChileCentral","DenmarkEast","EastAsia","EastUS","EastUS2","EastUS2EUAP","EastUS3","FranceCentral","FranceSouth","GermanyNorth","GermanyWestCentral","IndiaSouthCentral","IndonesiaCentral","IsraelCentral","IsraelNorthwest","ItalyNorth","JapanEast","JapanWest","JioIndiaCentral","JioIndiaWest","KoreaCentral","KoreaSouth","MalaysiaSouth","MalaysiaWest","MexicoCentral","NewZealandNorth","NorthCentralUS","NortheastUS5","NorthEurope","NorwayEast","NorwayWest","PolandCentral","QatarCentral","SaudiArabiaEast","SouthAfricaNorth","SouthAfricaWest","SouthCentralUS","SouthCentralUS2","SoutheastAsia","SoutheastAsia3","SoutheastUS","SoutheastUS3","SoutheastUS5","SouthIndia","SouthwestUS","SpainCentral","SwedenCentral","SwedenSouth","SwitzerlandNorth","SwitzerlandWest","TaiwanNorth","TaiwanNorthwest","UAECentral","UAENorth","UKSouth","UKWest","WestCentralUS","WestCentralUSFRE","WestEurope","WestIndia","WestUS","WestUS2","WestUS3")

$TagPrefix = "AzureDatabricksServerless"
$script:ExitCode = 0
$script:TagNames = $null
$script:Errors = New-Object System.Collections.Generic.List[string]
$script:Manual = New-Object System.Collections.Generic.List[string]
$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:Counts = [ordered]@{ Migrated = 0; AlreadyMigrated = 0; LegacyRulesRemoved = 0; ManualAction = 0; SkippedWorkspaceStorage = 0; InertRulesSkipped = 0; ReviewUnknownSubnet = 0; Warnings = 0; Errors = 0; Declined = 0 }

function ConvertTo-StrictBool {
    param([Parameter(Mandatory)]$Value, [Parameter(Mandatory)][string]$Name)
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [System.Management.Automation.SwitchParameter]) { return [bool]$Value }
    switch -Regex ([string]$Value) {
        '^(true|\$true|1|yes|y|on)$'   { return $true }
        '^(false|\$false|0|no|n|off)$' { return $false }
    }
    throw "Parameter -$Name must be True or False (also accepted: 1/0, yes/no). Got '$Value'."
}

function Add-Err([string]$Message) { $script:Errors.Add($Message); $script:Counts.Errors++; Write-Host -ForegroundColor Red "ERROR: $Message" }

function GetUserInput {
    param([Parameter(Mandatory)]$promptMessage, [string]$defaultValue = 'Y')
    $response = Read-Host -Prompt $promptMessage
    if ([string]::IsNullOrEmpty($response)) { return $defaultValue } else { return $response }
}

function Get-ServerlessTagNames {
    if ($script:TagNames) { return $script:TagNames }
    $names = @()
    try {
        $tags = Get-AzNetworkServiceTag -Location $Azure_Region -ErrorAction Stop
        $names = @($tags.Values | ForEach-Object { $_.Name } | Where-Object { $_ -like "$TagPrefix*" })
    } catch { Write-Host -ForegroundColor Yellow "Could not read the live service tag list ($($_.Exception.Message)); using the built-in region list." }
    if ($names.Count -eq 0) { $names = @($TagPrefix) + @($StaticLocations | ForEach-Object { "$TagPrefix.$_" }) }
    $script:TagNames = $names
    return $names
}

# Exact (case-insensitive) match of the storage region to AzureDatabricksServerless.<Region>. Returns $null if the tag does not exist.
function Resolve-RegionTag {
    param([Parameter(Mandatory)][string]$Location)
    $want = "$TagPrefix.$($Location -replace '\s','')"
    return (Get-ServerlessTagNames | Where-Object { $_ -ieq $want } | Select-Object -First 1)
}

# Paged Resource Graph query. A failed query throws; it is never "no results".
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

function Get-SubscriptionOf([string]$ResourceId) { return (($ResourceId -split '/')[2]) }

# Fail closed: a failed lookup throws; it never means "not workspace storage".
function Test-WorkspaceStorage([string]$ResourceId) {
    $da = @(Get-AzDenyAssignment -Scope $ResourceId -ErrorAction Stop)
    return ($da.Count -gt 0)
}

# Classify the account's NSP association: NONE, OK, UNSAFE_NO_TAG, WARN_REGION_MISMATCH, WARN_ENFORCED, WARN_PENDING
function Get-NspState {
    param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Location)
    $parts = $ResourceId -split '/'
    $cfgs = @(Get-AzStorageNetworkSecurityPerimeterConfiguration -ResourceGroupName $parts[4] -AccountName $parts[8] -SubscriptionId $parts[2] -ErrorAction Stop)
    if ($cfgs.Count -eq 0) { return [pscustomobject]@{ State = 'NONE'; Detail = '' } }
    $c = $cfgs[0]
    $tags = @($c.ProfileAccessRule | Where-Object { $_.Direction -eq 'Inbound' } | ForEach-Object { @($_.ServiceTag) } | Where-Object { $_ -like "$TagPrefix*" })
    $want = "$TagPrefix.$($Location -replace '\s','')"
    $detail = "profile '$($c.ProfileName)', mode '$($c.ResourceAssociationAccessMode)', tags [$($tags -join ', ')]"
    if ($tags.Count -eq 0) { return [pscustomobject]@{ State = 'UNSAFE_NO_TAG'; Detail = $detail } }
    $covers = @($tags | Where-Object { $_ -ieq $TagPrefix -or $_ -ieq $want }).Count -gt 0
    if (-not $covers) { return [pscustomobject]@{ State = 'WARN_REGION_MISMATCH'; Detail = $detail } }
    if ($c.ResourceAssociationAccessMode -eq 'Enforced') { return [pscustomobject]@{ State = 'WARN_ENFORCED'; Detail = $detail } }
    if ($c.ProvisioningState -and $c.ProvisioningState -ne 'Succeeded') { return [pscustomobject]@{ State = 'WARN_PENDING'; Detail = $detail } }
    return [pscustomobject]@{ State = 'OK'; Detail = $detail }
}

function Wait-NspState {
    param([string]$ResourceId, [string]$Location, [int]$TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $s = Get-NspState -ResourceId $ResourceId -Location $Location
        if ($s.State -eq 'OK') { return $s }
        if ((Get-Date) -ge $deadline) { return $s }
        Start-Sleep -Seconds 5
    } while ($true)
}

# Make sure NSP, profile and the inbound service-tag rule all exist. Repairs a profile that is missing its rule.
function Initialize-NspProfile {
    param([Parameter(Mandatory)][string]$Suffix, [Parameter(Mandatory)][string]$Tag)
    $pname = "$NSP_Profile-$Suffix"
    $rule = if ($Suffix -eq 'global') { 'Allow-AzureDatabricks-Serverless' } else { "Allow-AzureDatabricks-Serverless-$Suffix" }
    if ($script:DryRun) {
        Write-Host "[dry-run] would ensure NSP '$NSP_Name', profile '$pname' and inbound rule '$rule' ($Tag)."
        return [pscustomobject]@{ Name = $pname; Id = "<dry-run:$pname>" }
    }
    if (-not (@(Get-AzResourceGroup | Where-Object { $_.ResourceGroupName -ieq $Resource_Group }).Count)) {
        Write-Host "Creating resource group '$Resource_Group'..."; New-AzResourceGroup -Name $Resource_Group -Location $Azure_Region | Out-Null
    }
    if (-not (@(Get-AzNetworkSecurityPerimeter -ResourceGroupName $Resource_Group | Where-Object { $_.Name -ieq $NSP_Name }).Count)) {
        Write-Host "Creating Network Security Perimeter '$NSP_Name'..."
        New-AzNetworkSecurityPerimeter -Name $NSP_Name -ResourceGroupName $Resource_Group -Location $Azure_Region | Out-Null
    }
    $prof = @(Get-AzNetworkSecurityPerimeterProfile -ResourceGroupName $Resource_Group -SecurityPerimeterName $NSP_Name | Where-Object { $_.Name -ieq $pname }) | Select-Object -First 1
    if (-not $prof) {
        Write-Host "Creating profile '$pname'..."
        $prof = New-AzNetworkSecurityPerimeterProfile -Name $pname -SecurityPerimeterName $NSP_Name -ResourceGroupName $Resource_Group
    }
    $have = @(Get-AzNetworkSecurityPerimeterAccessRule -ProfileName $pname -SecurityPerimeterName $NSP_Name -ResourceGroupName $Resource_Group |
        Where-Object { $_.Direction -eq 'Inbound' -and (@($_.ServiceTag) -contains $Tag) })
    if ($have.Count -eq 0) {
        Write-Host "Adding inbound rule '$rule' ($Tag) to profile '$pname'..."
        New-AzNetworkSecurityPerimeterAccessRule -Name $rule -ProfileName $pname -SecurityPerimeterName $NSP_Name -ResourceGroupName $Resource_Group -Direction Inbound -ServiceTag $Tag | Out-Null
        $have = @(Get-AzNetworkSecurityPerimeterAccessRule -ProfileName $pname -SecurityPerimeterName $NSP_Name -ResourceGroupName $Resource_Group |
            Where-Object { $_.Direction -eq 'Inbound' -and (@($_.ServiceTag) -contains $Tag) })
        if ($have.Count -eq 0) { throw "Profile '$pname' still has no inbound rule for $Tag after creating it." }
    } else { Write-Host "Profile '$pname' already has the inbound rule for $Tag." }
    return [pscustomobject]@{ Name = $pname; Id = $prof.Id }
}

# Remove legacy Databricks serverless subnet rules. Reads the live rule set; restores anything removed if a later step fails.
function Remove-LegacyServerlessRules {
    param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][string]$Location)
    $parts = $ResourceId -split '/'; $rg = $parts[4]; $name = $parts[8]
    $state = Get-NspState -ResourceId $ResourceId -Location $Location
    if ($state.State -ne 'OK') { Write-Host -ForegroundColor Yellow "  NOT removing legacy rules from ${name}: the NSP association is '$($state.State)' ($($state.Detail))."; return $false }
    if ($Propagation_Wait_Seconds -gt 0) { Write-Host "  waiting $Propagation_Wait_Seconds s for the NSP configuration to propagate..."; Start-Sleep -Seconds $Propagation_Wait_Seconds }
    $rs = Get-AzStorageAccountNetworkRuleSet -ResourceGroupName $rg -Name $name
    $legacy = @($rs.VirtualNetworkRules | Where-Object { $ServerlessSubscriptionIds -contains (Get-SubscriptionOf $_.VirtualNetworkResourceId) })
    $removed = @()
    try {
        foreach ($r in $legacy) {
            Write-Host "  removing legacy serverless subnet rule $($r.VirtualNetworkResourceId)"
            Remove-AzStorageAccountNetworkRule -ResourceGroupName $rg -Name $name -VirtualNetworkResourceId $r.VirtualNetworkResourceId | Out-Null
            $removed += $r.VirtualNetworkResourceId
        }
        $after = Get-NspState -ResourceId $ResourceId -Location $Location
        if ($after.State -ne 'OK') { throw "NSP association is '$($after.State)' after removing the legacy rules." }
    } catch {
        Write-Host -ForegroundColor Red "  cleanup failed: $($_.Exception.Message). Restoring $($removed.Count) removed rule(s)."
        foreach ($id in $removed) { try { Add-AzStorageAccountNetworkRule -ResourceGroupName $rg -Name $name -VirtualNetworkResourceId $id | Out-Null } catch { Add-Err "Could not restore rule $id on ${name}: $($_.Exception.Message)" } }
        throw
    }
    $script:Counts.LegacyRulesRemoved += $legacy.Count
    return $true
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
    # ----- validate parameters
    $script:Interactive = ConvertTo-StrictBool $Interactive 'Interactive'
    $script:DryRun      = ConvertTo-StrictBool $Dry_Run_Mode 'Dry_Run_Mode'
    $script:RemoveSE    = ConvertTo-StrictBool $Remove_Serverless_ServiceEndpoints 'Remove_Serverless_ServiceEndpoints'
    $script:UseGlobal   = ConvertTo-StrictBool $Use_Global_Profile 'Use_Global_Profile'
    $names = @()
    if ($Storage_Account_Names) {
        $names = @($Storage_Account_Names | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })
        foreach ($n in $names) { if ($n -notmatch '^[a-z0-9]{3,24}$') { throw "'$n' is not a valid storage account name." } }
    }
    if ($script:DryRun) { Write-Host -ForegroundColor Cyan "DRY RUN: nothing will be created, associated or removed." }
    Write-Host $(if ($script:Interactive) { "Running in interactive mode. You will be prompted for each Storage Account association." } else { "Running in unattended mode. All Storage Accounts will be associated without prompts." })

    # ----- sign in
    if (-not (Get-AzContext)) { Connect-AzAccount -Subscription $Subscription_Id | Out-Null }
    Select-AzSubscription -SubscriptionId $Subscription_Id | Out-Null

    # ----- discover (paged; failure is an error)
    $guidList = ($ServerlessSubscriptionIds | ForEach-Object { '"' + $_ + '"' }) -join ','
    $ruleRegex = '(?i)/resourcegroups/prod-[^/]*-snp-|/virtualnetworks/kaas-vnet/'
    $rulePart = "| where array_length(properties.networkAcls.virtualNetworkRules) > 0 | mv-expand vnr = properties.networkAcls.virtualNetworkRules | extend ruleId = tostring(vnr.id) | extend isKnown = ruleId has_any (dynamic([$guidList])), isSuspect = ruleId matches regex '$ruleRegex' | where isKnown or isSuspect"
    $projection = "| project id, name, location, isKnown, isSuspect, pe = array_length(properties.privateEndpointConnections), publicAccess = tostring(properties.publicNetworkAccess), defaultAction = tostring(properties.networkAcls.defaultAction)"
    if ($names.Count -gt 0) {
        Write-Host "Filtering for specified Storage Accounts: $($names -join ', ')"
        $nameList = ($names | ForEach-Object { "'$_'" }) -join ','
        $kql = "resources | where type =~ 'microsoft.storage/storageaccounts' | where name in~ ($nameList) | project id, name, location, pe = array_length(properties.privateEndpointConnections), publicAccess = tostring(properties.publicNetworkAccess), defaultAction = tostring(properties.networkAcls.defaultAction)"
    } else {
        Write-Host "No specific Storage Accounts provided; querying all Storage Accounts with Databricks serverless subnet rules."
        $kql = "resources | where type =~ 'microsoft.storage/storageaccounts' $rulePart $projection"
    }
    $rows = Get-GraphRows -Query $kql
    $found = @(Group-Accounts $rows)
    Write-Host "Resource Graph returned $($found.Count) candidate Storage Account(s)."

    # ----- classify each account
    $migrate = New-Object System.Collections.Generic.List[object]
    $cleanupOnly = New-Object System.Collections.Generic.List[object]
    foreach ($ssa in $found) {
        Write-Host "Evaluating Storage Account: $($ssa.name) in location $($ssa.location)"
        try {
            if (Test-WorkspaceStorage $ssa.id) { Write-Host "Skipping $($ssa.name) : identified as workspace default storage (DBFS)."; $script:Counts.SkippedWorkspaceStorage++; continue }
            $st = Get-NspState -ResourceId $ssa.id -Location $ssa.location
        } catch { Add-Err "$($ssa.name): lookup failed, account skipped: $($_.Exception.Message)"; continue }
        $status = Get-AccountStatus -Acct $ssa -Nsp $st
        switch ($status) {
            'NOT_MIGRATED' { $migrate.Add($ssa) }
            'OK_LEFTOVER'  { Write-Host "Already migrated: $($ssa.name) ($($st.Detail))."; $script:Counts.AlreadyMigrated++; if ($script:RemoveSE) { $cleanupOnly.Add($ssa) } }
            'INFO_RULES_INERT' { Write-Host "Skipping $($ssa.name): legacy rules have no effect (public access '$($ssa.publicAccess)', default action '$($ssa.defaultAction)')."; $script:Counts.InertRulesSkipped++ }
            'REVIEW_UNKNOWN_SUBNET' {
                $msg = "$($ssa.name) has a subnet rule that looks like Databricks serverless but its subscription is not in the known list. Not touched; confirm with Databricks."
                Write-Host -ForegroundColor Yellow "REVIEW: $msg"; $script:Warnings.Add($msg); $script:Counts.ReviewUnknownSubnet++ }
            { $_ -in 'UNSAFE_NO_TAG', 'UNSAFE_SECURED_BY_PERIMETER' } {
                $why = if ($status -eq 'UNSAFE_SECURED_BY_PERIMETER') { "public network access is 'Secured by perimeter' (set it to 'Enabled from selected networks')" } else { "the NSP profile has no inbound $TagPrefix rule (an account can be in only one NSP, so add the rule to that profile yourself)" }
                $msg = "$($ssa.name) is associated with an NSP but is NOT ready for Databricks serverless: $why. $($st.Detail)"
                Write-Host -ForegroundColor Red "MANUAL ACTION: $msg"; $script:Manual.Add($msg); $script:Counts.ManualAction++ }
            default {
                $msg = "$($ssa.name): $status ($($st.Detail))"
                Write-Host -ForegroundColor Yellow "WARNING: $msg"; $script:Warnings.Add($msg); $script:Counts.Warnings++ }
        }
    }

    if ($migrate.Count -eq 0 -and $cleanupOnly.Count -eq 0) { Write-Host "No Storage Accounts need migration or cleanup."; return }
    if ($migrate.Count -gt 0) {
        Write-Host "The following Storage Accounts were identified for migration:"
        foreach ($sa in $migrate) { Write-Host "- $($sa.name) Resource Group: $(($sa.id -split '/')[4]) Location: $($sa.location)" }
    }
    if ($script:Interactive) {
        if ((GetUserInput -promptMessage "Continue Migrating Storage Accounts ? [Y/N, default: Y]" -defaultValue 'Y') -ne 'Y') { Write-Host "Exiting as per user input."; return }
    }

    # ----- migrate
    foreach ($sa in $migrate) {
        try {
            $tag = Resolve-RegionTag -Location $sa.location
            $useGlobal = $script:UseGlobal
            if ($script:Interactive -and $script:UseGlobal) {
                $useGlobal = ((GetUserInput -promptMessage "For storage account $($sa.name), use regional profile for '$($sa.location)' or the global profile? [R]egional / [G]lobal, default: R" -defaultValue 'R') -eq 'G')
            }
            if ($useGlobal) { $tag = $TagPrefix; $suffix = 'global' }
            elseif ($tag) { $suffix = $tag.Substring($TagPrefix.Length + 1) }
            else {
                $msg = "$($sa.name): no $TagPrefix service tag exists for region '$($sa.location)'. Not associating (the global tag would allow every Databricks region). Re-run with -Use_Global_Profile true to accept that, or use private endpoints."
                Write-Host -ForegroundColor Red "MANUAL ACTION: $msg"; $script:Manual.Add($msg); $script:Counts.ManualAction++; continue
            }
            $removeThis = $script:RemoveSE
            if ($script:Interactive) {
                if ((GetUserInput -promptMessage "Associate $($sa.name) with NSP $NSP_Name using profile $NSP_Profile-$suffix ? [Y/N, default: Y]" -defaultValue 'Y') -ne 'Y') { Write-Host "Skipping $($sa.name) as per user input."; $script:Counts.Declined++; continue }
                $removeThis = ((GetUserInput -promptMessage "Remove Serverless Service Endpoints from $($sa.name) with NSP $NSP_Name ? [Y/N, default: N]" -defaultValue 'N') -eq 'Y')
            }
            $nspProf = Initialize-NspProfile -Suffix $suffix -Tag $tag
            Write-Host -ForegroundColor Green "Storage Account: $($sa.name)  NSP: $NSP_Name  Profile: $($nspProf.Name)  Tag: $tag  Remove legacy rules: $removeThis"
            if ($script:DryRun) { Write-Host "[dry-run] would associate $($sa.name) in Learning (transition) mode, verify it, then $(if ($removeThis) {'remove legacy rules'} else {'keep legacy rules'})."; continue }
            New-AzNetworkSecurityPerimeterAssociation -Name "$($sa.name)-Assoc" -SecurityPerimeterName $NSP_Name -ResourceGroupName $Resource_Group -ProfileId $nspProf.Id -PrivateLinkResourceId $sa.id -AccessMode 'Learning' | Out-Null
            $state = Wait-NspState -ResourceId $sa.id -Location $sa.location -TimeoutSeconds $Verify_Timeout_Seconds
            if ($state.State -ne 'OK') { throw "association was created but verification reports '$($state.State)' ($($state.Detail)); legacy rules were NOT touched." }
            Write-Host "Associated and verified $($sa.name) ($($state.Detail))."
            $script:Counts.Migrated++
            if ($removeThis) { [void](Remove-LegacyServerlessRules -ResourceId $sa.id -Location $sa.location) }
            else { Write-Host "Keeping legacy subnet rules for $($sa.name)." }
        } catch { Add-Err "$($sa.name): $($_.Exception.Message)" }
    }

    # ----- cleanup of accounts migrated by an earlier run
    foreach ($sa in $cleanupOnly) {
        try {
            if ($script:Interactive -and ((GetUserInput -promptMessage "Remove legacy serverless subnet rules from already-migrated $($sa.name) ? [Y/N, default: N]" -defaultValue 'N') -ne 'Y')) { continue }
            if ($script:DryRun) { Write-Host "[dry-run] would verify and remove legacy rules from $($sa.name)."; continue }
            [void](Remove-LegacyServerlessRules -ResourceId $sa.id -Location $sa.location)
        } catch { Add-Err "$($sa.name): cleanup failed: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------- entry point
$logDir = $PSScriptRoot; if (-not $logDir -or -not (Test-Path $logDir -PathType Container)) { $logDir = [System.IO.Path]::GetTempPath() }
$logPath = Join-Path -Path $logDir -ChildPath ("nsp-migrate-log_{0}.log" -f (Get-Date -Format yyyyMMdd_HHmmss))
$transcribing = $false
try { Start-Transcript -Path $logPath -Append | Out-Null; $transcribing = $true } catch { Write-Host "Transcript not started: $($_.Exception.Message)" }
try {
    Invoke-Main
} catch {
    Add-Err $_.Exception.Message
} finally {
    Write-Host "`n===== Summary ====="
    $script:Counts.GetEnumerator() | ForEach-Object { Write-Host ("{0,-26} {1}" -f $_.Key, $_.Value) }
    if ($script:Manual.Count) { Write-Host -ForegroundColor Yellow "`nManual action required:"; $script:Manual | ForEach-Object { Write-Host " - $_" } }
    if ($script:Warnings.Count) { Write-Host -ForegroundColor Yellow "`nWarnings:"; $script:Warnings | ForEach-Object { Write-Host " - $_" } }
    if ($script:Errors.Count) { Write-Host -ForegroundColor Red "`nErrors:"; $script:Errors | ForEach-Object { Write-Host " - $_" } }
    if ($transcribing) { Stop-Transcript | Out-Null }
}
if ($script:Errors.Count -gt 0) { $script:ExitCode = 2 } elseif ($script:Manual.Count -gt 0) { $script:ExitCode = 1 }
exit $script:ExitCode

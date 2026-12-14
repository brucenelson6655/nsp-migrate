# In-memory fake of the Azure cmdlets the NSP scripts use. Dot-source this, then call New-World / Set-Fault.
# Failure modes mirror how the real cmdlets fail (probed on Az 2026-12-12):
#   'nonterminating'  Write-Error, then returns nothing        (real: Search-AzGraph, Get-AzDenyAssignment)
#   'statement'       ThrowTerminatingError; script continues   (real: New-AzNetworkSecurityPerimeterAssociation / AccessRule)
#   'throw'           throw; the whole script halts            (real: Get-AzStorageNetworkSecurityPerimeterConfiguration)

function Save-World { if ($env:NSP_WORLD_FILE) { $W | ConvertTo-Json -Depth 8 | Set-Content -Path $env:NSP_WORLD_FILE } }

class MockGraphResponse : System.Collections.Generic.List[psobject] { [string]$SkipToken }

function New-World {
    $global:W = @{
        Accounts = [ordered]@{}; Perimeters = @{}; Groups = @{}; Calls = New-Object System.Collections.Generic.List[string]
        Faults = @{}; ReadHost = 'Y'; TranscriptStarted = 0; TranscriptStopped = 0; Prompts = 0
        Tags = @('AzureDatabricksServerless','AzureDatabricksServerless.EastUS','AzureDatabricksServerless.EastUS2','AzureDatabricksServerless.WestUS',
                 'AzureDatabricksServerless.SouthwestUS','AzureDatabricksServerless.WestEurope')
        GraphPageSizes = New-Object System.Collections.Generic.List[int]
    }
}

function Add-Account([string]$Name, [string]$Location = 'eastus2', [string[]]$Rules = @($Real1), [switch]$Dbfs, $Assoc = $null, [int]$PE = 0, [string]$Public = 'Enabled', [string]$Default = 'Deny') {
    $W.Accounts[$Name] = @{ id = "/subscriptions/SUB1/resourceGroups/rg-$Name/providers/Microsoft.Storage/storageAccounts/$Name"; name = $Name
        location = $Location; rules = [System.Collections.Generic.List[string]]@($Rules); dbfs = [bool]$Dbfs; assoc = $Assoc; pe = $PE; public = $Public; default = $Default }
}
function Set-Fault([string]$Key, [string]$Mode) { $W.Faults[$Key] = $Mode }

function Get-FaultMode([string[]]$Keys) { foreach ($k in $Keys) { if ($W.Faults[$k]) { return $W.Faults[$k] } } return $null }
function New-FaultRecord([string]$Message) { return [System.Management.Automation.ErrorRecord]::new([Exception]::new($Message), 'MockFailure', 'NotSpecified', $null) }
function Get-Name([string]$ResourceId) { return ($ResourceId -split '/')[8] }

# ---------------------------------------------------------------- session / logging
function Connect-AzAccount { [CmdletBinding()] param($Subscription) $W.Calls.Add('Connect-AzAccount') }
function Select-AzSubscription { [CmdletBinding()] param($SubscriptionId) $W.Calls.Add('Select-AzSubscription') }
function Get-AzContext { [CmdletBinding()] param() return [pscustomobject]@{ Name = 'mock' } }
function Start-Transcript { [CmdletBinding()] param($Path, [switch]$Append) $W.TranscriptStarted++; Save-World }
function Stop-Transcript { [CmdletBinding()] param() $W.TranscriptStopped++; Save-World }
function Read-Host { [CmdletBinding()] param($Prompt) $W.Prompts++; $W.Calls.Add("Read-Host: $Prompt"); Save-World; return $W.ReadHost }

# ---------------------------------------------------------------- Resource Graph
function Search-AzGraph {
    [CmdletBinding()] param([string]$Query, $Subscription, [int]$First = 100, [string]$SkipToken)
    if ($W.Faults['Graph'] -eq 'nonterminating') { Write-Error 'Run Connect-AzAccount to login.'; return }
    if ($W.Faults['Graph'] -eq 'throw') { throw 'graph failed' }
    if ($First -gt 1000) { $First = 1000 }
    $W.GraphPageSizes.Add($First)
    $guids = [regex]::Matches($Query, '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') | ForEach-Object { $_.Value }
    $rows = @()
    if ($Query -match 'vnetRuleId' -and $Query -match "name == '([^']+)'") {      # original removal query: one row per matching rule of the named account
        $n = $Matches[1]
        foreach ($r in $W.Accounts[$n].rules) { if ($guids -contains (($r -split '/')[2])) { $rows += [pscustomobject]@{ id = $W.Accounts[$n].id; name = $n; vnetRuleId = $r } } }
    } elseif ($Query -match 'privateEndpointConnections' -and $Query -match "name == '([^']+)'") {   # original PE query
        $n = $Matches[1]; if ($W.Accounts[$n].pe -gt 0) { $rows += [pscustomobject]@{ StorageAccountName = $n } }
    } elseif ($Query -match 'isKnown') {   # hardened scripts: one row per rule that is known or looks like a Databricks serverless subnet
        $names = $null
        if ($Query -match 'name in~? \(([^)]*)\)') { $names = [regex]::Matches($Matches[1], "'([^']+)'") | ForEach-Object { $_.Groups[1].Value } }
        foreach ($a in $W.Accounts.Values) {
            if ($names -and ($names -notcontains $a.name)) { continue }
            foreach ($r in $a.rules) {
                $known = $guids -contains (($r -split '/')[2]); $suspect = $r -match '(?i)/resourcegroups/prod-[^/]*-snp-|/virtualnetworks/kaas-vnet/'
                if ($known -or $suspect) { $rows += [pscustomobject]@{ id = $a.id; name = $a.name; location = $a.location; isKnown = $known; isSuspect = $suspect; pe = $a.pe; publicAccess = $a.public; defaultAction = $a.default } }
            }
        }
    } else {
        $names = $null
        if ($Query -match 'name in~? \(([^)]*)\)') { $names = [regex]::Matches($Matches[1], "'([^']+)'") | ForEach-Object { $_.Groups[1].Value } }
        foreach ($a in $W.Accounts.Values) {
            if ($names -and ($names -notcontains $a.name)) { continue }
            $hasLegacy = @($a.rules | Where-Object { $guids -contains (($_ -split '/')[2]) }).Count -gt 0
            if (-not $names -and -not $hasLegacy) { continue }
            if ($names -and $Query -match 'array_length' -and -not $hasLegacy) { continue }   # check-script named query also filters on legacy rules
            $rows += [pscustomobject]@{ id = $a.id; name = $a.name; location = $a.location; pe = $a.pe; rules = $a.rules.Count; publicAccess = $a.public; defaultAction = $a.default }
        }
        if ($Query -notmatch 'summarize') { }
    }
    $skip = 0; if ($SkipToken) { $skip = [int]$SkipToken }
    $resp = [MockGraphResponse]::new()
    foreach ($r in ($rows | Select-Object -Skip $skip -First $First)) { $resp.Add($r) }
    if ($skip + $First -lt $rows.Count) { $resp.SkipToken = [string]($skip + $First) }
    return ,$resp
}

# ---------------------------------------------------------------- deny assignment / NSP configuration on the account
function Get-AzDenyAssignment {
    [CmdletBinding()] param($Scope)
    $n = Get-Name $Scope
    $m = Get-FaultMode "Deny:$n"
    if ($m -eq 'nonterminating') { Write-Error 'AuthorizationFailed: denyAssignments/read'; return }
    if ($m -eq 'throw') { throw 'AuthorizationFailed' }
    if ($W.Accounts[$n].dbfs) { return [pscustomobject]@{ DenyAssignmentName = 'System deny assignment created by Azure Databricks' } }
}
function Get-AzStorageNetworkSecurityPerimeterConfiguration {
    [CmdletBinding()] param($ResourceGroupName, $AccountName, $SubscriptionId)
    $m = Get-FaultMode "Cfg:$AccountName"
    if ($m -eq 'throw') { throw 'Cfg lookup failed' }
    if ($m -eq 'nonterminating') { Write-Error 'Cfg lookup failed'; return }
    if ($m -eq 'statement') { $PSCmdlet.ThrowTerminatingError((New-FaultRecord 'Cfg lookup failed')) }
    $a = $W.Accounts[$AccountName]; if (-not $a.assoc) { return }
    $rules = foreach ($t in $a.assoc.tags) { [pscustomobject]@{ Direction = $(if ($a.assoc.direction) { $a.assoc.direction } else { 'Inbound' }); ServiceTag = @($t); AddressPrefix = @(); Name = 'r' } }
    if ($a.assoc.prefixes) { $rules = @($rules) + [pscustomobject]@{ Direction = 'Inbound'; ServiceTag = @(); AddressPrefix = $a.assoc.prefixes; Name = 'ip' } }
    return [pscustomobject]@{ ProfileName = $a.assoc.profile; ProfileAccessRule = @($rules); ResourceAssociationAccessMode = $a.assoc.mode; ProvisioningState = $(if ($a.assoc.state) { $a.assoc.state } else { 'Succeeded' }) }
}
function Get-AzStorageAccountNetworkRuleSet {
    [CmdletBinding()] param($ResourceGroupName, $Name)
    return [pscustomobject]@{ VirtualNetworkRules = @($W.Accounts[$Name].rules | ForEach-Object { [pscustomobject]@{ VirtualNetworkResourceId = $_ } }) }
}
function Remove-AzStorageAccountNetworkRule {
    [CmdletBinding()] param($ResourceGroupName, $Name, $VirtualNetworkResourceId)
    $W.Calls.Add("Remove-AzStorageAccountNetworkRule:$Name"); Save-World
    if (-not $W.ContainsKey('RemoveCount')) { $W.RemoveCount = @{} }
    $W.RemoveCount[$Name] = 1 + [int]$W.RemoveCount[$Name]
    $at = $W.Faults["RemoveAt:$Name"]
    if ($at -and [int]$at -eq $W.RemoveCount[$Name]) { $PSCmdlet.ThrowTerminatingError((New-FaultRecord 'remove failed')) }
    $m = Get-FaultMode "Remove:$Name"
    if ($m -eq 'statement') { $PSCmdlet.ThrowTerminatingError((New-FaultRecord 'remove failed')) }
    foreach ($id in @($VirtualNetworkResourceId)) { [void]$W.Accounts[$Name].rules.Remove($id) }
    Save-World
}
function Add-AzStorageAccountNetworkRule {
    [CmdletBinding()] param($ResourceGroupName, $Name, $VirtualNetworkResourceId)
    $W.Calls.Add("Add-AzStorageAccountNetworkRule:$Name"); foreach ($id in @($VirtualNetworkResourceId)) { $W.Accounts[$Name].rules.Add($id) }
    Save-World
}

# ---------------------------------------------------------------- resource group / NSP
function Get-AzResourceGroup { [CmdletBinding()] param($Name) foreach ($g in $W.Groups.Keys) { if (-not $Name -or $g -eq $Name) { [pscustomobject]@{ ResourceGroupName = $g } } } }
function New-AzResourceGroup { [CmdletBinding()] param($Name, $Location) $W.Calls.Add("New-AzResourceGroup:$Name"); $W.Groups[$Name] = $true }
function Get-AzNetworkSecurityPerimeter {
    [CmdletBinding()] param($Name, $ResourceGroupName)
    foreach ($n in $W.Perimeters.Keys) { if (-not $Name -or $n -eq $Name) { [pscustomobject]@{ Name = $n; Id = "/nsp/$n" } } }
}
function New-AzNetworkSecurityPerimeter { [CmdletBinding()] param($Name, $ResourceGroupName, $Location) $W.Calls.Add("New-AzNetworkSecurityPerimeter:$Name"); $W.Perimeters[$Name] = @{ profiles = @{} }; [pscustomobject]@{ Name = $Name; Id = "/nsp/$Name" } }
function Get-AzNetworkSecurityPerimeterProfile {
    [CmdletBinding()] param($Name, $ResourceGroupName, $SecurityPerimeterName)
    $p = $W.Perimeters[$SecurityPerimeterName]; if (-not $p) { return }
    foreach ($k in $p.profiles.Keys) { if (-not $Name -or $k -eq $Name) { [pscustomobject]@{ Name = $k; Id = "/nsp/$SecurityPerimeterName/profiles/$k" } } }
}
function New-AzNetworkSecurityPerimeterProfile {
    [CmdletBinding()] param($Name, $SecurityPerimeterName, $ResourceGroupName)
    $W.Calls.Add("New-AzNetworkSecurityPerimeterProfile:$Name"); $W.Perimeters[$SecurityPerimeterName].profiles[$Name] = @{ rules = New-Object System.Collections.Generic.List[object] }
    [pscustomobject]@{ Name = $Name; Id = "/nsp/$SecurityPerimeterName/profiles/$Name" }
}
function Get-AzNetworkSecurityPerimeterAccessRule {
    [CmdletBinding()] param($Name, $ProfileName, $SecurityPerimeterName, $ResourceGroupName)
    $pr = $W.Perimeters[$SecurityPerimeterName].profiles[$ProfileName]; if (-not $pr) { return }
    foreach ($r in $pr.rules) { [pscustomobject]@{ Name = $r.name; Direction = $r.direction; ServiceTag = @($r.tag) } }
}
function New-AzNetworkSecurityPerimeterAccessRule {
    [CmdletBinding()] param($Name, $ProfileName, $SecurityPerimeterName, $ResourceGroupName, $Direction, $ServiceTag)
    $W.Calls.Add("New-AzNetworkSecurityPerimeterAccessRule:$ProfileName/$ServiceTag")
    if ((Get-FaultMode 'AccessRule') -eq 'statement') { $PSCmdlet.ThrowTerminatingError((New-FaultRecord 'access rule create failed')) }
    $W.Perimeters[$SecurityPerimeterName].profiles[$ProfileName].rules.Add(@{ name = $Name; direction = $Direction; tag = $ServiceTag })
}
function New-AzNetworkSecurityPerimeterAssociation {
    [CmdletBinding()] param($Name, $SecurityPerimeterName, $ResourceGroupName, $ProfileId, $PrivateLinkResourceId, $AccessMode)
    $n = Get-Name $PrivateLinkResourceId
    $W.Calls.Add("New-AzNetworkSecurityPerimeterAssociation:$n"); Save-World
    $m = Get-FaultMode @('Assoc', "Assoc:$n")
    if ($m -eq 'statement') { $PSCmdlet.ThrowTerminatingError((New-FaultRecord 'association failed')) }
    if ($m -eq 'nonterminating') { Write-Error 'association failed'; return }
    if ($m -eq 'throw') { throw 'association failed' }
    $pname = ($ProfileId -split '/')[-1]
    $prof = $W.Perimeters[$SecurityPerimeterName].profiles[$pname]
    $tags = @($prof.rules | Where-Object { $_.direction -eq 'Inbound' } | ForEach-Object { $_.tag })
    $W.Accounts[$n].assoc = @{ profile = $pname; mode = $AccessMode; tags = $tags; nsp = $SecurityPerimeterName }
    Save-World
}
function Get-AzNetworkServiceTag {
    [CmdletBinding()] param($Location)
    if ($W.Faults['ServiceTags']) { throw 'service tag list unavailable' }
    return [pscustomobject]@{ Values = @($W.Tags | ForEach-Object { [pscustomobject]@{ Name = $_ } }) }
}

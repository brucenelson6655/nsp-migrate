# Scenario definitions (dot-sourced by Run-One.ps1 and Run-Tests.ps1).

# subnet IDs used by scenarios
$Real1 = "/subscriptions/8453a5d5-9e9e-40c7-87a4-0ab4cc197f48/resourceGroups/prod-eastus2-snp-1-compute-1/providers/Microsoft.Network/virtualNetworks/kaas-vnet/subnets/worker-subnet"
$Real2 = "/subscriptions/23a8c420-c354-43f9-91f5-59d08c6b3dff/resourceGroups/prod-eastus2-snp-1-compute-2/providers/Microsoft.Network/virtualNetworks/kaas-vnet/subnets/worker-subnet"
$Suspect = "/subscriptions/99999999-9999-9999-9999-999999999999/resourceGroups/rg/providers/Microsoft.Network/virtualNetworks/kaas-vnet/subnets/worker-subnet"
$Own   = "/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/corp/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/app"

function Assoc([string]$n) { $W.Accounts[$n].assoc }
function Called([string]$pat) { @($W.Calls | Where-Object { $_ -match $pat }).Count }
function Verdict([bool]$Good, [string]$Detail) { return @{ Good = $Good; Detail = $Detail } }

$MigrateBase = @{ Subscription_Id = 'SUB1'; Resource_Group = 'nsp-rg'; Azure_Region = 'eastus2'; Interactive = $false; Propagation_Wait_Seconds = 0; Verify_Timeout_Seconds = 0 }
$FixedOnlyParams = 'Propagation_Wait_Seconds', 'Verify_Timeout_Seconds'
$Good = @{ profile = 'corp-profile'; mode = 'Learning'; tags = @('AzureDatabricksServerless.EastUS2') }

$S = New-Object System.Collections.Generic.List[hashtable]
function Scn($id, $title, $script, $setup, $params, $check, [string]$only = '') {
    $S.Add(@{ Id = $id; Title = $title; Script = $script; Setup = $setup; Params = $params; Check = $check; Only = $only })
}

# ============================================================ nsp-migrate-script.ps1
$M = 'nsp-migrate-script.ps1'
Scn 'M01' 'baseline: legacy rule, no NSP -> NSP + regional profile + rule + Learning association, legacy rule kept' $M { Add-Account a1 } @{} {
    param($r) $a = Assoc a1
    Verdict ($a -and $a.mode -eq 'Learning' -and $a.profile -eq 'adb-profile-EastUS2' -and $a.tags -contains 'AzureDatabricksServerless.EastUS2' -and $W.Accounts.a1.rules.Count -eq 1) "assoc=$($a.profile)/$($a.mode) rules=$($W.Accounts.a1.rules.Count)" }
Scn 'M02' 'baseline + remove flag: association, then legacy rule removed' $M { Add-Account a1 } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict ((Assoc a1) -and $W.Accounts.a1.rules.Count -eq 0) "assoc=$([bool](Assoc a1)) rules=$($W.Accounts.a1.rules.Count)" }
Scn 'M03' 'association FAILS + remove flag: legacy rules must survive' $M { Add-Account a1; Set-Fault 'Assoc' 'statement' } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict ($W.Accounts.a1.rules.Count -eq 1 -and -not (Assoc a1)) "rules left=$($W.Accounts.a1.rules.Count) removeCalls=$(Called 'Remove-AzStorage') exit=$($r.Exit)" }
Scn 'M04' 'service-tag rule creation FAILS: account must not be associated with an empty profile' $M { Add-Account a1; Set-Fault 'AccessRule' 'statement' } @{} {
    param($r) $a = Assoc a1; Verdict (-not $a) "associated=$([bool]$a) profile=$($a.profile) exit=$($r.Exit)" }
Scn 'M05' 'profile already exists WITHOUT its rule (earlier partial failure): rule must be repaired' $M {
    Add-Account a1; $W.Groups['nsp-rg'] = $true; $W.Perimeters['databricks-nsp'] = @{ profiles = @{ 'adb-profile-EastUS2' = @{ rules = (New-Object System.Collections.Generic.List[object]) } } } } @{} {
    param($r) $a = Assoc a1; Verdict ($a -and $a.tags -contains 'AzureDatabricksServerless.EastUS2') "assoc tags=[$($a.tags -join ',')]" }
Scn 'M06' '250 accounts with legacy rules: all must be processed (Resource Graph pages at 100)' $M { 1..250 | ForEach-Object { Add-Account ("acct{0:d3}" -f $_) } } @{} {
    param($r) $n = @($W.Accounts.Values | Where-Object { $_.assoc }).Count; Verdict ($n -eq 250) "associated $n of 250" }
Scn 'M07' 'Resource Graph query FAILS: must be an error, not "nothing to do"' $M { Add-Account a1; Set-Fault 'Graph' 'nonterminating' } @{} {
    param($r) Verdict ($r.Exit -eq 2 -and $r.Out -notmatch 'no NSP work required') "exit=$($r.Exit); says 'no work required'=$($r.Out -match 'no NSP work required')" }
Scn 'M08' 'deny-assignment lookup FAILS for an account: must not be treated as "not DBFS"' $M { Add-Account a1; Set-Fault 'Deny:a1' 'nonterminating' } @{} {
    param($r) Verdict ((-not (Assoc a1)) -and $r.Exit -eq 2) "associated=$([bool](Assoc a1)) exit=$($r.Exit)" }
Scn 'M09' 'NSP-config lookup THROWS for one account: the other accounts must still be processed' $M { Add-Account a1; Add-Account a2; Set-Fault 'Cfg:a1' 'throw' } @{} {
    param($r) Verdict ([bool](Assoc a2) -and $r.Exit -eq 2) "a2 migrated=$([bool](Assoc a2)) aborted='$($r.Aborted)' exit=$($r.Exit)" }
Scn 'M10' 'already associated with the customer''s own NSP that has NO Databricks rule: must be flagged, not skipped as done' $M {
    Add-Account a1 -Assoc @{ profile = 'corp'; mode = 'Learning'; tags = @(); prefixes = @('203.0.113.0/24') } } @{} {
    param($r) Verdict ($r.Exit -eq 1 -and $r.Out -match 'NOT ready') "exit=$($r.Exit); flagged=$($r.Out -match 'NOT ready')" }
Scn 'M11' 'already associated correctly (legacy rule left), no flags: nothing changes, exit 0' $M {
    Add-Account a1 -Assoc $Good } @{} { param($r) Verdict ((Called 'New-Az|Remove-Az') -eq 0 -and ($r.Exit -eq 0 -or $null -eq $r.Exit)) "calls=$(Called 'New-Az|Remove-Az') exit=$($r.Exit)" }
Scn 'M12' 'already associated correctly + remove flag: leftover legacy rule is removed (original cannot do this)' $M {
    Add-Account a1 -Assoc $Good } @{ Remove_Serverless_ServiceEndpoints = $true } { param($r) Verdict ($W.Accounts.a1.rules.Count -eq 0) "rules left=$($W.Accounts.a1.rules.Count)" }
Scn 'M13' '-Dry_Run_Mode yes must be a dry run' $M { Add-Account a1 } @{ Dry_Run_Mode = 'yes' } {
    param($r) Verdict ((-not (Assoc a1)) -and (Called 'New-Az') -eq 0) "associated=$([bool](Assoc a1)) New-* calls=$(Called 'New-Az')" }
Scn 'M14' '-Dry_Run_Mode 1 must be a dry run' $M { Add-Account a1 } @{ Dry_Run_Mode = '1' } {
    param($r) Verdict ((-not (Assoc a1)) -and (Called 'New-Az') -eq 0) "associated=$([bool](Assoc a1)) New-* calls=$(Called 'New-Az')" }
Scn 'M15' '-Dry_Run_Mode with a nonsense value must be rejected, not run for real' $M { Add-Account a1 } @{ Dry_Run_Mode = 'maybe' } {
    param($r) Verdict ((-not (Assoc a1)) -and (Called 'New-Az') -eq 0) "associated=$([bool](Assoc a1)) New-* calls=$(Called 'New-Az')" }
Scn 'M16' '-Interactive 1 must prompt (answer N = no association)' $M { Add-Account a1; $W.ReadHost = 'N' } @{ Interactive = '1' } {
    param($r) Verdict (($W.Prompts -gt 0) -and -not (Assoc a1)) "prompts=$($W.Prompts) associated=$([bool](Assoc a1))" }
Scn 'M17' 'region southwestus must map to SouthwestUS (not WestUS)' $M { Add-Account a1 -Location 'southwestus' } @{} {
    param($r) $a = Assoc a1; Verdict ($a -and $a.profile -eq 'adb-profile-SouthwestUS' -and $a.tags -contains 'AzureDatabricksServerless.SouthwestUS') "profile=$($a.profile) tags=[$($a.tags -join ',')]" }
Scn 'M18' 'unknown region: must not silently fall back to the all-regions global tag' $M { Add-Account a1 -Location 'mars' } @{} {
    param($r) $a = Assoc a1; Verdict (-not ($a -and $a.tags -contains 'AzureDatabricksServerless')) "profile=$($a.profile) tags=[$($a.tags -join ',')]" }
Scn 'M19' '-Use_Global_Profile true in unattended mode must use the global profile' $M { Add-Account a1 } @{ Use_Global_Profile = $true } {
    param($r) $a = Assoc a1; Verdict ($a -and $a.profile -eq 'adb-profile-global') "profile=$($a.profile)" }
Scn 'M20' 'nothing to migrate (early exit): transcript must be closed' $M { Add-Account a1 -Assoc $Good } @{} {
    param($r) Verdict ($W.TranscriptStarted -eq $W.TranscriptStopped) "transcript started=$($W.TranscriptStarted) stopped=$($W.TranscriptStopped)" }
Scn 'M21' 'remove flag: only Databricks serverless rules removed, customer''s own subnet rule kept' $M {
    Add-Account a1 -Rules @($Real1, $Own, $Real2) } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict (($W.Accounts.a1.rules.Count -eq 1) -and ($W.Accounts.a1.rules[0] -eq $Own)) "rules left=[$($W.Accounts.a1.rules.Count)]" }
Scn 'M22' 'second removal fails: first removed rule is restored (fixed only)' $M { Add-Account a1 -Rules @($Real1, $Real2); Set-Fault 'RemoveAt:a1' '2' } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict ($W.Accounts.a1.rules.Count -eq 2 -and $r.Exit -eq 2) "rules=$($W.Accounts.a1.rules.Count) exit=$($r.Exit)" } 'fixed'
Scn 'M23' 'account name with KQL injection characters is rejected (fixed only)' $M { Add-Account a1 } @{ Storage_Account_Names = "a1' | take 1 //" } {
    param($r) Verdict ($r.Exit -eq 2 -and -not (Assoc a1) -and $r.Out -match 'not a valid storage account name') "exit=$($r.Exit)" } 'fixed'
Scn 'M24' 'live service-tag list unavailable: falls back to the built-in list and still migrates (fixed only)' $M { Add-Account a1; Set-Fault 'ServiceTags' 'throw' } @{} {
    param($r) Verdict ([bool](Assoc a1)) "associated=$([bool](Assoc a1))" } 'fixed'
Scn 'M25' 'DBFS account (deny assignment) is never touched' $M { Add-Account a1 -Dbfs; Add-Account a2 } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict ((-not (Assoc a1)) -and $W.Accounts.a1.rules.Count -eq 1 -and [bool](Assoc a2)) "dbfs assoc=$([bool](Assoc a1)) rules=$($W.Accounts.a1.rules.Count)" }

Scn 'M26' 'associated correctly but public access is SecuredByPerimeter + remove flag: must be flagged, legacy rule kept' $M {
    Add-Account a1 -Assoc $Good -Public 'SecuredByPerimeter' } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict ($r.Exit -eq 1 -and $r.Out -match 'NOT ready' -and $W.Accounts.a1.rules.Count -eq 1) "exit=$($r.Exit) flagged=$($r.Out -match 'NOT ready') rules=$($W.Accounts.a1.rules.Count)" }
Scn 'M27' 'legacy rule but firewall default is Allow (rule has no effect): no change needed' $M { Add-Account a1 -Default 'Allow' } @{} {
    param($r) Verdict (-not (Assoc a1)) "associated=$([bool](Assoc a1))" }
Scn 'M28' 'legacy rule but public access is Disabled (Private Link only): no change needed' $M { Add-Account a1 -Public 'Disabled' } @{} {
    param($r) Verdict (-not (Assoc a1)) "associated=$([bool](Assoc a1))" }
Scn 'M29' 'Databricks-looking subnet from an unlisted subscription: reported for review, never touched' $M { Add-Account a1 -Rules @($Suspect) } @{ Remove_Serverless_ServiceEndpoints = $true } {
    param($r) Verdict ((-not (Assoc a1)) -and $W.Accounts.a1.rules.Count -eq 1 -and $r.Out -match 'REVIEW') "associated=$([bool](Assoc a1)) rules=$($W.Accounts.a1.rules.Count) reported=$($r.Out -match 'REVIEW')" }

# ============================================================ nsp-check.ps1
$C = 'nsp-check.ps1'; $CheckBase = @{ Subscription_Id = 'SUB1' }
Scn 'C01' 'check: 250 accounts with legacy rules are all reported' $C { 1..250 | ForEach-Object { Add-Account ("acct{0:d3}" -f $_) } } @{} {
    param($r) Verdict ($r.Out -match '(Found|Result for) 250 ') "reports 250: $($r.Out -match '(Found|Result for) 250 ')" }
Scn 'C02' 'check: Resource Graph FAILS -> error, never "no NSP work required"' $C { Add-Account a1; Set-Fault 'Graph' 'nonterminating' } @{} {
    param($r) Verdict ($r.Exit -eq 2 -and $r.Out -notmatch 'no NSP work required') "exit=$($r.Exit); says no work=$($r.Out -match 'no NSP work required')" }
Scn 'C03' 'check: deny-assignment lookup fails -> account reported UNKNOWN_ERROR' $C { Add-Account a1; Set-Fault 'Deny:a1' 'nonterminating' } @{} {
    param($r) Verdict ($r.Out -match 'UNKNOWN_ERROR' -and $r.Exit -eq 2) "UNKNOWN_ERROR shown=$($r.Out -match 'UNKNOWN_ERROR') exit=$($r.Exit)" }
Scn 'C04' 'check: associated with an NSP that has no Databricks rule -> flagged UNSAFE_NO_TAG' $C {
    Add-Account a1 -Assoc @{ profile = 'corp'; mode = 'Learning'; tags = @(); prefixes = @('203.0.113.0/24') } } @{} {
    param($r) Verdict ($r.Out -match 'UNSAFE_NO_TAG' -and $r.Exit -eq 1) "flagged=$($r.Out -match 'UNSAFE_NO_TAG') exit=$($r.Exit)" }
Scn 'C05' 'check: correctly associated, legacy rule left -> not an error' $C { Add-Account a1 -Assoc $Good } @{} {
    param($r) Verdict ($r.Out -notmatch 'NOT_MIGRATED|UNSAFE|UNKNOWN_ERROR' -and ($r.Exit -eq 0 -or $null -eq $r.Exit)) "exit=$($r.Exit)" }
Scn 'C06' 'check: private endpoint connections are called out' $C { Add-Account a1 -PE 2 } @{} {
    param($r) Verdict ($r.Out -match 'private endpoint') "mentions private endpoint=$($r.Out -match 'private endpoint')" }
Scn 'C07' 'check: nothing to report -> transcript closed' $C { Add-Account a1 -Assoc $Good } @{} {
    param($r) Verdict ($W.TranscriptStarted -eq $W.TranscriptStopped) "started=$($W.TranscriptStarted) stopped=$($W.TranscriptStopped)" }
Scn 'C08' 'check: exit code 1 when an account still needs migration (fixed only)' $C { Add-Account a1 } @{} {
    param($r) Verdict ($r.Exit -eq 1 -and $r.Out -match 'NOT_MIGRATED') "exit=$($r.Exit)" } 'fixed'
Scn 'C09' 'check: wrong-region tag only -> flagged WARN_REGION_MISMATCH' $C {
    Add-Account a1 -Assoc @{ profile = 'p'; mode = 'Learning'; tags = @('AzureDatabricksServerless.WestEurope') } } @{} {
    param($r) Verdict ($r.Out -match 'WARN_REGION_MISMATCH') "flagged=$($r.Out -match 'WARN_REGION_MISMATCH')" }
Scn 'C10' 'check: associated but public access SecuredByPerimeter -> UNSAFE_SECURED_BY_PERIMETER, exit 1' $C { Add-Account a1 -Assoc $Good -Public 'SecuredByPerimeter' } @{} {
    param($r) Verdict ($r.Out -match 'UNSAFE_SECURED_BY_PERIMETER' -and $r.Exit -eq 1) "flagged=$($r.Out -match 'UNSAFE_SECURED_BY_PERIMETER') exit=$($r.Exit)" }
Scn 'C11' 'check: legacy rule but firewall default Allow -> INFO_RULES_INERT, exit 0' $C { Add-Account a1 -Default 'Allow' } @{} {
    param($r) Verdict ($r.Out -match 'INFO_RULES_INERT' -and $r.Exit -eq 0) "inert shown=$($r.Out -match 'INFO_RULES_INERT') exit=$($r.Exit)" }
Scn 'C12' 'check: Databricks-looking subnet from an unlisted subscription -> REVIEW_UNKNOWN_SUBNET' $C { Add-Account a1 -Rules @($Suspect) } @{} {
    param($r) Verdict ($r.Out -match 'REVIEW_UNKNOWN_SUBNET') "reported=$($r.Out -match 'REVIEW_UNKNOWN_SUBNET')" }

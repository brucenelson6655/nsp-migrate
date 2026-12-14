# Tests for `nsp-migrate-script.ps1` and `nsp-check.ps1`

This directory holds a regression suite that runs the PowerShell scripts against an in-memory mock of the Azure cmdlets
(Resource Graph, NSP, storage NSP configuration, deny assignments). It compares the scripts **before** the hardening change
(`baseline/`, the scripts as of commit `61b7cc3`) with the current ones in the repository root.

## Results

| | Baseline | Current |
|---|---|---|
| Scenarios behaving correctly (37 applicable) | 7 | **37 of 37** |
| New-capability scenarios (4, no baseline equivalent) | n/a | 4 of 4 |
| Cmdlet and parameter names checked against the installed Az modules | pass | pass (0 problems) |

The scripts were also run against real Azure (see "Live verification" below).

## Run

Requires PowerShell 7+. The mock replaces the Az cmdlets, so no Azure sign-in and no Az modules are needed for the suite.

```powershell
cd tests/powershell
pwsh -NoProfile -File Run-Tests.ps1                      # all scenarios, baseline vs current (about 30 s)
pwsh -NoProfile -File Run-Tests.ps1 -Only M03,M04        # a subset
pwsh -NoProfile -File Run-Tests.ps1 -ResultsFile out.json  # also write machine-readable results
# optional: check every Az cmdlet/parameter used against the modules installed locally (needs Az.* modules)
pwsh -NoProfile -File Test-CmdletSignatures.ps1 ../../nsp-migrate-script.ps1 ../../nsp-check.ps1
```

`Run-Tests.ps1` exits 1 if any scenario fails against the current scripts.

Each scenario runs in its own `pwsh` process, as a top-level script with no enclosing `try/catch`. This matters: PowerShell
has three kinds of errors (non-terminating, statement-terminating, script-halting) and an outer `try/catch` changes how the
script behaves, which hid two of the defects below while the harness was being built.

Files: `MockAzure.ps1` (the fake Azure, with fault injection), `Scenarios.ps1` (scenario definitions and pass/fail checks),
`Run-One.ps1` / `Run-Tests.ps1` (runners), `Test-CmdletSignatures.ps1` (AST check of cmdlet and parameter names),
`baseline/` (the original scripts, kept only for A/B comparison).

## Defects found in the baseline scripts

Each was reproduced, either in the mock or by probing PowerShell and the Az cmdlets directly.

| # | Defect | Scenario |
|---|---|---|
| 1 | **A failed association still removes the legacy rules.** `New-AzNetworkSecurityPerimeterAssociation` raises a statement-terminating error, the script continues, prints "Associated ...", then runs the removal. With `-Remove_Serverless_ServiceEndpoints`, a transient failure or missing permission can leave an account with neither access path. | M03 |
| 2 | **`-Dry_Run_Mode yes` / `1` / `Y` make real changes.** The parameters are untyped and only the string `true` counts as true. | M13-M15 |
| 3 | **`-Interactive 1` / `yes` runs unattended** (no prompts). | M16 |
| 4 | **Only the first 100 accounts are processed.** `Search-AzGraph` returns 100 rows by default (maximum 1000) and `SkipToken` is ignored. | M06, C01 |
| 5 | **A failed Resource Graph query reads as "No Storage Accounts matched, no NSP work required."** | M07, C02 |
| 6 | **A failed deny-assignment lookup means "not DBFS"** (`-ErrorAction SilentlyContinue`), so the account would be treated as customer storage. | M08, C03 |
| 7 | **Any NSP association counts as migrated.** An account in a customer's own NSP with no Databricks rule, or only another region's tag, is skipped as "already associated". | M10, C04, C09 |
| 8 | **A profile that exists without its rule is reused**, and a failed rule creation is ignored, so accounts get associated with a profile that allows nothing. | M04, M05 |
| 9 | **`southwestus` maps to `WestUS`** (the region matcher takes the last substring match). Of 76 listed regions, 1 is wrong. | M17 |
| 10 | **An unknown region silently gets the global tag**, which allows Databricks in every region. | M18 |
| 11 | **One failing lookup aborts the whole run** (`Get-AzStorageNetworkSecurityPerimeterConfiguration` is script-halting). | M09 |
| 12 | **`-Use_Global_Profile true` is ignored in unattended mode**, contrary to the README. | M19 |
| 13 | **An early exit leaves the transcript open** (both scripts). | M20, C07 |
| 14 | **Leftover legacy rules can only be removed on the first run.** Once an account is associated it is skipped, so the removal flag never applies to it. | M12 |
| 15 | Smaller: named mode skips the legacy-rule filter in `nsp-migrate-script.ps1` but not in `nsp-check.ps1`; no exit codes; account names are pasted into the KQL unvalidated; the removal query has no subscription scope. | M23 |

## What changed

- Boolean parameters are validated: `true/false/1/0/yes/no`; anything else is an error.
- Resource Graph is paged (1000 per page with `SkipToken`). A failed query is an error (exit 2).
- Lookups are fail-closed: a failed deny-assignment or NSP lookup skips that account and reports an error; other accounts still run.
- "Already associated" is classified (OK, no Databricks rule, wrong region, enforced mode, still provisioning). Anything but OK is listed as manual action (exit 1). An account can be in only one NSP, so the script does not add a second one.
- The profile and its rule are checked separately. A profile missing its rule is repaired, and the rule must be readable afterwards.
- Legacy rules are removed only after the association is re-read and verified, after a wait (`-Propagation_Wait_Seconds`, default 60; there is no documented propagation SLA, so this is a conservative guess). If a removal fails, rules already removed are restored. Removal now also applies to accounts migrated earlier.
- Exact region-to-tag matching against the live `AzureDatabricksServerless.*` list (built-in list as fallback). An unknown region is not associated unless `-Use_Global_Profile true`.
- Inert rules (firewall default action Allow, or public access Disabled) are skipped. Public access `SecuredByPerimeter` is reported as manual action and blocks cleanup, because Microsoft documents that it breaks Unity Catalog external locations. Subnet rules that look like Databricks serverless (`prod-*-snp-*` resource group or `kaas-vnet`) but come from a subscription that is not in the known list are reported for review and never removed.
- Per-account error handling, transcript always closed, exit codes 0 (clean) / 1 (manual action) / 2 (errors), and a summary table.
- `nsp-check.ps1` reports a status per account (see its header) and returns exit codes.

New parameters: `-Propagation_Wait_Seconds` and `-Verify_Timeout_Seconds` on `nsp-migrate-script.ps1`. All existing parameters and defaults are unchanged.

## Scenarios

`Original` is the baseline script, `Current` is the script in the repository root.

| ID | Scenario | Original | Current |
|---|---|---|---|
| M01 | baseline migration, legacy rule kept | ok | pass |
| M02 | baseline with removal | ok | pass |
| M03 | association fails, removal flag set | **DEFECT** (rule removed) | pass |
| M04 | rule creation fails | **DEFECT** (associated with empty profile) | pass |
| M05 | profile exists without rule | **DEFECT** | pass |
| M06 | 250 accounts | **DEFECT** (100 processed) | pass |
| M07 | Graph query fails | **DEFECT** ("no work required") | pass |
| M08 | deny lookup fails | **DEFECT** (fails open) | pass |
| M09 | one account's lookup throws | **DEFECT** (run aborted) | pass |
| M10 | associated with an NSP lacking the tag | **DEFECT** (skipped as done) | pass |
| M11 | associated correctly, no flags | ok | pass |
| M12 | associated correctly + removal flag | **DEFECT** (cannot clean up) | pass |
| M13-M15 | `-Dry_Run_Mode yes` / `1` / `maybe` | **DEFECT** (real run) | pass |
| M16 | `-Interactive 1` | **DEFECT** (unattended) | pass |
| M17 | region southwestus | **DEFECT** (WestUS) | pass |
| M18 | unknown region | **DEFECT** (global tag) | pass |
| M19 | `-Use_Global_Profile` unattended | **DEFECT** (ignored) | pass |
| M20 | early exit | **DEFECT** (transcript open) | pass |
| M21 | removal keeps the customer's own subnet rule | ok | pass |
| M22 | second removal fails | n/a | pass (rule restored) |
| M23 | injected account name | n/a | pass (rejected) |
| M24 | live tag list unavailable | n/a | pass (fallback) |
| M25 | DBFS account untouched | ok | pass |
| C01-C09 | `nsp-check`: 250 accounts, Graph/lookup failures, unsafe association, region mismatch, private endpoint note, transcript, exit codes | 3 ok, 5 **DEFECT**, 1 n/a | 9 pass |
| M26-M29, C10-C12 | `SecuredByPerimeter` flagged and not cleaned up; inert rules not migrated; unlisted Databricks-looking subnet reported and never touched; same three in `nsp-check` | all **DEFECT** (not handled) | all pass |

Totals: baseline 7 correct and 30 defective of 37 applicable scenarios; current 41 of 41 (including the 4 new-capability scenarios).

## Live verification

The mock cannot show service-side behavior, so the scripts were also run against a real Azure subscription (PowerShell 7.4 on Linux, Az.Accounts 5.5, Az.ResourceGraph 1.3, Az.Storage 9.8, Az.Resources 10.2, Az.Network 8.6)
with 11 storage accounts in eastus and eastus2 covering each state: legacy rule only, migrated with leftover rule, associated without the tag, region mismatch, enforced mode, `SecuredByPerimeter`,
inert rules (default action Allow / public access Disabled), an unlisted `kaas-vnet` subnet, and a private endpoint. After every step the account state was read back with independent `az` calls, not through the scripts under test.

| # | Run | Result |
|---|---|---|
| L0 | current `nsp-check.ps1`, whole subscription | all 11 accounts classified identically to an independent Azure CLI scanner. Exit 1. |
| L0 | baseline `nsp-check.ps1`, same subscription | skips 6 accounts as "already associated" (including the unsafe ones), flags the two inert accounts as needing migration, cannot see the unlisted subnet |
| L1 | current migrate, no names, `-Dry_Run_Mode yes` and removal flag | no change anywhere; accounts sorted into migrate / migrated / manual / warning / inert / review; exit 1 |
| L2 | current, real run, default flags | associated in Learning mode with `AzureDatabricksServerless.<Region>`; legacy rule kept; exit 0 |
| L3 | current, account with a private endpoint, removal flag | associated, verified, waited 20 s, then legacy rule removed; association intact |
| L4 | current, unsafe accounts with the removal flag | reported as manual action, nothing changed, exit 1 |
| L5 | current, rerun on a migrated account | "already migrated"; no change; exit 0 |
| L6 | current, account migrated earlier, removal flag | leftover rule removed (the baseline cannot do this) |
| L7 | current, removal flag, NSP name invalid so the NSP cannot be created | error logged, legacy rule **kept**, exit 2 |
| L8 | **baseline**, same injected failure | prints "Associated ... with NSP ..." and then **removes the legacy rule**; nothing was associated |
| L9 | **baseline**, `-Dry_Run_Mode yes` | makes a **real association** |

The first revision of the fix agreed with the mock but not with Azure on three accounts, because the mock had no public-access, firewall-default or rule-pattern data: `SecuredByPerimeter` was missed, inert rules were flagged as not migrated, and the unlisted `kaas-vnet` subnet went undetected. All three were fixed, added as scenarios (M26-M29, C10-C12), and re-verified live.

## Limits

- The Azure service itself is simulated in the suite. Live coverage was one subscription in two regions: real propagation delay was only sampled (20 s waits worked), and permission failures and throttling were not seen.
- Windows PowerShell 5.1 and Azure Cloud Shell were not tested; only PowerShell 7.4 on Linux.
- Sovereign clouds, cross-region storage, and an NSP in another subscription are not covered.
- The list of Databricks serverless subscription IDs is still hard-coded in both scripts (unchanged from before). New subscriptions will be missed until the list is updated, although subnet rules matching the Databricks naming pattern are now flagged for review.
- The Python port (`nsp-migrate-python.pl`) was read but not re-run. By reading, it appears to share several of the defects above: the `southwestus` mapping, the global-tag fallback, any-association-is-done, reusing a profile without its rule, and removal without verification. It does not continue after a failed CLI call and it pages Resource Graph results. It is not changed by this PR.

## nsp-check.ps1 — NSP Migration Pre-Check Script

This script identifies Azure Storage Accounts with Databricks subnet IDs allowlisted in resource firewalls, that should be migrated to a Network Security Perimeter (NSP). It produces a report of storage accounts where action is required, without making any changes. This makes it safe to run as a discovery/planning step before executing the full migration.

The script will check whether the storage account flagged for migration is using private endpoints. If private endpoints are found, you will need to check whether having both private endpoints and service endpoints was intended, and ensure that the private endpoint is to route traffic from Databricks

_Having both types of endpoints is technically OK, but using service endpoints diminishes value of securing the storage with private endpoints._

All actions are logged to a timestamped log file (`nsp-migrate-log_<timestamp>.log`) in the script's directory.

---

### How It Works 

1. Connects to the specified Azure subscription.
2. Queries Azure Resource Graph (paged, so more than 100 accounts are handled) for Storage Accounts with VNet ACL rules pointing to Databricks serverless subnet IDs.
3. Skips DBFS (workspace default storage) accounts. Accounts that already have an NSP association are **checked**, not skipped: the association's profile must contain an inbound `AzureDatabricksServerless` (or matching regional) service tag.
4. Checks identified Storage Accounts for private endpoint connections and includes warnings in the report if any are found.
5. Prints a status per account and returns an exit code.

| Status | Meaning |
|---|---|
| `NOT_MIGRATED` | legacy serverless subnet rule and no NSP association |
| `UNSAFE_NO_TAG` | in an NSP whose profile has no inbound `AzureDatabricksServerless` rule |
| `UNSAFE_SECURED_BY_PERIMETER` | associated, but public network access is "Secured by perimeter" (breaks serverless access to Unity Catalog external locations) |
| `WARN_REGION_MISMATCH` | profile only allows other regions' tags |
| `WARN_ENFORCED` / `WARN_PENDING` | NSP in enforced mode (transition mode is recommended) / association still provisioning |
| `INFO_RULES_INERT` | legacy rules exist but have no effect (firewall default Allow, or public access Disabled) |
| `REVIEW_UNKNOWN_SUBNET` | subnet rule looks like Databricks serverless but its subscription is not in the script's list; confirm before removing |
| `OK_LEFTOVER` | migrated correctly; legacy subnet rules are still present (cleanup optional) |
| `DBFS_MANAGED` | Databricks-managed workspace storage, skipped |
| `UNKNOWN_ERROR` | a lookup failed; the account was **not** evaluated |

Exit code: `0` nothing to do (warnings do not fail), `1` action needed (`NOT_MIGRATED`, `UNSAFE_*`), `2` errors.


---

### Prerequisites

- [Azure PowerShell](https://learn.microsoft.com/en-us/powershell/azure/install-azure-powershell) (`Az` module)
- `Az.ResourceGraph` module (`Install-Module -Name Az.ResourceGraph`)
- Contributor or Owner access on the target subscription

---

### Parameters

| Parameter | Required | Description |
|---|---|---|
| `Subscription_Id` | Yes | The Azure Subscription ID to evaluate. |
| `Storage_Account_Names` | No | Array of specific Storage Account names to target. If omitted, all eligible Storage Accounts in the subscription are evaluated. |

---

### Examples

**Scan all Storage Accounts in a subscription:**
```powershell
./nsp-check.ps1 -Subscription_Id "12345678-1234-1234-1234-123456789012"
```

**Scan specific Storage Accounts:**
```powershell
./nsp-check.ps1 -Subscription_Id "12345678-1234-1234-1234-123456789012" -Storage_Account_Names "storageaccount1","storageaccount2"
```

### Python version

The equivalent Python implementation is [`nsp-check-python.pl`](./nsp-check-python.pl). It uses Azure CLI for authentication and Azure operations; Python 3.9+ and the `resource-graph` Azure CLI extension are required. Sign in with `az login` and ensure the target subscription is accessible before running it.

The `.pl` filename contains Python code, so invoke it with Python:

```sh
python3 ./nsp-check-python.pl \
  --subscription-id "12345678-1234-1234-1234-123456789012"
```

To scan specific Storage Accounts, use comma-separated or space-separated names:

```sh
python3 ./nsp-check-python.pl \
  --subscription-id "12345678-1234-1234-1234-123456789012" \
  --storage-account-names storageaccount1,storageaccount2
```

---

### Output

The script prints a summary of Storage Accounts that:
- Have VNet ACL rules pointing to Databricks serverless subnets
- Are **not** DBFS (workspace default storage)
- Are **not** already associated with an NSP

The report may include warnings for Storage Accounts with private endpoint connections, recommending manual review of the private endpoints and resource firewall.

Example output:
```
Found 3 Storage Accounts with Databricks VNet ACLs and not yet associated with NSP.
The following Storage Accounts were identified for migration:

- mystorageaccount1 Resource Group: my-rg Location: eastus
- mystorageaccount2 Resource Group: my-rg Location: westus2
- mystorageaccount3 Resource Group: another-rg Location: eastus
```

If no accounts require migration:
```
No Storage Accounts matched, no NSP work required.
```

---

### Next Steps

Once you have identified the Storage Accounts requiring migration, use [`nsp-migrate-script.ps1`](./README.md) to associate them with a Network Security Perimeter.

---

###### created by: Bruce Nelson, Databricks

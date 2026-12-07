#!/usr/bin/env python3
"""Migrate Databricks serverless Storage Account rules to an Azure NSP."""

from __future__ import annotations

import argparse
import json
import logging
import shutil
import subprocess
import sys
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from urllib.parse import quote


SERVERLESS_SUBNET_IDS = (
    "8453a5d5-9e9e-40c7-87a4-0ab4cc197f48",
    "31ef391b-7908-48ec-8c74-e432113b607b",
    "6c0d042c-6733-4420-a3cc-4175d0439b29",
    "23a8c420-c354-43f9-91f5-59d08c6b3dff",
    "9d5fffc7-7640-44a1-ba2b-f77ada7731d4",
    "56beece1-dbc8-40ca-8520-e1d514fb2ccc",
    "653c13e3-a85b-449b-9d14-e3e9c4b0d391",
    "b96a1dc5-559f-4249-a30c-5b5a98023c45",
    "b4f59749-ad17-4573-95ef-cc4c63a45bdf",
    "d31d7397-093d-4cc4-abd6-28b426c0c882",
    "d4a2f931-8db7-49ba-a9ea-18016369fbcb",
    "60baf026-ba3d-4d3d-a247-83c4e16439b7",
    "41a3b376-d525-4439-bd68-0d601a09e702",
    "6e628db8-cfec-4cd9-9b3c-789331b89103",
    "c10cf0cd-8008-4327-9402-46aa2337a1c9",
    "87ff4ec0-9212-4ce0-880d-1b479c031b8e",
)

AZURE_LOCATIONS = (
    "AustraliaCentral", "AustraliaCentral2", "AustraliaEast",
    "AustraliaSoutheast", "AustriaEast", "BelgiumCentral", "BrazilSouth",
    "BrazilSoutheast", "CanadaCentral", "CanadaEast", "CentralIndia",
    "CentralUS", "CentralUSEUAP", "ChileCentral", "DenmarkEast", "EastAsia",
    "EastUS", "EastUS2", "EastUS2EUAP", "EastUS3", "FranceCentral",
    "FranceSouth", "GermanyNorth", "GermanyWestCentral", "IndiaSouthCentral",
    "IndonesiaCentral", "IsraelCentral", "IsraelNorthwest", "ItalyNorth",
    "JapanEast", "JapanWest", "JioIndiaCentral", "JioIndiaWest",
    "KoreaCentral", "KoreaSouth", "MalaysiaSouth", "MalaysiaWest",
    "MexicoCentral", "NewZealandNorth", "NorthCentralUS", "NortheastUS5",
    "NorthEurope", "NorwayEast", "NorwayWest", "PolandCentral",
    "QatarCentral", "SaudiArabiaEast", "SouthAfricaNorth", "SouthAfricaWest",
    "SouthCentralUS", "SouthCentralUS2", "SoutheastAsia", "SoutheastAsia3",
    "SoutheastUS", "SoutheastUS3", "SoutheastUS5", "SouthIndia",
    "SouthwestUS", "SpainCentral", "SwedenCentral", "SwedenSouth",
    "SwitzerlandNorth", "SwitzerlandWest", "TaiwanNorth", "TaiwanNorthwest",
    "UAECentral", "UAENorth", "UKSouth", "UKWest", "WestCentralUS",
    "WestCentralUSFRE", "WestEurope", "WestIndia", "WestUS", "WestUS2",
    "WestUS3",
)

## NSP_API, STORAGE_API, RG_API, DENY_API, ARG_API = "2024-07-01", "2023-05-01", "2021-04-01", "2022-04-01", "2022-10-01"

STORAGE_CONFIG_API_VERSION = "2023-05-01"
DENY_ASSIGNMENT_API_VERSION = "2022-04-01"
NSP_API_VERSION = "2024-07-01"

LOGGER = logging.getLogger("nsp-migrate")


class AzureCliError(RuntimeError):
    """Raised when an Azure CLI command fails."""


@dataclass
class StorageAccount:
    name: str
    resource_id: str
    resource_group: str
    location: str
    profile_name: str
    profile_id: str
    service_tag: str
    profile_location: str
    remove_endpoints: bool


def configure_logging() -> Path:
    timestamp = datetime.now().astimezone().strftime("%Y%m%d_%H%M%S")
    log_path = Path(__file__).resolve().parent / f"nsp-migrate-log_{timestamp}.log"
    LOGGER.setLevel(logging.INFO)
    formatter = logging.Formatter("%(asctime)s %(levelname)s %(message)s")
    console = logging.StreamHandler()
    console.setFormatter(formatter)
    file_handler = logging.FileHandler(log_path, encoding="utf-8")
    file_handler.setFormatter(formatter)
    LOGGER.addHandler(console)
    LOGGER.addHandler(file_handler)
    return log_path


def run_az(
    *arguments: str,
    subscription: str | None = None,
    json_output: bool = True,
):
    command = [
        "az", *arguments, "--only-show-errors",
        "--output", "json" if json_output else "none",
    ]
    if subscription:
        command.extend(["--subscription", subscription])
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        raise AzureCliError(
            f"Azure CLI command failed ({' '.join(command[:3])}): {detail}"
        )
    if not json_output:
        return None
    if not result.stdout.strip():
        return None
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise AzureCliError(
            f"Azure CLI returned invalid JSON for {' '.join(command[:3])}: "
            f"{error}"
        ) from error


def arm_list(url: str, subscription: str) -> list[dict]:
    records = []
    while url:
        response = run_az(
            "rest", "--method", "get", "--url", url,
            subscription=subscription,
        )
        records.extend(response.get("value", []))
        url = response.get("nextLink", "")
    return records


def normalize_location(location: str) -> str:
    normalized = "global"
    for candidate in AZURE_LOCATIONS:
        if candidate.lower() in location.lower():
            normalized = candidate
    return normalized


def resource_group_and_name(resource_id: str) -> tuple[str, str]:
    parts = resource_id.strip("/").split("/")
    try:
        provider_index = next(
            index for index, part in enumerate(parts)
            if part.lower() == "providers"
            and parts[index + 1].lower() == "microsoft.storage"
            and parts[index + 2].lower() == "storageaccounts"
        )
        resource_group = parts[provider_index - 1]
        account_name = parts[provider_index + 3]
    except (StopIteration, IndexError) as error:
        raise ValueError(f"Unexpected Storage Account resource ID: {resource_id}") from error
    return resource_group, account_name


def parse_storage_names(raw_names: list[str] | None) -> list[str]:
    if not raw_names:
        return []
    return [
        name.strip()
        for value in raw_names
        for name in value.split(",")
        if name.strip()
    ]


def build_storage_query(storage_names: list[str]) -> str:
    if storage_names:
        names = ", ".join(
            "'" + name.replace("'", "''") + "'" for name in storage_names
        )
        return (
            "resources "
            "| where type =~ 'microsoft.storage/storageaccounts' "
            f"| where name in ({names}) "
            "| project name, id, location "
            "| summarize by id, name, location"
        )
    subnet_ids = ", ".join(f'"{item}"' for item in SERVERLESS_SUBNET_IDS)
    return (
        "resources "
        "| where type =~ 'microsoft.storage/storageaccounts' "
        "| where array_length(properties.networkAcls.virtualNetworkRules) > 0 "
        "| mv-expand vnr = properties.networkAcls.virtualNetworkRules "
        f"| where vnr.id has_any (dynamic([{subnet_ids}])) "
        "| project name, id, location "
        "| summarize by id, name, location"
    )


def query_resource_graph(query: str, subscription: str) -> list[dict]:
    results = []
    skip_token = None
    while True:
        arguments = [
            "graph", "query", "--graph-query", query,
            "--subscriptions", subscription, "--first", "1000",
        ]
        if skip_token:
            arguments.extend(["--skip-token", skip_token])
        page = run_az(*arguments, subscription=subscription)
        results.extend(page.get("data", []))
        skip_token = page.get("$skipToken") or page.get("skipToken")
        if not skip_token:
            return results


def has_deny_assignment(resource_id: str, subscription: str) -> bool:
    url = (
        f"{resource_id}/providers/Microsoft.Authorization/denyAssignments"
        f"?api-version={DENY_ASSIGNMENT_API_VERSION}&$filter={quote('atScope()')}"
    )
    return bool(arm_list(url, subscription))


def has_nsp_configuration(resource_id: str, subscription: str) -> bool:
    url = (
        f"{resource_id}/networkSecurityPerimeterConfigurations"
        f"?api-version={STORAGE_CONFIG_API_VERSION}"
    )
    return bool(arm_list(url, subscription))


def get_serverless_vnet_rules(
    account_name: str, subscription: str
) -> list[dict]:
    escaped_name = account_name.replace("'", "''")
    subnet_ids = ", ".join(f'"{item}"' for item in SERVERLESS_SUBNET_IDS)
    query = (
        "resources "
        "| where type =~ 'microsoft.storage/storageaccounts' "
        f"| where name =~ '{escaped_name}' "
        "| where array_length(properties.networkAcls.virtualNetworkRules) > 0 "
        "| mv-expand vnr = properties.networkAcls.virtualNetworkRules "
        f"| where vnr.id has_any (dynamic([{subnet_ids}])) "
        "| project id, vnetRuleId = tostring(vnr.id) "
        "| summarize by id, vnetRuleId"
    )
    return query_resource_graph(query, subscription)


def ask(prompt: str, default: str) -> str:
    try:
        response = input(f"{prompt} [default: {default}] ").strip()
    except EOFError as error:
        raise RuntimeError("Interactive mode requires a terminal.") from error
    return response or default


def ensure_cli_prerequisites(subscription: str) -> None:
    if shutil.which("az") is None:
        raise AzureCliError(
            "Azure CLI ('az') was not found. Install Azure CLI and sign in first."
        )
    run_az("account", "show", subscription=subscription)
    for extension in ("resource-graph", "nsp"):
        run_az("extension", "show", "--name", extension)


def ensure_resource_group(resource_group: str, location: str, subscription: str):
    groups = run_az("group", "list", subscription=subscription)
    if any(group.get("name", "").lower() == resource_group.lower() for group in groups):
        LOGGER.info("Resource group '%s' already exists.", resource_group)
        return
    LOGGER.info("Creating resource group '%s' in '%s'.", resource_group, location)
    run_az(
        "group", "create", "--name", resource_group, "--location", location,
        subscription=subscription,
    )


def ensure_nsp_and_profiles(
    args: argparse.Namespace, locations: list[str], subscription: str
) -> str:
    ensure_resource_group(args.resource_group, args.azure_region, subscription)
    perimeters = run_az(
        "network", "perimeter", "list", "--resource-group", args.resource_group,
        subscription=subscription,
    )
    perimeter = next(
        (
            item for item in perimeters
            if item.get("name", "").lower() == args.nsp_name.lower()
        ),
        None,
    )
    if perimeter is None:
        LOGGER.info("Creating Network Security Perimeter '%s'.", args.nsp_name)
        perimeter = run_az(
            "network", "perimeter", "create", "--name", args.nsp_name,
            "--resource-group", args.resource_group, "--location",
            args.azure_region, subscription=subscription,
        )
    perimeter_id = perimeter.get("id")
    if not perimeter_id:
        raise AzureCliError("The NSP response did not contain its resource ID.")

    profile_locations = ["global", *locations]
    profiles = run_az(
        "network", "perimeter", "profile", "list",
        "--perimeter-name", args.nsp_name,
        "--resource-group", args.resource_group,
        subscription=subscription,
    )
    existing = {item.get("name", "").lower() for item in profiles}
    for location in dict.fromkeys(profile_locations):
        profile_name = f"{args.nsp_profile}-{location}"
        if profile_name.lower() in existing:
            LOGGER.info(
                "Network Security Perimeter Profile '%s' already exists.",
                profile_name,
            )
            continue
        LOGGER.info("Creating Network Security Perimeter Profile '%s'.", profile_name)
        profile = run_az(
            "network", "perimeter", "profile", "create",
            "--name", profile_name,
            "--perimeter-name", args.nsp_name,
            "--resource-group", args.resource_group,
            subscription=subscription,
        )
        profile_id = profile.get("id") or (
            f"{perimeter_id}/profiles/{profile_name}"
        )
        service_tag = (
            "AzureDatabricksServerless"
            if location == "global"
            else f"AzureDatabricksServerless.{location}"
        )
        access_rule_name = (
            "Allow-AzureDatabricks-Serverless"
            if location == "global"
            else f"Allow-AzureDatabricks-Serverless-{location}"
        )
        body = {
            "properties": {
                "direction": "Inbound",
                "serviceTags": [service_tag],
            }
        }
        url = (
            f"{profile_id}/accessRules/{access_rule_name}"
            f"?api-version={NSP_API_VERSION}"
        )
        LOGGER.info("Creating inbound service-tag rule '%s'.", service_tag)
        run_az(
            "rest", "--method", "put", "--url", url,
            "--body", json.dumps(body),
            subscription=subscription,
        )
    return perimeter_id


def choose_accounts(
    candidates: list[dict], subscription: str
) -> list[tuple[dict, str, str]]:
    eligible = []
    for item in candidates:
        name = item["name"]
        resource_id = item["id"]
        location = item.get("location") or ""
        LOGGER.info("Evaluating Storage Account '%s' in '%s'.", name, location)
        if has_deny_assignment(resource_id, subscription):
            LOGGER.info("Skipping '%s': identified as workspace default storage (DBFS).", name)
            continue
        if has_nsp_configuration(resource_id, subscription):
            LOGGER.info("Skipping '%s': already associated with an NSP.", name)
            continue
        resource_group, _ = resource_group_and_name(resource_id)
        eligible.append((item, resource_group, normalize_location(location)))
    return eligible


def plan_associations(
    args: argparse.Namespace,
    eligible: list[tuple[dict, str, str]],
    perimeter_id: str,
) -> list[StorageAccount]:
    plans = []
    for item, resource_group, location in eligible:
        profile_location = location
        if args.interactive and args.use_global_profile:
            selection = ask(
                f"For '{item['name']}', use [R]egional profile "
                f"('{location}') or [G]lobal profile",
                "R",
            ).upper()
            if selection == "G":
                profile_location = "global"
        profile_name = f"{args.nsp_profile}-{profile_location}"
        service_tag = (
            "AzureDatabricksServerless"
            if profile_location == "global"
            else f"AzureDatabricksServerless.{profile_location}"
        )
        remove_endpoints = args.remove_serverless_service_endpoints
        if args.interactive:
            if ask(
                f"Associate '{item['name']}' with NSP '{args.nsp_name}' "
                f"using profile '{profile_name}'? [Y/N]",
                "Y",
            ).upper() != "Y":
                LOGGER.info("Skipping '%s' as requested.", item["name"])
                continue
            remove_endpoints = (
                ask(
                    f"Remove Databricks serverless service endpoints from "
                    f"'{item['name']}'? [Y/N]",
                    "N",
                ).upper()
                == "Y"
            )
        plans.append(
            StorageAccount(
                name=item["name"],
                resource_id=item["id"],
                resource_group=resource_group,
                location=item.get("location") or "",
                profile_name=profile_name,
                profile_id=f"{perimeter_id}/profiles/{profile_name}",
                service_tag=service_tag,
                profile_location=profile_location,
                remove_endpoints=remove_endpoints,
            )
        )
    return plans


def remove_serverless_service_endpoints(
    account: StorageAccount, subscription: str
) -> None:
    rules = get_serverless_vnet_rules(account.name, subscription)
    for rule in rules:
        _, account_name = resource_group_and_name(rule["id"])
        LOGGER.info(
            "Removing serverless service endpoint rule '%s' from '%s'.",
            rule["vnetRuleId"], account_name,
        )
        run_az(
            "storage", "account", "network-rule", "remove",
            "--resource-group", account.resource_group,
            "--account-name", account_name,
            "--subnet", rule["vnetRuleId"],
            subscription=subscription,
        )


def apply_associations(
    args: argparse.Namespace, plans: list[StorageAccount], subscription: str
) -> None:
    LOGGER.info("Summary of associations and service endpoint removals:")
    for account in plans:
        LOGGER.info(
            "Storage Account: %s | NSP: %s | Profile: %s | Location: %s | "
            "Service Tag: %s | Resource Group: %s | Remove Service Endpoints: %s",
            account.name, args.nsp_name, account.profile_name,
            account.profile_location, account.service_tag,
            account.resource_group, account.remove_endpoints,
        )
    if args.dry_run_mode:
        LOGGER.info("Dry run enabled; no associations or endpoint rules will be changed.")
        return

    for account in plans:
        if has_nsp_configuration(account.resource_id, subscription):
            LOGGER.info(
                "Skipping '%s': it acquired an NSP association before processing.",
                account.name,
            )
            continue
        run_az(
            "network", "perimeter", "association", "create",
            "--association-name", f"{account.name}-Assoc",
            "--perimeter-name", args.nsp_name,
            "--resource-group", args.resource_group,
            "--private-link-resource", json.dumps({"id": account.resource_id}),
            "--profile", json.dumps({"id": account.profile_id}),
            "--access-mode", "Learning",
            subscription=subscription,
        )
        LOGGER.info(
            "Associated '%s' with NSP '%s' using profile '%s' in Learning mode.",
            account.name, args.nsp_name, account.profile_name,
        )
        if account.remove_endpoints:
            remove_serverless_service_endpoints(account, subscription)
            LOGGER.info("Removed serverless service endpoints for '%s'.", account.name)
        else:
            LOGGER.info("Keeping serverless service endpoints for '%s'.", account.name)


def create_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Create an Azure Network Security Perimeter and associate eligible "
            "Databricks Storage Accounts in Learning mode."
        )
    )
    parser.add_argument("--subscription-id", "--Subscription_Id", required=True)
    parser.add_argument("--resource-group", "--Resource_Group", required=True)
    parser.add_argument("--azure-region", "--Azure_Region", required=True)
    parser.add_argument("--nsp-name", "--NSP_Name", default="databricks-nsp")
    parser.add_argument("--nsp-profile", "--NSP_Profile", default="adb-profile")
    parser.add_argument(
        "--storage-account-names", "--Storage_Account_Names",
        nargs="+",
        help="Optional account names; comma-separated values are also accepted.",
    )
    parser.add_argument(
        "--interactive", "--Interactive",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Prompt for each association (default); use --no-interactive to disable.",
    )
    parser.add_argument(
        "--remove-serverless-service-endpoints",
        "--Remove_Serverless_ServiceEndpoints",
        action="store_true",
        help="Remove matching VNet rules after association in unattended mode.",
    )
    parser.add_argument(
        "--use-global-profile", "--Use_Global_Profile",
        action="store_true",
        help="In interactive mode, offer a global profile for each account.",
    )
    parser.add_argument(
        "--dry-run-mode", "--Dry_Run_Mode",
        action="store_true",
        help="Discover and report planned changes without modifying Azure resources.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = create_parser().parse_args(argv)
    log_path = configure_logging()
    LOGGER.info("Logging to %s", log_path)
    LOGGER.info("Using Azure subscription '%s'.", args.subscription_id)
    try:
        ensure_cli_prerequisites(args.subscription_id)
        query = build_storage_query(parse_storage_names(args.storage_account_names))
        candidates = query_resource_graph(query, args.subscription_id)
        eligible = choose_accounts(candidates, args.subscription_id)
        LOGGER.info(
            "Found %d eligible Storage Account(s).", len(eligible)
        )
        if not eligible:
            LOGGER.info("No Storage Accounts matched; no NSP work is required.")
            return 0

        LOGGER.info("Storage Accounts identified for migration:")
        for item, resource_group, _ in eligible:
            LOGGER.info(
                "- %s | Resource Group: %s | Location: %s",
                item["name"], resource_group, item.get("location", ""),
            )
        if args.interactive and ask(
            "Continue migrating the identified Storage Accounts? [Y/N]", "Y"
        ).upper() != "Y":
            LOGGER.info("Exiting as requested.")
            return 0

        unique_locations = list(dict.fromkeys(location for _, _, location in eligible))
        if args.dry_run_mode:
            LOGGER.info(
                "Dry run enabled; skipping creation of resource group, NSP, and profiles."
            )
            perimeter_id = (
                f"/subscriptions/{args.subscription_id}/resourceGroups/"
                f"{args.resource_group}/providers/Microsoft.Network/"
                f"networkSecurityPerimeters/{args.nsp_name}"
            )
        else:
            perimeter_id = ensure_nsp_and_profiles(
                args, unique_locations, args.subscription_id
            )
        plans = plan_associations(args, eligible, perimeter_id)
        apply_associations(args, plans, args.subscription_id)
        return 0
    except (AzureCliError, RuntimeError, ValueError) as error:
        LOGGER.error("%s", error)
        return 1


if __name__ == "__main__":
    sys.exit(main())

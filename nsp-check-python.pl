#!/usr/bin/env python3
"""Find Storage Accounts that may need migration to an Azure NSP."""

from __future__ import annotations

import argparse
import json
import logging
import shutil
import subprocess
import sys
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

DENY_ASSIGNMENT_API_VERSION = "2022-04-01"
STORAGE_CONFIG_API_VERSION = "2023-05-01"
LOGGER = logging.getLogger("nsp-check")


class AzureCliError(RuntimeError):
    """Raised when an Azure CLI command fails."""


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
    if not json_output or not result.stdout.strip():
        return None
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise AzureCliError(
            f"Azure CLI returned invalid JSON for {' '.join(command[:3])}: "
            f"{error}"
        ) from error


def ensure_cli_prerequisites(subscription: str) -> None:
    if shutil.which("az") is None:
        raise AzureCliError(
            "Azure CLI ('az') was not found. Install Azure CLI and sign in first."
        )
    run_az("account", "show", subscription=subscription)
    run_az("extension", "show", "--name", "resource-graph")


def arm_list(url: str, subscription: str) -> list[dict]:
    records = []
    while url:
        response = run_az(
            "rest", "--method", "get", "--url", url,
            subscription=subscription,
        )
        if not isinstance(response, dict):
            raise AzureCliError("Azure Resource Manager returned an invalid list response.")
        records.extend(response.get("value", []))
        url = response.get("nextLink", "")
    return records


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
    subnet_ids = ", ".join(f'"{item}"' for item in SERVERLESS_SUBNET_IDS)
    query = (
        "resources "
        "| where type =~ 'microsoft.storage/storageaccounts' "
    )
    if storage_names:
        names = ", ".join(
            "'" + name.replace("'", "''") + "'" for name in storage_names
        )
        query += f"| where name in ({names}) "
    query += (
        "| where array_length(properties.networkAcls.virtualNetworkRules) > 0 "
        "| mv-expand vnr = properties.networkAcls.virtualNetworkRules "
        f"| where vnr.id has_any (dynamic([{subnet_ids}])) "
        "| project name, id, location, resourceGroup "
        "| summarize by id, name, location, resourceGroup"
    )
    return query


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
        if not isinstance(page, dict):
            raise AzureCliError("Azure Resource Graph returned an invalid query response.")
        results.extend(page.get("data", []))
        skip_token = page.get("$skipToken") or page.get("skipToken")
        if not skip_token:
            return results


def has_deny_assignment(resource_id: str, subscription: str) -> bool:
    url = (
        f"{resource_id}/providers/Microsoft.Authorization/denyAssignments"
        f"?api-version={DENY_ASSIGNMENT_API_VERSION}"
        f"&$filter={quote('atScope()')}"
    )
    return bool(arm_list(url, subscription))


def has_nsp_configuration(resource_id: str, subscription: str) -> bool:
    url = (
        f"{resource_id}/networkSecurityPerimeterConfigurations"
        f"?api-version={STORAGE_CONFIG_API_VERSION}"
    )
    return bool(arm_list(url, subscription))


def private_endpoint_connections(
    account_name: str, subscription: str
) -> list[dict]:
    escaped_name = account_name.replace("'", "''")
    query = (
        "resources "
        "| where type =~ 'microsoft.storage/storageaccounts' "
        f"| where name =~ '{escaped_name}' "
        "| where array_length(properties.privateEndpointConnections) > 0 "
        "| mv-expand connections = properties.privateEndpointConnections "
        "| project "
        "StorageAccountName = name, "
        "ResourceGroup = resourceGroup, "
        "PrivateEndpointId = tostring(connections.properties.privateEndpoint.id), "
        "Status = tostring(connections.properties.privateLinkServiceConnectionState.status), "
        "GroupId = tostring(connections.properties.groupId)"
    )
    return query_resource_graph(query, subscription)


def create_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Report Storage Accounts with Databricks serverless VNet rules "
            "that are not already associated with an NSP."
        )
    )
    parser.add_argument("--subscription-id", "--Subscription_Id", required=True)
    parser.add_argument(
        "--storage-account-names", "--Storage_Account_Names",
        nargs="+",
        help="Optional account names; comma-separated values are also accepted.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = create_parser().parse_args(argv)
    log_path = configure_logging()
    LOGGER.info("Logging to %s", log_path)
    LOGGER.info("Using Azure subscription '%s'.", args.subscription_id)
    try:
        ensure_cli_prerequisites(args.subscription_id)
        storage_names = parse_storage_names(args.storage_account_names)
        if storage_names:
            LOGGER.info("Filtering for specified Storage Accounts: %s", storage_names)
        else:
            LOGGER.info(
                "No specific Storage Accounts provided; querying accounts with "
                "Databricks serverless VNet ACLs."
            )

        candidates = query_resource_graph(
            build_storage_query(storage_names), args.subscription_id
        )
        eligible = []
        for account in candidates:
            name = account["name"]
            resource_id = account["id"]
            LOGGER.info(
                "Evaluating Storage Account '%s' in location '%s'.",
                name, account.get("location", ""),
            )
            if has_deny_assignment(resource_id, args.subscription_id):
                LOGGER.info(
                    "Skipping '%s': identified as workspace default storage (DBFS).",
                    name,
                )
                continue
            if has_nsp_configuration(resource_id, args.subscription_id):
                LOGGER.info("Skipping '%s': already associated with an NSP.", name)
                continue
            eligible.append(account)

        LOGGER.info(
            "Found %d Storage Account(s) with Databricks VNet ACLs and not yet "
            "associated with NSP.",
            len(eligible),
        )
        if not eligible:
            LOGGER.info("No Storage Accounts matched; no NSP work is required.")
            return 0

        LOGGER.info("The following Storage Accounts were identified for migration:")
        for account in eligible:
            LOGGER.info(
                "- %s | Resource Group: %s | Location: %s",
                account["name"], account.get("resourceGroup", ""),
                account.get("location", ""),
            )
            connections = private_endpoint_connections(
                account["name"], args.subscription_id
            )
            if connections:
                LOGGER.warning(
                    "Storage Account '%s' has private endpoint connections. "
                    "Manual review of its private endpoints and resource firewall "
                    "is strongly recommended.",
                    account["name"],
                )
                for connection in connections:
                    LOGGER.info(
                        "Private endpoint: %s | Status: %s | Group ID: %s",
                        connection.get("PrivateEndpointId", ""),
                        connection.get("Status", ""),
                        connection.get("GroupId", ""),
                    )

        LOGGER.info("Completed evaluation of Storage Accounts for NSP association.")
        return 0
    except (AzureCliError, ValueError, KeyError) as error:
        LOGGER.error("%s", error)
        return 1


if __name__ == "__main__":
    sys.exit(main())

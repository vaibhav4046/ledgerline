#!/usr/bin/env bash
# Ledgerline on Azure — tear everything down.
#
# Deletes the whole resource group (rg-ledgerline-prod by default), which
# removes the Container App, database, Key Vault, registry, networking
# and monitoring in one step. There is no undo — the database and its
# backups go with it. Export the data first if you need it (see
# docs/azure-backup-dr.md).
#
# Usage (from the repo root, on your own machine):
#   bash azure/scripts/teardown.sh
set -euo pipefail

PREFIX="${PREFIX:-ledgerline}"
ENVIRONMENT="${ENVIRONMENT:-prod}"
RG="rg-${PREFIX}-${ENVIRONMENT}"

command -v az >/dev/null 2>&1 || { echo "ERROR: az is not installed." >&2; exit 1; }
az account show >/dev/null 2>&1 || { echo "ERROR: not logged in to Azure. Run 'az login' first." >&2; exit 1; }

echo "This will DELETE resource group ${RG} and EVERYTHING in it."
read -r -p "Type the resource group name to confirm: " answer
[ "$answer" = "$RG" ] || { echo "Aborted (name did not match)."; exit 0; }

az group delete --name "$RG" --yes --no-wait
echo "Deletion started for ${RG}. It takes a few minutes; check with:"
echo "  az group show --name ${RG} --query properties.provisioningState -o tsv"
echo "Note: Key Vault soft-delete keeps the vault recoverable for 7 days"
echo "(purge protection is on). Purge it only if you are sure:"
echo "  az keyvault purge --name kv-${PREFIX//-/}${ENVIRONMENT} --location uksouth"

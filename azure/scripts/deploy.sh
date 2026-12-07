#!/usr/bin/env bash
# Ledgerline on Azure — step-by-step deployment with the Azure CLI.
#
# This is the CLI path. If you prefer infrastructure-as-code, use
# azure/terraform/ or azure/bicep/ instead — do NOT run this script and
# one of those against the same resource group.
#
# Run from the repo root on your own machine:
#   bash azure/scripts/deploy.sh
#
# Prerequisites (checked below):
#   - Azure CLI (az) installed and logged in:  az login
#   - An Azure subscription with permission to create resources
#   - Docker, for building the image (or use azure/scripts/build-and-push.sh)
#   - jq (for parsing CLI output)
#
# What it creates (all in uksouth unless LOCATION is changed):
#   resource group, Log Analytics + Application Insights, VNet + subnets +
#   NSG, Key Vault, PostgreSQL Flexible Server 16 (private, VNet-only),
#   Azure Container Registry, Container Apps environment + app, diagnostic
#   settings, alert rules, workbook.
#
# Cost note: the defaults are the cheapest workable sizes (PostgreSQL
# B1ms burstable, Container Apps consumption, ACR Basic, 30-day log
# retention). Expect roughly £25-45/month in uksouth at idle — check the
# Azure pricing calculator before deploying, and run
# azure/scripts/teardown.sh when you are done experimenting.
#
# This script creates NO Azure credentials and stores NO secrets in git.
# The database password is generated here and written to Key Vault only.
set -euo pipefail

# --- Config (override with environment variables) ---------------------------
LOCATION="${LOCATION:-uksouth}"
PREFIX="${PREFIX:-ledgerline}"
ENVIRONMENT="${ENVIRONMENT:-prod}"
NAME="${PREFIX}-${ENVIRONMENT}"
RG="rg-${NAME}"
IMAGE_TAG="${IMAGE_TAG:-latest}"
ALERT_EMAIL="${ALERT_EMAIL:-}"          # e.g. you@example.com, or empty
STRIPE_SECRET_KEY="${STRIPE_SECRET_KEY:-}"       # sk_test_... or empty (Stripe off)
STRIPE_WEBHOOK_SECRET="${STRIPE_WEBHOOK_SECRET:-}" # whsec_... or empty

# --- Preconditions -----------------------------------------------------------
for cmd in az jq docker; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: '$cmd' is not installed. See docs/azure-runbook.md prerequisites." >&2; exit 1; }
done
az account show >/dev/null 2>&1 || { echo "ERROR: not logged in to Azure. Run 'az login' first." >&2; exit 1; }
echo "Subscription: $(az account show --query name -o tsv)"
echo "Deploying Ledgerline to ${RG} in ${LOCATION}..."
read -r -p "Continue? [y/N] " answer
case "$answer" in [yY]*) ;; *) echo "Aborted."; exit 0;; esac

# --- 1. Resource group -------------------------------------------------------
az group create --name "$RG" --location "$LOCATION" --tags project=ledgerline environment="$ENVIRONMENT" -o none

# --- 2. Observability: Log Analytics + Application Insights ------------------
az monitor log-analytics workspace create \
  --resource-group "$RG" --workspace-name "log-${NAME}" --location "$LOCATION" \
  --sku PerGB2018 --retention-time 30 -o none
WORKSPACE_ID="$(az monitor log-analytics workspace show --resource-group "$RG" --workspace-name "log-${NAME}" --query customerId -o tsv)"
WORKSPACE_KEY="$(az monitor log-analytics workspace get-shared-keys --resource-group "$RG" --workspace-name "log-${NAME}" --query primarySharedKey -o tsv)"

az monitor app-insights component create \
  --app "appi-${NAME}" --location "$LOCATION" --resource-group "$RG" \
  --application-type java --workspace "log-${NAME}" --retention-time 30 -o none
APPINSIGHTS_CONN="$(az monitor app-insights component show --app "appi-${NAME}" --resource-group "$RG" --query connectionString -o tsv)"

# --- 3. Networking: VNet, subnets, NSG, private DNS --------------------------
az network vnet create --resource-group "$RG" --name "vnet-${NAME}" \
  --address-prefixes 10.20.0.0/16 --location "$LOCATION" -o none
az network vnet subnet create --resource-group "$RG" --vnet-name "vnet-${NAME}" \
  --name snet-apps --address-prefixes 10.20.0.0/23 -o none
az network vnet subnet create --resource-group "$RG" --vnet-name "vnet-${NAME}" \
  --name snet-db --address-prefixes 10.20.4.0/24 \
  --delegations Microsoft.DBforPostgreSQL/flexibleServers -o none
az network nsg create --resource-group "$RG" --name "nsg-${NAME}-apps" --location "$LOCATION" -o none
az network nsg rule create --resource-group "$RG" --nsg-name "nsg-${NAME}-apps" \
  --name allow-https-in --priority 100 --direction Inbound --access Allow \
  --protocol Tcp --source-address-prefixes '*' --destination-port-ranges 443 -o none
az network vnet subnet update --resource-group "$RG" --vnet-name "vnet-${NAME}" \
  --name snet-apps --network-security-group "nsg-${NAME}-apps" -o none
az network private-dns zone create --resource-group "$RG" \
  --name privatelink.postgres.database.azure.com -o none
az network private-dns link vnet create --resource-group "$RG" \
  --zone-name privatelink.postgres.database.azure.com --name vnet-link \
  --virtual-network "vnet-${NAME}" --registration-enabled false -o none

# --- 4. Key Vault + generated DB password ------------------------------------
az keyvault create --resource-group "$RG" --name "kv-${NAME//-/}" \
  --location "$LOCATION" --sku standard --enable-rbac-authorization true \
  --enable-purge-protection true -o none
DB_PASSWORD="$(openssl rand -base64 24 | tr -d '/+=' | head -c 32)"
az keyvault secret set --vault-name "kv-${NAME//-/}" --name ledger-db-password \
  --value "$DB_PASSWORD" -o none
if [ -n "$STRIPE_SECRET_KEY" ]; then
  az keyvault secret set --vault-name "kv-${NAME//-/}" --name stripe-secret-key \
    --value "$STRIPE_SECRET_KEY" -o none
fi
if [ -n "$STRIPE_WEBHOOK_SECRET" ]; then
  az keyvault secret set --vault-name "kv-${NAME//-/}" --name stripe-webhook-secret \
    --value "$STRIPE_WEBHOOK_SECRET" -o none
fi

# --- 5. Database: PostgreSQL Flexible Server 16 (private only) --------------
az postgres flexible-server create \
  --resource-group "$RG" --name "psql-${NAME}" --location "$LOCATION" \
  --version 16 --admin-user ledgeradmin --admin-password "$DB_PASSWORD" \
  --sku-name Standard_B1ms --tier Burstable --storage-size 32 \
  --vnet "vnet-${NAME}" --subnet snet-db \
  --private-dns-zone privatelink.postgres.database.azure.com \
  --public-access none \
  --backup-retention 7 --geo-redundant-backup Disabled \
  --yes -o none
az postgres flexible-server db create --resource-group "$RG" \
  --server-name "psql-${NAME}" --database-name postgres -o none
PG_FQDN="$(az postgres flexible-server show --resource-group "$RG" --name "psql-${NAME}" --query fullyQualifiedDomainName -o tsv)"
echo "PostgreSQL: ${PG_FQDN}"

# --- 6. Container registry + image -------------------------------------------
az acr create --resource-group "$RG" --name "acr${NAME//-/}" \
  --location "$LOCATION" --sku Basic --admin-enabled false -o none
bash "$(dirname "$0")/build-and-push.sh"

# --- 7. Container Apps environment + app --------------------------------------
az containerapp env create --resource-group "$RG" --name "cae-${NAME}" \
  --location "$LOCATION" \
  --logs-workspace-id "$WORKSPACE_ID" --logs-workspace-key "$WORKSPACE_KEY" \
  --infrastructure-subnet-resource-id "$(az network vnet subnet show --resource-group "$RG" --vnet-name "vnet-${NAME}" --name snet-apps --query id -o tsv)" -o none

az identity create --resource-group "$RG" --name "id-${NAME}-app" --location "$LOCATION" -o none
IDENTITY_ID="$(az identity show --resource-group "$RG" --name "id-${NAME}-app" --query id -o tsv)"
IDENTITY_PRINCIPAL="$(az identity show --resource-group "$RG" --name "id-${NAME}-app" --query principalId -o tsv)"
ACR_ID="$(az acr show --resource-group "$RG" --name "acr${NAME//-/}" --query id -o tsv)"
KV_ID="$(az keyvault show --resource-group "$RG" --name "kv-${NAME//-/}" --query id -o tsv)"
az role assignment create --assignee "$IDENTITY_PRINCIPAL" --role AcrPull --scope "$ACR_ID" -o none
az role assignment create --assignee "$IDENTITY_PRINCIPAL" --role "Key Vault Secrets User" --scope "$KV_ID" -o none

# Note: role assignments can take a minute to propagate; retry the create
# below if it fails with an authorization error.
sleep 30

SECRETS_ARGS=(db-password="$DB_PASSWORD")
ENV_ARGS=(
  "LEDGER_DB_URL=jdbc:postgresql://${PG_FQDN}:5432/postgres?currentSchema=ledger&sslmode=require"
  "LEDGER_DB_USER=ledgeradmin"
  "LEDGER_DB_PASSWORD=secretref:db-password"
  "LEDGER_DB_SCHEMA=ledger"
  "LEDGER_OUTBOX_SINK=log"
  "APPLICATIONINSIGHTS_CONNECTION_STRING=${APPINSIGHTS_CONN}"
  "MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE=health"
)
if [ -n "$STRIPE_SECRET_KEY" ]; then
  SECRETS_ARGS+=(stripe-secret-key="$STRIPE_SECRET_KEY")
  ENV_ARGS+=("STRIPE_SECRET_KEY=secretref:stripe-secret-key")
fi
if [ -n "$STRIPE_WEBHOOK_SECRET" ]; then
  SECRETS_ARGS+=(stripe-webhook-secret="$STRIPE_WEBHOOK_SECRET")
  ENV_ARGS+=("STRIPE_WEBHOOK_SECRET=secretref:stripe-webhook-secret")
fi

# Application Insights Java agent: build-and-push.sh attaches the agent jar
# to the image (see azure/docker/Dockerfile.appinsights) so requests,
# traces and exceptions flow to App Insights with no code changes. The
# agent reads APPLICATIONINSIGHTS_CONNECTION_STRING from the environment.
az containerapp create --resource-group "$RG" --name "ca-${NAME}" \
  --environment "cae-${NAME}" \
  --image "acr${NAME//-/}.azurecr.io/ledgerline:${IMAGE_TAG}" \
  --registry-server "acr${NAME//-/}.azurecr.io" \
  --registry-identity "$IDENTITY_ID" \
  --user-assigned "$IDENTITY_ID" \
  --ingress external --target-port 8080 --transport http \
  --min-replicas 1 --max-replicas 3 \
  --cpu 0.5 --memory 1.0Gi \
  --secrets "${SECRETS_ARGS[@]}" \
  --env-vars "${ENV_ARGS[@]}" \
  --scale-rule-name http-rule --scale-rule-type http --scale-rule-http-concurrent-requests 50 \
  -o none

APP_FQDN="$(az containerapp show --resource-group "$RG" --name "ca-${NAME}" --query properties.configuration.ingress.fqdn -o tsv)"
echo "App FQDN: ${APP_FQDN}"

# --- 8. Diagnostics ------------------------------------------------------------
az monitor diagnostic-settings create --resource "ca-${NAME}" \
  --resource-group "$RG" --resource-type Microsoft.App/containerApps \
  --name diag-container-app --workspace "log-${NAME}" \
  --logs '[{"category":"ContainerAppConsoleLogs","enabled":true},{"category":"ContainerAppSystemLogs","enabled":true}]' -o none
az monitor diagnostic-settings create --resource "psql-${NAME}" \
  --resource-group "$RG" --resource-type Microsoft.DBforPostgreSQL/flexibleServers \
  --name diag-postgres --workspace "log-${NAME}" \
  --logs '[{"category":"PostgreSQLLogs","enabled":true}]' \
  --metrics '[{"category":"AllMetrics","enabled":true}]' -o none

# --- 9. Alerts -----------------------------------------------------------------
az monitor action-group create --resource-group "$RG" --name "ag-${NAME}" \
  --short-name ledgerline \
  $([ -n "$ALERT_EMAIL" ] && echo --email-receiver name=oncall email="$ALERT_EMAIL") -o none
AG_ID="$(az monitor action-group show --resource-group "$RG" --name "ag-${NAME}" --query id -o tsv)"

az monitor metrics alert create --resource-group "$RG" --name "alert-${NAME}-db-cpu" \
  --scopes "$(az postgres flexible-server show --resource-group "$RG" --name "psql-${NAME}" --query id -o tsv)" \
  --condition "avg cpu_percent > 80" --window-size 5m --evaluation-frequency 1m \
  --severity 2 --description "PostgreSQL Flexible Server CPU above 80% for 5 minutes." \
  --action "$AG_ID" -o none

APPINSIGHTS_ID="$(az monitor app-insights component show --app "appi-${NAME}" --resource-group "$RG" --query id -o tsv)"
az monitor scheduled-query create --resource-group "$RG" --name "alert-${NAME}-error-rate" \
  --scopes "$APPINSIGHTS_ID" \
  --condition "count 'requests | where timestamp > ago(5m) | summarize total = count(), failed = countif(success == false) | extend errorRate = 100.0 * failed / total | where errorRate > 5' > 0" \
  --evaluation-frequency 5m --window-size 5m --severity 2 \
  --description "More than 5% of requests failed over the last 5 minutes." \
  --action-groups "$AG_ID" -o none
az monitor scheduled-query create --resource-group "$RG" --name "alert-${NAME}-transfer-latency" \
  --scopes "$APPINSIGHTS_ID" \
  --condition "count 'requests | where timestamp > ago(10m) | where name == \"POST /transfers\" | summarize p95 = percentile(duration, 95) | where p95 > 500' > 0" \
  --evaluation-frequency 5m --window-size 10m --severity 3 \
  --description "p95 latency of POST /transfers above 500 ms over the last 10 minutes." \
  --action-groups "$AG_ID" -o none
az monitor scheduled-query create --resource-group "$RG" --name "alert-${NAME}-failed-transfers" \
  --scopes "$APPINSIGHTS_ID" \
  --condition "count 'requests | where timestamp > ago(5m) | where name == \"POST /transfers\" | where resultCode startswith \"5\" | summarize failed = count() | where failed > 0' > 0" \
  --evaluation-frequency 5m --window-size 5m --severity 1 \
  --description "At least one 5xx response on POST /transfers in the last 5 minutes." \
  --action-groups "$AG_ID" -o none

# --- 10. Workbook ----------------------------------------------------------------
az deployment group create --resource-group "$RG" \
  --template-file "$(dirname "$0")/../monitoring/workbook-deploy.json" \
  --parameters workbookName="ledgerline-${NAME}" location="$LOCATION" -o none || \
  echo "WARNING: workbook deployment failed — deploy azure/monitoring/workbook.json by hand from the Azure portal (see docs/azure-runbook.md)."

# --- Done -------------------------------------------------------------------------
echo ""
echo "Deployment complete."
echo "  App URL:   https://${APP_FQDN}"
echo "  Health:    https://${APP_FQDN}/actuator/health"
echo "  Audit:     https://${APP_FQDN}/admin/audit"
echo ""
echo "Verify with:  APP_URL=https://${APP_FQDN} bash azure/scripts/smoke-test.sh"
echo "Read the DB password with:"
echo "  az keyvault secret show --vault-name kv-${NAME//-/} --name ledger-db-password --query value -o tsv"

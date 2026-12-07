// Ledgerline on Azure — Bicep parameters.
//
// Usage:
//   az deployment group create \
//     --resource-group rg-ledgerline-prod \
//     --template-file azure/bicep/main.bicep \
//     --parameters azure/bicep/main.bicepparam
//
// dbPassword is intentionally NOT set here. Pass it on the command line
// for a real deployment, e.g.:
//   --parameters dbPassword="$(openssl rand -base64 24)"
// The deploy script (azure/scripts/deploy.sh) generates it and writes it
// to Key Vault for you. Never commit a real password to this file.

using './main.bicep'

param prefix = 'ledgerline'
param environment = 'prod'
param location = 'uksouth'
param logRetentionDays = 30
param dbAdminUser = 'ledgeradmin'
param dbSku = 'Standard_B1ms'
param dbStorageMb = 32768
param dbBackupRetentionDays = 7
param dbGeoRedundantBackup = false
param imageTag = 'latest'
param containerMemory = '1Gi'
param minReplicas = 1
param maxReplicas = 3
// dbPassword is intentionally NOT set to a literal here. Pass it via the
// LEDGER_DB_PASSWORD environment variable, or override on the command line:
//   LEDGER_DB_PASSWORD="$(openssl rand -base64 24)" az deployment group create \
//     --resource-group rg-ledgerline-prod --template-file azure/bicep/main.bicep \
//     --parameters azure/bicep/main.bicepparam
// A deploy with the password missing fails at Azure (PostgreSQL rejects an
// empty admin password). Never commit a real password to this file.
param dbPassword = readEnvironmentVariable('LEDGER_DB_PASSWORD', '')
param stripeSecretKey = ''
param stripeWebhookSecret = ''
param alertEmail = ''

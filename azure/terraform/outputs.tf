# Ledgerline on Azure — Terraform outputs

output "resource_group" {
  description = "Resource group holding all Ledgerline resources."
  value       = azurerm_resource_group.main.name
}

output "app_fqdn" {
  description = "Public FQDN of the Ledgerline Container App (health endpoint: https://<fqdn>/actuator/health)."
  value       = azurerm_container_app.ledgerline.ingress[0].fqdn
}

output "app_url" {
  description = "Base URL of the Ledgerline API."
  value       = "https://${azurerm_container_app.ledgerline.ingress[0].fqdn}"
}

output "container_registry" {
  description = "ACR login server to push the Ledgerline image to."
  value       = azurerm_container_registry.main.login_server
}

output "postgres_fqdn" {
  description = "Private FQDN of the PostgreSQL Flexible Server (VNet-only)."
  value       = azurerm_postgresql_flexible_server.main.fqdn
}

output "key_vault_name" {
  description = "Key Vault holding the database password and Stripe keys."
  value       = azurerm_key_vault.main.name
}

output "application_insights_name" {
  description = "Application Insights resource for traces, requests and exceptions."
  value       = azurerm_application_insights.main.name
}

output "log_analytics_workspace_id" {
  description = "Log Analytics workspace ID (for KQL queries in docs/azure-runbook.md)."
  value       = azurerm_log_analytics_workspace.main.workspace_id
}

output "db_password_key_vault_secret" {
  description = "How to read the generated DB password (never printed by Terraform)."
  value       = "az keyvault secret show --vault-name ${azurerm_key_vault.main.name} --name ledger-db-password --query value -o tsv"
}

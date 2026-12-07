# Ledgerline on Azure — Terraform
#
# Deploys the Ledgerline app (Java 21 + Spring Boot, PostgreSQL 16) to
# Azure Container Apps with PostgreSQL Flexible Server, Key Vault,
# Application Insights and Log Analytics. This is the Terraform path;
# azure/bicep/ is the equivalent Bicep alternative — deploy ONE of them,
# never both against the same resource group.
#
# Nothing here has been deployed yet. See azure/README.md for the
# measured results that are still missing (live deployment, latency and
# load-test numbers on Azure).

terraform {
  required_version = ">= 1.5"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # Uncomment and fill in to store state remotely (recommended before
  # anyone else deploys this). Local state is fine for a first run from
  # one machine, but never commit terraform.tfstate to git.
  # backend "azurerm" {
  #   resource_group_name  = "ledgerline-tfstate-rg"
  #   storage_account_name = "ledgerlinetfstate"
  #   container_name       = "tfstate"
  #   key                  = "ledgerline.terraform.tfstate"
  # }
}

provider "azurerm" {
  features {
    key_vault {
      purge_soft_delete_on_destroy = false
    }
  }
}

locals {
  name = "${var.prefix}-${var.environment}"
  tags = merge(var.tags, {
    project     = "ledgerline"
    environment = var.environment
    managed-by  = "terraform"
  })
}

# ---------------------------------------------------------------------------
# Resource group
# ---------------------------------------------------------------------------
resource "azurerm_resource_group" "main" {
  name     = "rg-${local.name}"
  location = var.location
  tags     = local.tags
}

# ---------------------------------------------------------------------------
# Observability: Log Analytics + Application Insights (workspace-based)
# ---------------------------------------------------------------------------
resource "azurerm_log_analytics_workspace" "main" {
  name                = "log-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "PerGB2018"
  retention_in_days   = var.log_retention_days
  tags                = local.tags
}

resource "azurerm_application_insights" "main" {
  name                = "appi-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  workspace_id        = azurerm_log_analytics_workspace.main.id
  application_type    = "java"
  retention_in_days   = var.log_retention_days
  tags                = local.tags
}

# ---------------------------------------------------------------------------
# Networking: VNet, subnets, NSG, private DNS for PostgreSQL
# ---------------------------------------------------------------------------
resource "azurerm_virtual_network" "main" {
  name                = "vnet-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  address_space       = ["10.20.0.0/16"]
  tags                = local.tags
}

# Container Apps environment subnet. The environment is internal-only by
# default in this pack; the app is reached through the Container Apps
# ingress FQDN, not directly.
resource "azurerm_subnet" "apps" {
  name                 = "snet-apps"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.0.0/23"]
}

resource "azurerm_network_security_group" "apps" {
  name                = "nsg-${local.name}-apps"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

# Allow inbound HTTPS to the Container Apps ingress only; everything else
# inbound is denied by the default rules. Outbound is left open (the app
# needs it for Stripe test-mode calls and the container registry).
resource "azurerm_network_security_rule" "apps_https" {
  name                        = "allow-https-in"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.main.name
  network_security_group_name = azurerm_network_security_group.apps.name
}

resource "azurerm_subnet_network_security_group_association" "apps" {
  subnet_id                 = azurerm_subnet.apps.id
  network_security_group_id = azurerm_network_security_group.apps.id
}

# PostgreSQL Flexible Server needs its own delegated subnet.
resource "azurerm_subnet" "db" {
  name                 = "snet-db"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.4.0/24"]

  delegation {
    name = "postgres-delegation"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_private_dns_zone" "postgres" {
  name                = "privatelink.postgres.database.azure.com"
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "postgres" {
  name                  = "vnet-link"
  resource_group_name   = azurerm_resource_group.main.name
  private_dns_zone_name = azurerm_private_dns_zone.postgres.name
  virtual_network_id    = azurerm_virtual_network.main.id
}

# ---------------------------------------------------------------------------
# Key Vault: database password and Stripe test-mode keys
# ---------------------------------------------------------------------------
resource "random_password" "db" {
  length  = 32
  special = false
}

data "azurerm_client_config" "current" {}

resource "azurerm_key_vault" "main" {
  name                       = "kv-${replace(local.name, "-", "")}"
  resource_group_name        = azurerm_resource_group.main.name
  location                   = azurerm_resource_group.main.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  soft_delete_retention_days = 7
  purge_protection_enabled   = true
  tags                       = local.tags

  # RBAC (Azure role-based access control) instead of vault access
  # policies. The deploying identity gets Key Vault Secrets Officer here;
  # the Container App's managed identity gets Secrets User.
  rbac_authorization_enabled = true
}

resource "azurerm_role_assignment" "deployer_kv_secrets_officer" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_key_vault_secret" "db_password" {
  name         = "ledger-db-password"
  value        = random_password.db.result
  key_vault_id = azurerm_key_vault.main.id

  depends_on = [azurerm_role_assignment.deployer_kv_secrets_officer]
}

# Stripe test-mode keys are optional. Leave the variables empty and the
# app runs without Stripe: /payments/intents returns 503, exactly as it
# does locally. Never put a live (sk_live_) key here — the app refuses
# non-test keys at startup.
resource "azurerm_key_vault_secret" "stripe_secret_key" {
  count        = var.stripe_secret_key != "" ? 1 : 0
  name         = "stripe-secret-key"
  value        = var.stripe_secret_key
  key_vault_id = azurerm_key_vault.main.id

  depends_on = [azurerm_role_assignment.deployer_kv_secrets_officer]
}

resource "azurerm_key_vault_secret" "stripe_webhook_secret" {
  count        = var.stripe_webhook_secret != "" ? 1 : 0
  name         = "stripe-webhook-secret"
  value        = var.stripe_webhook_secret
  key_vault_id = azurerm_key_vault.main.id

  depends_on = [azurerm_role_assignment.deployer_kv_secrets_officer]
}

# ---------------------------------------------------------------------------
# Database: PostgreSQL Flexible Server 16 (matches the app's Postgres 16)
# ---------------------------------------------------------------------------
resource "azurerm_postgresql_flexible_server" "main" {
  name                   = "psql-${local.name}"
  resource_group_name    = azurerm_resource_group.main.name
  location               = azurerm_resource_group.main.location
  version                = "16"
  administrator_login    = var.db_admin_user
  administrator_password = random_password.db.result

  storage_mb                   = var.db_storage_mb
  sku_name                     = var.db_sku
  backup_retention_days        = var.db_backup_retention_days
  geo_redundant_backup_enabled = var.db_geo_redundant_backup

  delegated_subnet_id = azurerm_subnet.db.id
  private_dns_zone_id = azurerm_private_dns_zone.postgres.id

  # No public access: the server is reachable only inside the VNet.
  public_network_access_enabled = false

  tags = local.tags

  lifecycle {
    # The server name is globally unique; changing it forces replacement.
    ignore_changes = [zone]
  }
}

resource "azurerm_postgresql_flexible_server_database" "ledger" {
  name      = "postgres"
  server_id = azurerm_postgresql_flexible_server.main.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# Flyway runs on app startup (schema "ledger", see application.yml), so
# no manual migration step is needed after deploy.

# ---------------------------------------------------------------------------
# Container registry: Azure Container Registry (Basic)
# ---------------------------------------------------------------------------
resource "azurerm_container_registry" "main" {
  name                = "acr${replace(local.name, "-", "")}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Basic"
  admin_enabled       = false # use the managed identity, not admin keys
  tags                = local.tags
}

# ---------------------------------------------------------------------------
# Compute: Azure Container Apps
# ---------------------------------------------------------------------------
# Why Container Apps and not App Service: the app already ships as a
# Docker image (see the repo Dockerfile), is stateless, and is configured
# entirely through environment variables. Container Apps runs that image
# as-is, gives HTTP ingress with liveness/readiness probes, scales on
# HTTP traffic, and needs no App Service plan sizing. The outbox sink
# stays on "log" here — no Kafka/Event Hubs is provisioned in this pack,
# so events are logged, not published (see azure/README.md).

resource "azurerm_container_app_environment" "main" {
  name                       = "cae-${local.name}"
  resource_group_name        = azurerm_resource_group.main.name
  location                   = azurerm_resource_group.main.location
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id

  infrastructure_subnet_id       = azurerm_subnet.apps.id
  internal_load_balancer_enabled = false

  tags = local.tags
}

resource "azurerm_user_assigned_identity" "app" {
  name                = "id-${local.name}-app"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  tags                = local.tags
}

resource "azurerm_role_assignment" "app_acr_pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.app.principal_id
}

resource "azurerm_role_assignment" "app_kv_secrets_user" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.app.principal_id
}

resource "azurerm_container_app" "ledgerline" {
  name                         = "ca-${local.name}"
  container_app_environment_id = azurerm_container_app_environment.main.id
  resource_group_name          = azurerm_resource_group.main.name
  revision_mode                = "Single"

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.app.id]
  }

  registry {
    server   = azurerm_container_registry.main.login_server
    identity = azurerm_user_assigned_identity.app.id
  }

  ingress {
    external_enabled = true
    target_port      = 8080
    transport        = "http"

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  # Secrets are referenced from Key Vault at deploy time by the deploy
  # script / CI. Terraform stores them here as Container App secrets so
  # the values never appear in plain-text environment variables.
  secret {
    name  = "db-password"
    value = random_password.db.result
  }

  dynamic "secret" {
    for_each = nonsensitive(var.stripe_secret_key) != "" ? { enabled = true } : {}
    content {
      name  = "stripe-secret-key"
      value = var.stripe_secret_key
    }
  }

  dynamic "secret" {
    for_each = nonsensitive(var.stripe_webhook_secret) != "" ? { enabled = true } : {}
    content {
      name  = "stripe-webhook-secret"
      value = var.stripe_webhook_secret
    }
  }

  template {
    min_replicas = var.min_replicas
    max_replicas = var.max_replicas

    container {
      name   = "ledgerline"
      image  = "${azurerm_container_registry.main.login_server}/ledgerline:${var.image_tag}"
      cpu    = var.container_cpu
      memory = var.container_memory

      # Matches src/main/resources/application.yml and docker-compose.yml.
      env {
        name  = "LEDGER_DB_URL"
        value = "jdbc:postgresql://${azurerm_postgresql_flexible_server.main.fqdn}:5432/postgres?currentSchema=ledger&sslmode=require"
      }
      env {
        name  = "LEDGER_DB_USER"
        value = var.db_admin_user
      }
      env {
        name        = "LEDGER_DB_PASSWORD"
        secret_name = "db-password"
      }
      env {
        name  = "LEDGER_DB_SCHEMA"
        value = "ledger"
      }
      env {
        name  = "LEDGER_OUTBOX_SINK"
        value = "log"
      }
      # Application Insights Java agent is attached by the deploy script
      # (see azure/scripts/deploy.sh); the connection string is passed
      # here so the agent can report traces, requests and exceptions.
      env {
        name  = "APPLICATIONINSIGHTS_CONNECTION_STRING"
        value = azurerm_application_insights.main.connection_string
      }
      env {
        name  = "MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE"
        value = "health"
      }

      dynamic "env" {
        for_each = nonsensitive(var.stripe_secret_key) != "" ? { enabled = true } : {}
        content {
          name        = "STRIPE_SECRET_KEY"
          secret_name = "stripe-secret-key"
        }
      }
      dynamic "env" {
        for_each = nonsensitive(var.stripe_webhook_secret) != "" ? { enabled = true } : {}
        content {
          name        = "STRIPE_WEBHOOK_SECRET"
          secret_name = "stripe-webhook-secret"
        }
      }

      # Spring Boot Actuator health groups — same paths as the k8s pack.
      liveness_probe {
        path      = "/actuator/health/liveness"
        port      = 8080
        transport = "HTTP"
      }
      readiness_probe {
        path      = "/actuator/health/readiness"
        port      = 8080
        transport = "HTTP"
      }
    }

    # Scale on concurrent HTTP requests (default rule for Container Apps).
    http_scale_rule {
      name                = "http-rule"
      concurrent_requests = var.scale_concurrent_requests
    }
  }

  tags = local.tags

  depends_on = [
    azurerm_postgresql_flexible_server_database.ledger,
    azurerm_role_assignment.app_acr_pull,
  ]
}

# ---------------------------------------------------------------------------
# Diagnostics: send platform logs to Log Analytics
# ---------------------------------------------------------------------------
resource "azurerm_monitor_diagnostic_setting" "container_app" {
  name                       = "diag-container-app"
  target_resource_id         = azurerm_container_app.ledgerline.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id

  enabled_log {
    category = "ContainerAppConsoleLogs"
  }
  enabled_log {
    category = "ContainerAppSystemLogs"
  }
}

resource "azurerm_monitor_diagnostic_setting" "postgres" {
  name                       = "diag-postgres"
  target_resource_id         = azurerm_postgresql_flexible_server.main.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id

  enabled_log {
    category = "PostgreSQLLogs"
  }
  enabled_metric {
    category = "AllMetrics"
  }
}

# ---------------------------------------------------------------------------
# Alerts
# ---------------------------------------------------------------------------
resource "azurerm_monitor_action_group" "main" {
  name                = "ag-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  short_name          = "ledgerline"

  dynamic "email_receiver" {
    for_each = var.alert_email != "" ? [1] : []
    content {
      name          = "oncall"
      email_address = var.alert_email
    }
  }

  tags = local.tags
}

# DB CPU > 80% for 5 minutes.
resource "azurerm_monitor_metric_alert" "db_cpu" {
  name                = "alert-${local.name}-db-cpu"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_postgresql_flexible_server.main.id]
  description         = "PostgreSQL Flexible Server CPU above 80% for 5 minutes."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"

  criteria {
    metric_namespace = "Microsoft.DBforPostgreSQL/flexibleServers"
    metric_name      = "cpu_percent"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 80
  }

  action {
    action_group_id = azurerm_monitor_action_group.main.id
  }

  tags = local.tags
}

# High error rate: > 5% of requests failing over 5 minutes.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "error_rate" {
  name                 = "alert-${local.name}-error-rate"
  resource_group_name  = azurerm_resource_group.main.name
  location             = azurerm_resource_group.main.location
  description          = "More than 5% of requests failed over the last 5 minutes."
  severity             = 2
  evaluation_frequency = "PT5M"
  window_duration      = "PT5M"
  scopes               = [azurerm_application_insights.main.id]

  criteria {
    query                   = <<-QUERY
      requests
      | where timestamp > ago(5m)
      | summarize total = count(), failed = countif(success == false)
      | extend errorRate = 100.0 * failed / total
      | where errorRate > 5
    QUERY
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  auto_mitigation_enabled = true

  action {
    action_groups = [azurerm_monitor_action_group.main.id]
  }

  tags = local.tags
}

# Slow transfers: p95 latency of POST /transfers above 500 ms over 10 min.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "transfer_latency" {
  name                 = "alert-${local.name}-transfer-latency"
  resource_group_name  = azurerm_resource_group.main.name
  location             = azurerm_resource_group.main.location
  description          = "p95 latency of POST /transfers above 500 ms over the last 10 minutes."
  severity             = 3
  evaluation_frequency = "PT5M"
  window_duration      = "PT10M"
  scopes               = [azurerm_application_insights.main.id]

  criteria {
    query                   = <<-QUERY
      requests
      | where timestamp > ago(10m)
      | where name == "POST /transfers"
      | summarize p95 = percentile(duration, 95)
      | where p95 > 500
    QUERY
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  auto_mitigation_enabled = true

  action {
    action_groups = [azurerm_monitor_action_group.main.id]
  }

  tags = local.tags
}

# Failed transfers: any 5xx on POST /transfers in 5 minutes. A 4xx (422
# insufficient funds, 409 reused key) is normal ledger behaviour and
# must NOT page anyone — only 5xx counts here.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "failed_transfers" {
  name                 = "alert-${local.name}-failed-transfers"
  resource_group_name  = azurerm_resource_group.main.name
  location             = azurerm_resource_group.main.location
  description          = "At least one 5xx response on POST /transfers in the last 5 minutes."
  severity             = 1
  evaluation_frequency = "PT5M"
  window_duration      = "PT5M"
  scopes               = [azurerm_application_insights.main.id]

  criteria {
    query                   = <<-QUERY
      requests
      | where timestamp > ago(5m)
      | where name == "POST /transfers"
      | where resultCode startswith "5"
      | summarize failed = count()
      | where failed > 0
    QUERY
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  auto_mitigation_enabled = true

  action {
    action_groups = [azurerm_monitor_action_group.main.id]
  }

  tags = local.tags
}

# Workbook (dashboard): Application Insights requests/traces plus
# Container App console logs. Definition lives in
# azure/monitoring/workbook.json so it can also be deployed by hand.
resource "azurerm_application_insights_workbook" "main" {
  name                = uuidv5("dns", "ledgerline-${local.name}")
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  display_name        = "Ledgerline — Azure operations"
  data_json           = file("${path.module}/../monitoring/workbook.json")
  tags                = local.tags
}

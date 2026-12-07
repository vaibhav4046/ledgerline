// Ledgerline on Azure — Bicep (alternative IaC path)
//
// This deploys the SAME infrastructure as azure/terraform/. It is an
// ALTERNATIVE, not a second deployment: pick Terraform OR Bicep, never
// both against the same resource group, or the two tools will fight over
// the same resources.
//
// Deploy with:
//   az deployment group create \
//     --resource-group rg-ledgerline-prod \
//     --template-file azure/bicep/main.bicep \
//     --parameters azure/bicep/main.bicepparam
//
// Nothing here has been deployed yet. See azure/README.md for the
// measured results that are still missing.

targetScope = 'resourceGroup'

@description('Short prefix for resource names (lowercase, no spaces).')
@minLength(3)
param prefix string = 'ledgerline'

@description('Environment name, used in resource names and tags.')
@minLength(1)
param environment string = 'prod'

@description('Azure region. uksouth keeps data in the UK.')
param location string = resourceGroup().location

@description('Log Analytics / Application Insights retention, in days.')
param logRetentionDays int = 30

@description('PostgreSQL admin username. The password is generated and stored in Key Vault.')
param dbAdminUser string = 'ledgeradmin'

@description('PostgreSQL Flexible Server SKU. B1ms is the cheapest burstable tier.')
param dbSku string = 'Standard_B1ms'

@description('PostgreSQL storage in MB.')
param dbStorageMb int = 32768

@description('Point-in-time-restore retention, in days (7-35).')
param dbBackupRetentionDays int = 7

@description('Geo-redundant backups. Off by default (cost); enable for production DR.')
param dbGeoRedundantBackup bool = false

@description('Ledgerline image tag in ACR. Build and push it first — see azure/scripts/build-and-push.sh.')
param imageTag string = 'latest'

@description('Memory per app replica, e.g. "1Gi".')
param containerMemory string = '1Gi'

@description('Minimum Container App replicas. 1 keeps the service warm.')
param minReplicas int = 1

@description('Maximum Container App replicas.')
param maxReplicas int = 3

@description('Stripe TEST-mode secret key (sk_test_...). Empty disables Stripe; /payments/intents returns 503.')
@secure()
param stripeSecretKey string = ''

@description('Stripe webhook signing secret (whsec_...).')
@secure()
param stripeWebhookSecret string = ''

@description('Email address for alert notifications. Empty means no email receiver.')
param alertEmail string = ''

var name = '${prefix}-${environment}'
var tags = {
  project: 'ledgerline'
  environment: environment
  'managed-by': 'bicep'
}

// ---------------------------------------------------------------------------
// Observability: Log Analytics + Application Insights (workspace-based)
// ---------------------------------------------------------------------------
resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${name}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: logRetentionDays
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${name}'
  location: location
  tags: tags
  kind: 'java'
  properties: {
    Application_Type: 'java'
    WorkspaceResourceId: logAnalytics.id
    RetentionInDays: logRetentionDays
  }
}

// ---------------------------------------------------------------------------
// Networking: VNet, subnets, NSG, private DNS for PostgreSQL
// ---------------------------------------------------------------------------
resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-${name}'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: ['10.20.0.0/16'] }
    subnets: [
      {
        name: 'snet-apps'
        properties: {
          addressPrefix: '10.20.0.0/23'
          networkSecurityGroup: { id: nsgApps.id }
        }
      }
      {
        name: 'snet-db'
        properties: {
          addressPrefix: '10.20.4.0/24'
          delegations: [
            {
              name: 'postgres-delegation'
              properties: { serviceName: 'Microsoft.DBforPostgreSQL/flexibleServers' }
            }
          ]
        }
      }
    ]
  }
}

resource nsgApps 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${name}-apps'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'allow-https-in'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourcePortRange: '*'
          destinationPortRange: '443'
          sourceAddressPrefix: '*'
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

resource privateDnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = {
  name: 'privatelink.postgres.database.azure.com'
  location: 'global'
  tags: tags
}

resource privateDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = {
  parent: privateDnsZone
  name: 'vnet-link'
  location: 'global'
  properties: {
    virtualNetwork: { id: vnet.id }
    registrationEnabled: false
  }
}

// ---------------------------------------------------------------------------
// Key Vault: database password and Stripe test-mode keys
// ---------------------------------------------------------------------------
// The DB password is generated by the deploy script and written to Key
// Vault (see azure/scripts/deploy.sh). Bicep does not generate random
// passwords, so the vault is created here and the secret is populated
// by the script — the Terraform path generates it inline instead.
resource keyVault 'Microsoft.KeyVault/vaults@2024-11-01' = {
  name: 'kv-${replace(name, '-', '')}'
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: { family: 'A', name: 'standard' }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    enablePurgeProtection: true
  }
}

// ---------------------------------------------------------------------------
// Database: PostgreSQL Flexible Server 16 (matches the app's Postgres 16)
// ---------------------------------------------------------------------------
resource postgres 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: 'psql-${name}'
  location: location
  tags: tags
  sku: { name: dbSku, tier: startsWith(dbSku, 'Standard_B') ? 'Burstable' : 'GeneralPurpose' }
  properties: {
    version: '16'
    administratorLogin: dbAdminUser
    administratorLoginPassword: dbPassword
    storage: { storageSizeGB: dbStorageMb / 1024 }
    backup: {
      backupRetentionDays: dbBackupRetentionDays
      geoRedundantBackup: dbGeoRedundantBackup ? 'Enabled' : 'Disabled'
    }
    network: {
      delegatedSubnetResourceId: '${vnet.id}/subnets/snet-db'
      privateDnsZoneArmResourceId: privateDnsZone.id
      publicNetworkAccess: 'Disabled'
    }
    highAvailability: { mode: 'Disabled' }
  }
}

// The DB password is supplied at deploy time via the LEDGER_DB_PASSWORD
// environment variable (see main.bicepparam) or --parameters, and stored
// in Key Vault by the deploy script. It must never be written into this
// file or committed.
@secure()
@description('PostgreSQL admin password. Generate one per deployment; the deploy script writes it to Key Vault.')
param dbPassword string

resource postgresDb 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: postgres
  name: 'postgres'
  properties: { charset: 'UTF8', collation: 'en_US.utf8' }
}

// ---------------------------------------------------------------------------
// Container registry: Azure Container Registry (Basic)
// ---------------------------------------------------------------------------
resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  // BCP334 is a false positive here: prefix is minLength 3 and
  // environment minLength 1, so this name is always >= 7 chars.
  #disable-next-line BCP334
  name: 'acr${replace(name, '-', '')}'
  location: location
  tags: tags
  sku: { name: 'Basic' }
  properties: { adminUserEnabled: false }
}

// ---------------------------------------------------------------------------
// Compute: Azure Container Apps
// ---------------------------------------------------------------------------
// Why Container Apps and not App Service: the app already ships as a
// Docker image (see the repo Dockerfile), is stateless, and is configured
// entirely through environment variables. Container Apps runs that image
// as-is, gives HTTP ingress with liveness/readiness probes, scales on
// HTTP traffic, and needs no App Service plan sizing. The outbox sink
// stays on "log" here — no Kafka/Event Hubs is provisioned in this pack.

resource containerAppEnv 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${name}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
    vnetConfiguration: {
      infrastructureSubnetId: '${vnet.id}/subnets/snet-apps'
      internal: false
    }
  }
}

resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${name}-app'
  location: location
  tags: tags
}

resource acrPullRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, appIdentity.id, 'AcrPull')
  scope: acr
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource kvSecretsUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, appIdentity.id, 'KeyVaultSecretsUser')
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource containerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-${name}'
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${appIdentity.id}': {} }
  }
  properties: {
    managedEnvironmentId: containerAppEnv.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'http'
        traffic: [{ latestRevision: true, weight: 100 }]
      }
      registries: [
        {
          server: acr.properties.loginServer
          identity: appIdentity.id
        }
      ]
      secrets: concat(
        [{ name: 'db-password', value: dbPassword }],
        empty(stripeSecretKey) ? [] : [{ name: 'stripe-secret-key', value: stripeSecretKey }],
        empty(stripeWebhookSecret) ? [] : [{ name: 'stripe-webhook-secret', value: stripeWebhookSecret }]
      )
    }
    template: {
      containers: [
        {
          name: 'ledgerline'
          image: '${acr.properties.loginServer}/ledgerline:${imageTag}'
          resources: {
            cpu: json('0.5')
            memory: containerMemory
          }
          // Matches src/main/resources/application.yml and docker-compose.yml.
          env: concat(
            [
              {
                name: 'LEDGER_DB_URL'
                value: 'jdbc:postgresql://${postgres.properties.fullyQualifiedDomainName}:5432/postgres?currentSchema=ledger&sslmode=require'
              }
              { name: 'LEDGER_DB_USER', value: dbAdminUser }
              { name: 'LEDGER_DB_PASSWORD', secretRef: 'db-password' }
              { name: 'LEDGER_DB_SCHEMA', value: 'ledger' }
              { name: 'LEDGER_OUTBOX_SINK', value: 'log' }
              {
                name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
                value: appInsights.properties.ConnectionString
              }
              { name: 'MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE', value: 'health' }
            ],
            empty(stripeSecretKey) ? [] : [{ name: 'STRIPE_SECRET_KEY', secretRef: 'stripe-secret-key' }],
            empty(stripeWebhookSecret) ? [] : [{ name: 'STRIPE_WEBHOOK_SECRET', secretRef: 'stripe-webhook-secret' }]
          )
          probes: [
            {
              type: 'Liveness'
              httpGet: { path: '/actuator/health/liveness', port: 8080 }
            }
            {
              type: 'Readiness'
              httpGet: { path: '/actuator/health/readiness', port: 8080 }
            }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        rules: [
          {
            name: 'http-rule'
            http: { metadata: { concurrentRequests: '50' } }
          }
        ]
      }
    }
  }
  dependsOn: [postgresDb, acrPullRole]
}

// ---------------------------------------------------------------------------
// Diagnostics: send platform logs to Log Analytics
// ---------------------------------------------------------------------------
resource diagContainerApp 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-container-app'
  scope: containerApp
  properties: {
    workspaceId: logAnalytics.id
    logs: [
      { category: 'ContainerAppConsoleLogs', enabled: true }
      { category: 'ContainerAppSystemLogs', enabled: true }
    ]
  }
}

resource diagPostgres 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-postgres'
  scope: postgres
  properties: {
    workspaceId: logAnalytics.id
    logs: [{ category: 'PostgreSQLLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

// ---------------------------------------------------------------------------
// Alerts
// ---------------------------------------------------------------------------
resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: 'ag-${name}'
  location: 'global'
  tags: tags
  properties: {
    groupShortName: 'ledgerline'
    enabled: true
    emailReceivers: empty(alertEmail)
      ? []
      : [{ name: 'oncall', emailAddress: alertEmail, useCommonAlertSchema: true }]
  }
}

// DB CPU > 80% for 5 minutes.
resource alertDbCpu 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-${name}-db-cpu'
  location: 'global'
  tags: tags
  properties: {
    description: 'PostgreSQL Flexible Server CPU above 80% for 5 minutes.'
    severity: 2
    enabled: true
    scopes: [postgres.id]
    evaluationFrequency: 'PT1M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'HighCpu'
          metricNamespace: 'Microsoft.DBforPostgreSQL/flexibleServers'
          metricName: 'cpu_percent'
          operator: 'GreaterThan'
          threshold: 80
          timeAggregation: 'Average'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [{ actionGroupId: actionGroup.id }]
  }
}

// High error rate, slow transfers and failed transfers are scheduled-query
// (KQL) alerts against Application Insights. They are defined in
// azure/monitoring/alerts.bicep so this file stays readable; deploy that
// file after this one, or use the Terraform path, which includes them.
module alerts 'alerts.bicep' = {
  name: 'ledgerline-alerts'
  params: {
    name: name
    location: location
    actionGroupId: actionGroup.id
    appInsightsId: appInsights.id
    tags: tags
  }
}

// ---------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------
output resourceGroup string = resourceGroup().name
output appFqdn string = containerApp.properties.configuration.ingress.fqdn
output appUrl string = 'https://${containerApp.properties.configuration.ingress.fqdn}'
output containerRegistry string = acr.properties.loginServer
output postgresFqdn string = postgres.properties.fullyQualifiedDomainName
output keyVaultName string = keyVault.name
output applicationInsightsName string = appInsights.name
output logAnalyticsWorkspaceId string = logAnalytics.properties.customerId

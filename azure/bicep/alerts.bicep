// Ledgerline on Azure — scheduled-query (KQL) alert rules.
//
// Deployed as a module from azure/bicep/main.bicep. The three rules run
// against Application Insights (workspace-based, so the queries also work
// from Log Analytics):
//   1. error-rate        — > 5% of requests failed over 5 minutes
//   2. transfer-latency  — p95 of POST /transfers above 500 ms over 10 min
//   3. failed-transfers  — any 5xx on POST /transfers in 5 minutes
//
// A 4xx on /transfers (422 insufficient funds, 409 reused key) is normal
// ledger behaviour and must NOT page anyone — only 5xx counts.

targetScope = 'resourceGroup'

@description('Base name, e.g. ledgerline-prod.')
param name string

@description('Azure region.')
param location string

@description('Resource ID of the action group that receives the alerts.')
param actionGroupId string

@description('Resource ID of the Application Insights component.')
param appInsightsId string

@description('Tags applied to the alert rules.')
param tags object = {}

resource alertErrorRate 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${name}-error-rate'
  location: location
  tags: tags
  properties: {
    description: 'More than 5% of requests failed over the last 5 minutes.'
    displayName: 'alert-${name}-error-rate'
    severity: 2
    enabled: true
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    scopes: [appInsightsId]
    targetResourceTypes: ['Microsoft.Insights/components']
    criteria: {
      allOf: [
        {
          query: '''
            requests
            | where timestamp > ago(5m)
            | summarize total = count(), failed = countif(success == false)
            | extend errorRate = 100.0 * failed / total
            | where errorRate > 5
          '''
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: { numberOfEvaluationPeriods: 1, minFailingPeriodsToAlert: 1 }
        }
      ]
    }
    autoMitigate: true
    actions: { actionGroups: [actionGroupId] }
  }
}

resource alertTransferLatency 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${name}-transfer-latency'
  location: location
  tags: tags
  properties: {
    description: 'p95 latency of POST /transfers above 500 ms over the last 10 minutes.'
    displayName: 'alert-${name}-transfer-latency'
    severity: 3
    enabled: true
    evaluationFrequency: 'PT5M'
    windowSize: 'PT10M'
    scopes: [appInsightsId]
    targetResourceTypes: ['Microsoft.Insights/components']
    criteria: {
      allOf: [
        {
          query: '''
            requests
            | where timestamp > ago(10m)
            | where name == "POST /transfers"
            | summarize p95 = percentile(duration, 95)
            | where p95 > 500
          '''
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: { numberOfEvaluationPeriods: 1, minFailingPeriodsToAlert: 1 }
        }
      ]
    }
    autoMitigate: true
    actions: { actionGroups: [actionGroupId] }
  }
}

resource alertFailedTransfers 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${name}-failed-transfers'
  location: location
  tags: tags
  properties: {
    description: 'At least one 5xx response on POST /transfers in the last 5 minutes.'
    displayName: 'alert-${name}-failed-transfers'
    severity: 1
    enabled: true
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    scopes: [appInsightsId]
    targetResourceTypes: ['Microsoft.Insights/components']
    criteria: {
      allOf: [
        {
          query: '''
            requests
            | where timestamp > ago(5m)
            | where name == "POST /transfers"
            | where resultCode startswith "5"
            | summarize failed = count()
            | where failed > 0
          '''
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: { numberOfEvaluationPeriods: 1, minFailingPeriodsToAlert: 1 }
        }
      ]
    }
    autoMitigate: true
    actions: { actionGroups: [actionGroupId] }
  }
}

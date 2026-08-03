/*
  monitoring.bicep — Log Analytics workspace, action group, and metric alerts.

  Deploy this BEFORE the managed instance so the workspace ID is available for
  the instance's diagnostic settings.

  Note the deliberate thinness of the alert set: Microsoft.Sql/managedInstances
  exposes only 7 platform metrics (avg_cpu_percent, io_bytes_read, io_bytes_written,
  io_requests, reserved_storage_mb, storage_space_used_mb, virtual_core_count).
  There is no memory metric and nothing per-database. Anything deeper has to come
  from resource logs, database watcher, or in-engine DMVs.
*/

@description('Azure region.')
param location string

@description('Log Analytics workspace name.')
param workspaceName string

@description('Workspace retention in days (30 is the free floor; 90+ for anything audited).')
@minValue(30)
@maxValue(730)
param retentionInDays int = 90

@description('Email addresses to notify on alerts.')
param alertEmails array = []

@description('Reserved storage in GB — used to compute the storage-used alert threshold.')
param reservedStorageGB int

@description('Maximum IOPS for the chosen tier/vCore count — used for the IOPS alert threshold.')
param maxIops int

@description('Deploy metric alerts.')
param deployAlerts bool = true

@description('Resource tags.')
param tags object = {}

// ───────────────────────────────────────────────────────────────────────────────
resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: workspaceName
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: retentionInDays
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
    }
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = if (deployAlerts && !empty(alertEmails)) {
  name: 'ag-sqlmi-oncall'
  location: 'global'
  tags: tags
  properties: {
    groupShortName: 'sqlmiops'
    enabled: true
    emailReceivers: [
      for (email, i) in alertEmails: {
        name: 'email-${i}'
        emailAddress: email
        useCommonAlertSchema: true
      }
    ]
  }
}

output workspaceId string = workspace.id
output workspaceCustomerId string = workspace.properties.customerId
output actionGroupId string = (deployAlerts && !empty(alertEmails)) ? actionGroup.id : ''
// Thresholds computed here so the alert module downstream stays declarative.
output storageAlertThresholdMb int = reservedStorageGB * 1024 * 85 / 100
output iopsAlertThreshold int = maxIops * 90 / 100

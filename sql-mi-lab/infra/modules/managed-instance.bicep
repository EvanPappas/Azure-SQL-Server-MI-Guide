/*
  managed-instance.bicep — the SQL Managed Instance, its diagnostic settings,
  and the metric alerts that reference it.

  ⚠ FIRST DEPLOYMENT INTO AN EMPTY SUBNET TAKES 1.5–6 HOURS.
    A whole virtual cluster is being built. Subsequent instances in the same
    subnet take ~15–30 minutes. Set pipeline timeouts accordingly.

  ⚠ IMMUTABLE AFTER CREATION: `collation`, `timezoneId`, and the subnet's address
    range. Everything else can be changed later (see the guide, §10.1).
*/

// ── Identity & placement ──────────────────────────────────────────────────────
@description('Managed instance name (globally unique, lowercase, 3-63 chars).')
@minLength(3)
@maxLength(63)
param name string

@description('Azure region.')
param location string

@description('Resource ID of the subnet delegated to Microsoft.Sql/managedInstances.')
param subnetId string

// ── Compute & storage ─────────────────────────────────────────────────────────
@description('Service tier.')
@allowed(['GeneralPurpose', 'BusinessCritical'])
param tier string = 'GeneralPurpose'

@description('Hardware family. Gen5 = Standard-series, G8IM = Premium-series, G8IH = Premium-series memory optimized.')
@allowed(['Gen5', 'G8IM', 'G8IH'])
param family string = 'Gen5'

@description('vCores. Gen5: 4,8,16,24,32,40,64,80. Premium-series adds 6,10,12,20,48,56,96,128.')
@allowed([4, 6, 8, 10, 12, 16, 20, 24, 32, 40, 48, 56, 64, 80, 96, 128])
param vCores int = 8

@description('Reserved storage in GB. MUST be a multiple of 32. You are billed for reserved, not used.')
param storageSizeInGB int = 256

@description('''
Enable the Next-gen General Purpose service tier (Elastic SAN backed).
Same baseline price, better IOPS/throughput/latency, up to 32 TB and 500 databases,
and no per-file IOPS cap. Recommended for all new GP instances.
Not compatible with zoneRedundant.
''')
param isGeneralPurposeV2 bool = true

@description('''
Provisioned IOPS — Next-gen General Purpose only.
You get 3 IOPS free per GB of reserved storage (min 300). Set 0 to take the free
allocation only. Throughput = IOPS / 30 MB/s, capped per vCore count.
''')
param storageIOps int = 0

@description('''
Flexible memory in GB. 0 = use the default for the vCore count.
Currently available on premium-series hardware, locally redundant instances only.
''')
param memorySizeInGB int = 0

// ── Licensing & cost ──────────────────────────────────────────────────────────
@description('BasePrice = Azure Hybrid Benefit (~40% cheaper if you own SA-covered licences). LicenseIncluded = pay-as-you-go.')
@allowed(['BasePrice', 'LicenseIncluded'])
param licenseType string = 'LicenseIncluded'

// ── Availability ──────────────────────────────────────────────────────────────
@description('Zone redundancy. Business Critical only — NOT supported on Next-gen General Purpose.')
param zoneRedundant bool = false

@description('Backup storage redundancy. Local and Zone BLOCK geo-restore.')
@allowed(['Local', 'Zone', 'Geo', 'GeoZone'])
param backupStorageRedundancy string = 'Geo'

// ── Connectivity ──────────────────────────────────────────────────────────────
@description('Expose the public endpoint on port 3342. Leave false unless you have a specific need.')
param publicDataEndpointEnabled bool = false

@description('Redirect = lowest latency, needs ports 11000-11999 from client. Proxy = only 1433, use from on-prem.')
@allowed(['Proxy', 'Redirect', 'Default'])
param proxyOverride string = 'Redirect'

@description('Minimum TLS version. Set explicitly — find your old clients before you deploy, not after.')
@allowed(['1.0', '1.1', '1.2'])
param minimalTlsVersion string = '1.2'

// ── Engine configuration (IMMUTABLE where noted) ──────────────────────────────
@description('IMMUTABLE. Instance collation. Match your source SQL Server.')
param collation string = 'SQL_Latin1_General_CP1_CI_AS'

@description('IMMUTABLE. Instance time zone, e.g. "UTC" or "W. Europe Standard Time".')
param timezoneId string = 'UTC'

@description('AlwaysUpToDate = newest engine features. SQLServer2022 = pinned, so you can still restore back to SQL Server 2022.')
@allowed(['AlwaysUpToDate', 'SQLServer2022'])
param databaseFormat string = 'AlwaysUpToDate'

@description('Maintenance window resource ID. Empty = default (any day, 17:00-08:00 local). Changing this later creates a new VM group.')
param maintenanceConfigurationId string = ''

// ── Authentication ────────────────────────────────────────────────────────────
@description('SQL administrator login name.')
param administratorLogin string

@description('SQL administrator password.')
@secure()
param administratorLoginPassword string

@description('Display name of the Microsoft Entra group or user to make instance admin. Use a GROUP.')
param entraAdminName string = ''

@description('Object ID (SID) of the Entra admin principal.')
param entraAdminObjectId string = ''

@allowed(['Group', 'User', 'Application'])
param entraAdminPrincipalType string = 'Group'

@description('Entra tenant ID.')
param entraTenantId string = subscription().tenantId

@description('''
Disable SQL authentication entirely and require Microsoft Entra.
Strongly recommended, but set it AFTER you have verified the Entra admin works —
locking yourself out of a 4-hour deployment is a bad afternoon.
''')
param entraOnlyAuthentication bool = false

// ── Monitoring ────────────────────────────────────────────────────────────────
@description('Log Analytics workspace resource ID for diagnostic settings.')
param workspaceId string

@description('Action group resource ID for metric alerts. Empty = no alerts.')
param actionGroupId string = ''

@description('storage_space_used_mb threshold (85% of reserved).')
param storageAlertThresholdMb int

@description('io_requests threshold (90% of the tier max).')
param iopsAlertThreshold int

param tags object = {}

// ───────────────────────────────────────────────────────────────────────────────
var skuName = '${tier == 'GeneralPurpose' ? 'GP' : 'BC'}_${family}'
var useEntraAdmin = !empty(entraAdminName) && !empty(entraAdminObjectId)
var alertsEnabled = !empty(actionGroupId)

resource mi 'Microsoft.Sql/managedInstances@2025-02-01-preview' = {
  name: name
  location: location
  tags: tags
  // System-assigned identity lets the instance authenticate outbound (Key Vault
  // for CMK TDE, storage for backups to URL) without stored credentials.
  identity: {
    type: 'SystemAssigned'
  }
  sku: {
    name: skuName
    tier: tier
    family: family
    capacity: vCores
  }
  properties: {
    subnetId: subnetId
    vCores: vCores
    storageSizeInGB: storageSizeInGB
    isGeneralPurposeV2: tier == 'GeneralPurpose' ? isGeneralPurposeV2 : null
    storageIOps: (tier == 'GeneralPurpose' && isGeneralPurposeV2 && storageIOps > 0) ? storageIOps : null
    memorySizeInGB: memorySizeInGB > 0 ? memorySizeInGB : null

    licenseType: licenseType
    zoneRedundant: zoneRedundant
    requestedBackupStorageRedundancy: backupStorageRedundancy

    publicDataEndpointEnabled: publicDataEndpointEnabled
    proxyOverride: proxyOverride
    minimalTlsVersion: minimalTlsVersion

    collation: collation
    timezoneId: timezoneId
    databaseFormat: databaseFormat
    maintenanceConfigurationId: empty(maintenanceConfigurationId) ? null : maintenanceConfigurationId

    administratorLogin: administratorLogin
    administratorLoginPassword: administratorLoginPassword
    administrators: useEntraAdmin
      ? {
          administratorType: 'ActiveDirectory'
          login: entraAdminName
          sid: entraAdminObjectId
          principalType: entraAdminPrincipalType
          tenantId: entraTenantId
          azureADOnlyAuthentication: entraOnlyAuthentication
        }
      : null
  }
}

// ── Instance-level diagnostic settings ────────────────────────────────────────
// Categories available on Microsoft.Sql/managedInstances.
// SQLSecurityAuditEvents only produces data once SQL Audit is enabled
// (see security/security-config.sh).
resource miDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-to-law'
  scope: mi
  properties: {
    workspaceId: workspaceId
    logs: [
      { category: 'ResourceUsageStats', enabled: true }
      { category: 'SQLSecurityAuditEvents', enabled: true }
      { category: 'DevOpsOperationsAudit', enabled: true }
    ]
    metrics: [
      { category: 'AllMetrics', enabled: true }
    ]
  }
}

// ── Metric alerts ─────────────────────────────────────────────────────────────
resource cpuAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (alertsEnabled) {
  name: 'alert-${name}-cpu-high'
  location: 'global'
  tags: tags
  properties: {
    description: 'Instance CPU above 80% for 15 minutes.'
    severity: 2
    enabled: true
    scopes: [mi.id]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'cpu'
          metricName: 'avg_cpu_percent'
          metricNamespace: 'Microsoft.Sql/managedInstances'
          operator: 'GreaterThan'
          threshold: 80
          timeAggregation: 'Average'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [{ actionGroupId: actionGroupId }]
  }
}

resource storageAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (alertsEnabled) {
  name: 'alert-${name}-storage-high'
  location: 'global'
  tags: tags
  properties: {
    description: 'Instance storage above 85% of reserved. Running out of storage takes the instance down.'
    severity: 1
    enabled: true
    scopes: [mi.id]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT30M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'storage'
          metricName: 'storage_space_used_mb'
          metricNamespace: 'Microsoft.Sql/managedInstances'
          operator: 'GreaterThan'
          threshold: storageAlertThresholdMb
          timeAggregation: 'Average'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [{ actionGroupId: actionGroupId }]
  }
}

resource iopsAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (alertsEnabled) {
  name: 'alert-${name}-iops-near-cap'
  location: 'global'
  tags: tags
  properties: {
    description: 'IO requests above 90% of the tier maximum for 10 minutes — you are being throttled.'
    severity: 2
    enabled: true
    scopes: [mi.id]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'iops'
          metricName: 'io_requests'
          metricNamespace: 'Microsoft.Sql/managedInstances'
          operator: 'GreaterThan'
          threshold: iopsAlertThreshold
          timeAggregation: 'Average'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [{ actionGroupId: actionGroupId }]
  }
}

// Catches an unexpected scale up/down — someone changed vCores outside of IaC.
resource vcoreChangeAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (alertsEnabled) {
  name: 'alert-${name}-vcore-changed'
  location: 'global'
  tags: tags
  properties: {
    description: 'vCore count differs from the IaC-declared value. Configuration drift.'
    severity: 3
    enabled: true
    scopes: [mi.id]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'vcores'
          metricName: 'virtual_core_count'
          metricNamespace: 'Microsoft.Sql/managedInstances'
          operator: 'GreaterThan'
          threshold: vCores
          timeAggregation: 'Maximum'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [{ actionGroupId: actionGroupId }]
  }
}

output instanceId string = mi.id
output instanceName string = mi.name
output fqdn string = mi.properties.fullyQualifiedDomainName
output dnsZone string = mi.properties.dnsZone
output principalId string = mi.identity.principalId

/*
  main.bicep — Azure SQL Managed Instance, end to end.

  Scope: subscription (creates the resource group).

  Deploy:
    az deployment sub create \
      --name sqlmi-lab \
      --location eastus \
      --template-file infra/main.bicep \
      --parameters infra/main.bicepparam

  ⚠ The first instance in an empty subnet takes 1.5–6 hours to create.

  Re-deploying: set `deployNetwork = false` after the first run. Re-deploying the
  network module once an instance exists risks removing the service-injected
  NSG rules and routes. Always `what-if` first.
*/

targetScope = 'subscription'

// ── Core ──────────────────────────────────────────────────────────────────────
@description('Resource group name.')
param resourceGroupName string = 'rg-sqlmi-lab'

@description('Azure region. Check region availability for premium-series memory optimized hardware.')
param location string = 'eastus'

@description('Prefix for generated resource names.')
param namePrefix string = 'sqlmi'

@description('Environment tag.')
@allowed(['dev', 'test', 'prod'])
param environment string = 'dev'

// ── Network ───────────────────────────────────────────────────────────────────
@description('Deploy the network. Set to FALSE for every deployment after the first.')
param deployNetwork bool = true

param vnetAddressPrefix string = '10.10.0.0/16'

@description('Delegated subnet. /26 = 64 addresses, enough for ~3 GP instances in one VM group.')
param miSubnetPrefix string = '10.10.0.0/26'

param mgmtSubnetPrefix string = '10.10.1.0/24'

@description('CIDR allowed to connect on 1433. Default is the management subnet.')
param allowedClientCidr string = '10.10.1.0/24'

// ── Instance ──────────────────────────────────────────────────────────────────
@description('Managed instance name. Must be globally unique.')
param managedInstanceName string

@allowed(['GeneralPurpose', 'BusinessCritical'])
param tier string = 'GeneralPurpose'

@allowed(['Gen5', 'G8IM', 'G8IH'])
param family string = 'Gen5'

param vCores int = 8

@description('Multiple of 32.')
param storageSizeInGB int = 256

@description('Next-gen General Purpose. Recommended for new GP instances.')
param isGeneralPurposeV2 bool = true

@description('Provisioned IOPS (Next-gen GP only). 0 = free allocation of 3 IOPS/GB.')
param storageIOps int = 0

@description('Flexible memory in GB. 0 = default for the vCore count.')
param memorySizeInGB int = 0

@allowed(['BasePrice', 'LicenseIncluded'])
param licenseType string = 'LicenseIncluded'

param zoneRedundant bool = false

@allowed(['Local', 'Zone', 'Geo', 'GeoZone'])
param backupStorageRedundancy string = 'Geo'

param publicDataEndpointEnabled bool = false

@allowed(['Proxy', 'Redirect', 'Default'])
param proxyOverride string = 'Redirect'

@description('IMMUTABLE after creation.')
param collation string = 'SQL_Latin1_General_CP1_CI_AS'

@description('IMMUTABLE after creation.')
param timezoneId string = 'UTC'

@allowed(['AlwaysUpToDate', 'SQLServer2022'])
param databaseFormat string = 'AlwaysUpToDate'

// ── Auth ──────────────────────────────────────────────────────────────────────
param administratorLogin string = 'sqladmin'

@secure()
@description('Provide via --parameters or a Key Vault reference. Never commit this.')
param administratorLoginPassword string

param entraAdminName string = ''
param entraAdminObjectId string = ''

@allowed(['Group', 'User', 'Application'])
param entraAdminPrincipalType string = 'Group'

@description('Enable only after verifying the Entra admin can sign in.')
param entraOnlyAuthentication bool = false

// ── Monitoring ────────────────────────────────────────────────────────────────
param logAnalyticsRetentionDays int = 90

param alertEmails array = []

@description('''
Maximum IOPS for this tier/vCore combination, used to set the throttling alert.
Next-gen GP: 4v=6400, 8v=12800, 16v=25600, 24v=38400, 32v=51200, 40v=64000, 56v+=80000.
Business Critical: 4000 * vCores.
''')
param maxIops int = 12800

// ───────────────────────────────────────────────────────────────────────────────
var tags = {
  environment: environment
  workload: 'azure-sql-managed-instance'
  managedBy: 'bicep'
}

var vnetName = 'vnet-${namePrefix}-${environment}'
var miSubnetName = 'snet-${namePrefix}-mi'

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: resourceGroupName
  location: location
  tags: tags
}

module network 'modules/network.bicep' = if (deployNetwork) {
  name: 'deploy-network'
  scope: rg
  params: {
    location: location
    vnetName: vnetName
    vnetAddressPrefix: vnetAddressPrefix
    miSubnetName: miSubnetName
    miSubnetPrefix: miSubnetPrefix
    mgmtSubnetPrefix: mgmtSubnetPrefix
    allowedClientCidr: allowedClientCidr
    enableRedirectConnectionType: proxyOverride != 'Proxy'
    tags: tags
  }
}

// Computed by convention so it works whether or not the network module ran this
// time. The implicit dependency on `network` is preserved by the module ordering
// below (managedInstance consumes monitoring, and network has no consumers), so
// we add an explicit dependsOn there instead.
var miSubnetId = resourceId(
  subscription().subscriptionId,
  resourceGroupName,
  'Microsoft.Network/virtualNetworks/subnets',
  vnetName,
  miSubnetName
)

module monitoring 'modules/monitoring.bicep' = {
  name: 'deploy-monitoring'
  scope: rg
  params: {
    location: location
    workspaceName: 'law-${namePrefix}-${environment}'
    retentionInDays: logAnalyticsRetentionDays
    alertEmails: alertEmails
    reservedStorageGB: storageSizeInGB
    maxIops: maxIops
    deployAlerts: !empty(alertEmails)
    tags: tags
  }
}

module managedInstance 'modules/managed-instance.bicep' = {
  name: 'deploy-managed-instance'
  scope: rg
  dependsOn: [network]
  params: {
    name: managedInstanceName
    location: location
    subnetId: miSubnetId
    tier: tier
    family: family
    vCores: vCores
    storageSizeInGB: storageSizeInGB
    isGeneralPurposeV2: isGeneralPurposeV2
    storageIOps: storageIOps
    memorySizeInGB: memorySizeInGB
    licenseType: licenseType
    zoneRedundant: zoneRedundant
    backupStorageRedundancy: backupStorageRedundancy
    publicDataEndpointEnabled: publicDataEndpointEnabled
    proxyOverride: proxyOverride
    collation: collation
    timezoneId: timezoneId
    databaseFormat: databaseFormat
    administratorLogin: administratorLogin
    administratorLoginPassword: administratorLoginPassword
    entraAdminName: entraAdminName
    entraAdminObjectId: entraAdminObjectId
    entraAdminPrincipalType: entraAdminPrincipalType
    entraOnlyAuthentication: entraOnlyAuthentication
    workspaceId: monitoring.outputs.workspaceId
    actionGroupId: monitoring.outputs.actionGroupId
    storageAlertThresholdMb: monitoring.outputs.storageAlertThresholdMb
    iopsAlertThreshold: monitoring.outputs.iopsAlertThreshold
    tags: tags
  }
}

output resourceGroup string = rg.name
output instanceFqdn string = managedInstance.outputs.fqdn
output instanceDnsZone string = managedInstance.outputs.dnsZone
output instancePrincipalId string = managedInstance.outputs.principalId
output logAnalyticsWorkspaceId string = monitoring.outputs.workspaceId
output subnetId string = miSubnetId

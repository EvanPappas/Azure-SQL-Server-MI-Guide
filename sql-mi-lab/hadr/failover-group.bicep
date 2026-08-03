/*
  failover-group.bicep — cross-region DR for Azure SQL Managed Instance.

  Deploys, in the SECONDARY region:
    • VNet + delegated subnet + its OWN NSG and route table (never shared with the primary)
    • The secondary managed instance, DNS-zone-partnered with the primary
    • The instance failover group

  Deploy at RESOURCE GROUP scope, into the PRIMARY instance's resource group.
  (Resource groups are region-agnostic, so the DR resources can live there too.)
    az deployment group create -g rg-sqlmi-lab \
      --template-file hadr/failover-group.bicep \
      --parameters primaryLocation=eastus secondaryLocation=westus3 \
                   primaryInstanceName=mi-sqlmi-lab-01 \
                   primaryInstanceId=$(az sql mi show -g rg-sqlmi-lab -n mi-sqlmi-lab-01 --query id -o tsv) \
                   secondaryInstanceName=mi-sqlmi-lab-dr \
                   administratorLoginPassword="$MI_ADMIN_PASSWORD"

  ⚠ PREREQUISITES
    1. The primary instance already exists.
    2. The two VNets must be able to reach each other — global VNet peering
       (subnet created after 2020-09-09) or a gateway connection. Failover group
       replication uses the VNet-LOCAL endpoint only; public and private endpoints
       cannot carry it.
    3. `dnsZonePartner` must point at the primary instance's resource ID and can
       only be set AT CREATION of the secondary.
    4. The secondary must be in a different region, same subscription.

  ⚠ WHAT DOES NOT REPLICATE
    Only user databases replicate. Nothing about instance configuration does.
    After every change on the primary you must repeat it on the secondary:
      logins & server roles · SQL Agent jobs, alerts, operators · linked servers
      credentials · Database Mail profiles · TDE key configuration
      backup storage redundancy · long-term retention policies
      diagnostic settings · auditing · Defender for SQL configuration
    Configuration drift here is the single most common reason a DR drill fails.

  ⚠ COST
    The secondary is a full, fully-billed instance. Size it the same as the
    primary or you will discover your RTO is "however long a scale operation takes".
*/

@description('Azure region of the PRIMARY instance. The failover group resource is scoped to this region.')
param primaryLocation string

@description('Azure region for the SECONDARY instance. Must differ from the primary.')
param secondaryLocation string

@description('Name of the secondary managed instance. Globally unique.')
param secondaryInstanceName string

@description('Resource ID of the PRIMARY managed instance. Used for dnsZonePartner.')
param primaryInstanceId string

@description('Name of the primary managed instance (the failover group is created on it).')
param primaryInstanceName string

@description('Failover group name.')
param failoverGroupName string = 'fog-sqlmi'

// ── Secondary network ─────────────────────────────────────────────────────────
param secondaryVnetName string = 'vnet-sqlmi-dr'
param secondaryVnetAddressPrefix string = '10.20.0.0/16'
param secondarySubnetName string = 'snet-sqlmi-mi-dr'
param secondarySubnetPrefix string = '10.20.0.0/26'

@description('CIDR allowed to reach the secondary on 1433 (typically your DR app subnet).')
param allowedClientCidr string = '10.20.1.0/24'

// ── Secondary instance sizing — mirror the primary ────────────────────────────
@allowed(['GeneralPurpose', 'BusinessCritical'])
param tier string = 'GeneralPurpose'

@allowed(['Gen5', 'G8IM', 'G8IH'])
param family string = 'Gen5'

param vCores int = 8
param storageSizeInGB int = 256
param isGeneralPurposeV2 bool = true

@description('Use BasePrice on the secondary if you qualify for the DR licence benefit.')
@allowed(['BasePrice', 'LicenseIncluded'])
param licenseType string = 'LicenseIncluded'

@allowed(['Local', 'Zone', 'Geo', 'GeoZone'])
param backupStorageRedundancy string = 'Geo'

@description('MUST match the primary exactly. Collation is immutable.')
param collation string = 'SQL_Latin1_General_CP1_CI_AS'

@description('MUST match the primary exactly. Time zone is immutable.')
param timezoneId string = 'UTC'

param administratorLogin string = 'sqladmin'

@secure()
param administratorLoginPassword string

// ── Failover policy ───────────────────────────────────────────────────────────
@description('''
Manual is the right default for MI. Automatic failover reacts to Microsoft's
outage detection, which may fire for a transient condition you would rather ride
out. Practise a manual failover quarterly instead.
''')
@allowed(['Manual', 'Automatic'])
param readWriteFailoverPolicy string = 'Manual'

@description('Grace period before automatic failover. Ignored when the policy is Manual.')
param graceMinutes int = 60

@description('Geo = readable geo-secondary. Standby = DR only, cheaper licence treatment, not readable.')
@allowed(['Geo', 'Standby'])
param secondaryType string = 'Geo'

param tags object = {}

// ───────────────────────────────────────────────────────────────────────────────
var skuName = '${tier == 'GeneralPurpose' ? 'GP' : 'BC'}_${family}'

// Own NSG. Sharing an NSG between two peered MI subnets breaks BOTH of them.
resource drNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${secondarySubnetName}'
  location: secondaryLocation
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'allow-sql-1433-inbound'
        properties: {
          priority: 1000
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: allowedClientCidr
          sourcePortRange: '*'
          destinationAddressPrefix: secondarySubnetPrefix
          destinationPortRange: '1433'
        }
      }
      {
        // Replication between the two instances travels over the VNet-local
        // endpoint. Allow the primary subnet explicitly.
        name: 'allow-replication-from-primary'
        properties: {
          priority: 1010
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '10.10.0.0/16'
          sourcePortRange: '*'
          destinationAddressPrefix: secondarySubnetPrefix
          destinationPortRange: '5022'
          description: 'Distributed availability group replication from the primary region.'
        }
      }
    ]
  }
}

// Own route table. Also never shared.
resource drRouteTable 'Microsoft.Network/routeTables@2024-05-01' = {
  name: 'rt-${secondarySubnetName}'
  location: secondaryLocation
  tags: tags
  properties: {
    disableBgpRoutePropagation: false
    routes: []
  }
}

resource drVnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: secondaryVnetName
  location: secondaryLocation
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [secondaryVnetAddressPrefix] }
    subnets: [
      {
        name: secondarySubnetName
        properties: {
          addressPrefix: secondarySubnetPrefix
          networkSecurityGroup: { id: drNsg.id }
          routeTable: { id: drRouteTable.id }
          delegations: [
            {
              name: 'managedInstanceDelegation'
              properties: { serviceName: 'Microsoft.Sql/managedInstances' }
            }
          ]
        }
      }
    ]
  }
}

resource secondaryInstance 'Microsoft.Sql/managedInstances@2025-02-01-preview' = {
  name: secondaryInstanceName
  location: secondaryLocation
  tags: tags
  identity: { type: 'SystemAssigned' }
  sku: {
    name: skuName
    tier: tier
    family: family
    capacity: vCores
  }
  properties: {
    subnetId: '${drVnet.id}/subnets/${secondarySubnetName}'
    vCores: vCores
    storageSizeInGB: storageSizeInGB
    isGeneralPurposeV2: tier == 'GeneralPurpose' ? isGeneralPurposeV2 : null
    licenseType: licenseType
    requestedBackupStorageRedundancy: backupStorageRedundancy
    collation: collation
    timezoneId: timezoneId
    administratorLogin: administratorLogin
    administratorLoginPassword: administratorLoginPassword
    minimalTlsVersion: '1.2'
    publicDataEndpointEnabled: false
    proxyOverride: 'Redirect'
    // Binds the secondary's virtual cluster to the primary's DNS zone.
    // Settable only at creation.
    dnsZonePartner: primaryInstanceId
  }
}

resource primaryInstance 'Microsoft.Sql/managedInstances@2025-02-01-preview' existing = {
  name: primaryInstanceName
}

// NOTE THE RESOURCE TYPE. Instance failover groups are
// `Microsoft.Sql/locations/instanceFailoverGroups` — a child of the PRIMARY
// REGION, not of the instance. (`Microsoft.Sql/servers/failoverGroups` is the
// Azure SQL Database equivalent and does not apply here.)
// The name is '<primary-region>/<failover-group-name>'.
resource failoverGroup 'Microsoft.Sql/locations/instanceFailoverGroups@2023-08-01' = {
  name: '${primaryLocation}/${failoverGroupName}'
  properties: {
    managedInstancePairs: [
      {
        primaryManagedInstanceId: primaryInstanceId
        partnerManagedInstanceId: secondaryInstance.id
      }
    ]
    partnerRegions: [
      { location: secondaryLocation }
    ]
    readWriteEndpoint: {
      failoverPolicy: readWriteFailoverPolicy
      failoverWithDataLossGracePeriodMinutes: readWriteFailoverPolicy == 'Automatic' ? graceMinutes : null
    }
    readOnlyEndpoint: {
      // Enabled = the read-only listener also moves on failover.
      // Disabled = read-only traffic keeps hitting the old secondary. Enabled is
      // usually what you want; Disabled avoids surprising a reporting workload.
      failoverPolicy: 'Enabled'
    }
    // 'Geo' = a normal readable geo-secondary.
    // 'Standby' = DR-only, which qualifies for the cheaper DR licence treatment
    //             but cannot serve read-only traffic.
    secondaryType: secondaryType
  }
}

output secondaryInstanceId string = secondaryInstance.id
output secondaryFqdn string = secondaryInstance.properties.fullyQualifiedDomainName
// ★ Point your application at THESE. They survive a failover; the instance FQDNs do not.
output readWriteListener string = '${failoverGroupName}.${primaryInstance.properties.dnsZone}.database.windows.net'
output readOnlyListener string = '${failoverGroupName}.secondary.${primaryInstance.properties.dnsZone}.database.windows.net'

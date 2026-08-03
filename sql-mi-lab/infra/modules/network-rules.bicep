/*
  network-rules.bicep — safely ADD NSG rules and routes to a delegated SQL MI
  subnet after the instance exists.

  WHY THIS FILE EXISTS
  ─────────────────────────────────────────────────────────────────────────────
  Once a managed instance is in the subnet, Azure's network intent policy injects
  mandatory rules and routes named `Microsoft.Sql-managedInstances_UseOnly_mi-*`.

  If you re-deploy `network.bicep`, ARM sends a PUT for the whole NSG / route
  table with `securityRules` / `routes` as the complete desired state — which
  attempts to delete the service's entries. That either fails validation or
  leaves the instance unmanageable.

  This module declares ONLY child resources
  (`networkSecurityGroups/securityRules`, `routeTables/routes`) against an
  existing parent. Child-resource PUTs are additive and never touch siblings.

  Deploy at resource-group scope:
    az deployment group create -g rg-sqlmi-lab \
      --template-file infra/modules/network-rules.bicep \
      --parameters nsgName=nsg-snet-sqlmi-mi routeTableName=rt-snet-sqlmi-mi \
                   additionalClientCidrs="['10.20.0.0/16']" \
                   miSubnetPrefix=10.10.0.0/26

  RULES OF ENGAGEMENT
  - Never name your own rules with the `Microsoft.Sql-managedInstances_UseOnly_mi-`
    prefix. Service updates delete everything with that prefix and only recreate
    the mandatory entries.
  - Never depend on a service-managed rule staying where it is. Write your own.
  - The `..._mi-optional-*` rules and routes are being retired in a future service
    update. Replace them with explicit equivalents before that happens.
*/

@description('Name of the EXISTING NSG attached to the delegated subnet.')
param nsgName string

@description('Name of the EXISTING route table attached to the delegated subnet.')
param routeTableName string

@description('Address prefix of the delegated subnet (destination for inbound rules).')
param miSubnetPrefix string

@description('Extra client CIDRs that should be allowed to reach the instance on 1433.')
param additionalClientCidrs array = []

@description('Also open 11000-11999 for those CIDRs (Redirect connection type).')
param allowRedirectPorts bool = true

@description('Next-hop IP of a firewall NVA to force all outbound traffic through. Empty = no forced tunnel.')
param firewallApplianceIp string = ''

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' existing = {
  name: nsgName
}

resource routeTable 'Microsoft.Network/routeTables@2024-05-01' existing = {
  name: routeTableName
}

// Additive inbound rules — one per extra client CIDR.
resource clientRules 'Microsoft.Network/networkSecurityGroups/securityRules@2024-05-01' = [
  for (cidr, i) in additionalClientCidrs: {
    parent: nsg
    name: 'allow-sql-1433-client-${i}'
    properties: {
      priority: 1200 + i * 10
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Tcp'
      sourceAddressPrefix: cidr
      sourcePortRange: '*'
      destinationAddressPrefix: miSubnetPrefix
      destinationPortRange: '1433'
      description: 'Additional client range ${cidr} → VNet-local endpoint.'
    }
  }
]

resource redirectRules 'Microsoft.Network/networkSecurityGroups/securityRules@2024-05-01' = [
  for (cidr, i) in (allowRedirectPorts ? additionalClientCidrs : []): {
    parent: nsg
    name: 'allow-redirect-client-${i}'
    properties: {
      priority: 1300 + i * 10
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Tcp'
      sourceAddressPrefix: cidr
      sourcePortRange: '*'
      destinationAddressPrefix: miSubnetPrefix
      destinationPortRange: '11000-11999'
      description: 'Redirect connection type for ${cidr}.'
    }
  }
]

// Forced tunnelling through a firewall. Note: this does NOT break MI, because the
// service's own mandatory routes are more specific and take precedence for
// management traffic. Your NVA must still allow MI's outbound dependencies
// (Storage, AzureActiveDirectory, AzureMonitor on 443).
resource defaultRoute 'Microsoft.Network/routeTables/routes@2024-05-01' = if (!empty(firewallApplianceIp)) {
  parent: routeTable
  name: 'force-tunnel-to-firewall'
  properties: {
    addressPrefix: '0.0.0.0/0'
    nextHopType: 'VirtualAppliance'
    nextHopIpAddress: firewallApplianceIp
  }
}

/*
  network.bicep — VNet, NSG, route table and the delegated subnet for Azure SQL Managed Instance.

  ─────────────────────────────────────────────────────────────────────────────
  READ THIS BEFORE RE-DEPLOYING
  ─────────────────────────────────────────────────────────────────────────────
  Once a managed instance exists in the subnet, Azure attaches a *network intent
  policy* that injects mandatory NSG rules and routes named
  `Microsoft.Sql-managedInstances_UseOnly_mi-*`.

  ARM treats `securityRules` / `routes` / `subnets` as the complete desired state.
  Re-deploying this module after the instance exists can therefore try to delete
  the service-injected entries, which either fails validation or breaks the
  instance.

  → Deploy this module ONCE (set `deployNetwork = false` in main.bicepparam afterwards).
  → To add your own NSG rules later, use `network-rules.bicep`, which declares
    child resources against the EXISTING NSG/route table and never PUTs the parent.
  → Always run `az deployment ... what-if` before any re-deploy.
  ─────────────────────────────────────────────────────────────────────────────
*/

@description('Azure region.')
param location string

@description('Name of the virtual network.')
param vnetName string

@description('VNet address space, e.g. 10.10.0.0/16.')
param vnetAddressPrefix string

@description('Name of the subnet that will be delegated to SQL Managed Instance.')
param miSubnetName string

@description('''
Address prefix of the delegated subnet.
Size it with: 5 + (gp * 4) + (bc * 10) + (bc_zr * 2) + (vmg * 8), rounded up to a power of 2.
/27 is the hard minimum (32 addresses). /26 is the practical minimum. /24 for production.
''')
param miSubnetPrefix string

@description('Address prefix for the management/jumpbox subnet.')
param mgmtSubnetPrefix string

@description('Source CIDR allowed to reach the instance on 1433 (your app subnet or on-prem range).')
param allowedClientCidr string

@description('Allow the Redirect connection type (ports 11000-11999). Lower latency, in-VNet clients only.')
param enableRedirectConnectionType bool = true

@description('Resource tags.')
param tags object = {}

// ───────────────────────────────────────────────────────────────────────────────
// Network security group
// One NSG per delegated subnet. NEVER share an NSG between two MI subnets — the
// service-injected rules reference specific subnet prefixes and will collide.
// ───────────────────────────────────────────────────────────────────────────────
resource miNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${miSubnetName}'
  location: location
  tags: tags
  properties: {
    securityRules: concat(
      [
        // Inbound: client access to the data endpoint.
        {
          name: 'allow-sql-1433-inbound'
          properties: {
            priority: 1000
            direction: 'Inbound'
            access: 'Allow'
            protocol: 'Tcp'
            sourceAddressPrefix: allowedClientCidr
            sourcePortRange: '*'
            destinationAddressPrefix: miSubnetPrefix
            destinationPortRange: '1433'
            description: 'Client connections to the VNet-local endpoint.'
          }
        }
        // Inbound: deny everything else from the internet, explicitly and loudly.
        {
          name: 'deny-all-inbound-internet'
          properties: {
            priority: 4000
            direction: 'Inbound'
            access: 'Deny'
            protocol: '*'
            sourceAddressPrefix: 'Internet'
            sourcePortRange: '*'
            destinationAddressPrefix: '*'
            destinationPortRange: '*'
            description: 'Belt and braces. The public endpoint (3342) is disabled by default anyway.'
          }
        }
        // Outbound: MI needs to reach Azure Storage for backups and Entra ID for auth.
        {
          name: 'allow-storage-outbound'
          properties: {
            priority: 1100
            direction: 'Outbound'
            access: 'Allow'
            protocol: 'Tcp'
            sourceAddressPrefix: miSubnetPrefix
            sourcePortRange: '*'
            destinationAddressPrefix: 'Storage'
            destinationPortRange: '443'
            description: 'Automated backups and the storage dependency of the data plane.'
          }
        }
        {
          name: 'allow-entra-outbound'
          properties: {
            priority: 1110
            direction: 'Outbound'
            access: 'Allow'
            protocol: 'Tcp'
            sourceAddressPrefix: miSubnetPrefix
            sourcePortRange: '*'
            destinationAddressPrefix: 'AzureActiveDirectory'
            destinationPortRange: '443'
            description: 'Microsoft Entra authentication.'
          }
        }
        {
          name: 'allow-monitor-outbound'
          properties: {
            priority: 1120
            direction: 'Outbound'
            access: 'Allow'
            protocol: 'Tcp'
            sourceAddressPrefix: miSubnetPrefix
            sourcePortRange: '*'
            destinationAddressPrefix: 'AzureMonitor'
            destinationPortRange: '443'
            description: 'Telemetry and diagnostic settings export.'
          }
        }
      ],
      // Inbound: Redirect connection type. Only needed for clients inside the VNet.
      enableRedirectConnectionType
        ? [
            {
              name: 'allow-redirect-11000-11999-inbound'
              properties: {
                priority: 1010
                direction: 'Inbound'
                access: 'Allow'
                protocol: 'Tcp'
                sourceAddressPrefix: allowedClientCidr
                sourcePortRange: '*'
                destinationAddressPrefix: miSubnetPrefix
                destinationPortRange: '11000-11999'
                description: 'Redirect connection type: client talks directly to the node after handshake.'
              }
            }
          ]
        : []
    )
  }
}

// ───────────────────────────────────────────────────────────────────────────────
// Route table
// Required on the delegated subnet. The service injects its own mandatory routes.
// Add your own here — e.g. a 0.0.0.0/0 route through a firewall NVA.
// One route table per delegated subnet. Never shared.
// ───────────────────────────────────────────────────────────────────────────────
resource miRouteTable 'Microsoft.Network/routeTables@2024-05-01' = {
  name: 'rt-${miSubnetName}'
  location: location
  tags: tags
  properties: {
    // Must stay false: BGP route propagation is needed if you peer to an
    // ExpressRoute/VPN gateway and want on-prem routes to reach the instance.
    disableBgpRoutePropagation: false
    routes: []
  }
}

// ───────────────────────────────────────────────────────────────────────────────
// Virtual network + subnets
//
// Subnets are declared INLINE here (matching Microsoft's own quickstart template).
// Standalone `virtualNetworks/subnets` resources combined with a VNet that omits
// `subnets` cause ARM to delete subnets on re-deploy. Pick one style; this is it.
// ───────────────────────────────────────────────────────────────────────────────
resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [vnetAddressPrefix]
    }
    subnets: [
      {
        name: miSubnetName
        properties: {
          addressPrefix: miSubnetPrefix
          networkSecurityGroup: { id: miNsg.id }
          routeTable: { id: miRouteTable.id }
          // THE critical line. Delegation triggers the network intent policy.
          delegations: [
            {
              name: 'managedInstanceDelegation'
              properties: {
                serviceName: 'Microsoft.Sql/managedInstances'
              }
            }
          ]
          // Constraints worth remembering: MI does not support Azure NAT Gateway,
          // must not be in a dual-stack IPv4/IPv6 subnet, and cannot be in a VNet
          // with VNet encryption enabled.
        }
      }
      {
        // Jumpbox / Bastion-host subnet so you can actually connect to the instance.
        name: 'snet-management'
        properties: {
          addressPrefix: mgmtSubnetPrefix
        }
      }
    ]
  }
}

output vnetId string = vnet.id
output miSubnetId string = '${vnet.id}/subnets/${miSubnetName}'
output mgmtSubnetId string = '${vnet.id}/subnets/snet-management'
output nsgName string = miNsg.name
output routeTableName string = miRouteTable.name

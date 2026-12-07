// VNet, subnets, NSG and (optionally) the forced-tunnelling route table.
// Subnets are declared inline so the deployment is deterministic.

@description('Azure region.')
param location string

@description('Prefix applied to every resource name.')
param namePrefix string

@description('VNet address space.')
param vnetAddressPrefix string

param hostsSubnetPrefix string
param pgSubnetPrefix string
param peSubnetPrefix string
param firewallSubnetPrefix string

@description('Subnet for the coordinator. Empty disables it and its subnet is not created.')
param coordSubnetPrefix string = ''

@description('Subnet carrying the Private Link Service NAT addresses. Empty disables it.')
param plsSubnetPrefix string = ''

@description('Subnet for the infra-TAK services host. Empty disables it.')
param servicesSubnetPrefix string = ''

@description('Private source range the TAK clients arrive from (ExpressRoute / VPN / private APN).')
param clientSourcePrefix string

@description('Private source range allowed to reach SSH and the infra-TAK console.')
param mgmtSourcePrefix string

@description('''A load balancer sits in front of the hosts. Only then is there anything to
answer a health probe, so only then is the probe rule worth a hole in the NSG.''')
param enableLoadBalancer bool = false

@description('''More than one host, so the VXLAN overlay exists. With one host there is no
overlay, no peer to reach over it, and nothing listening on 4789.''')
param clusterMode bool = false

@allowed([ 'none', 'natGateway', 'firewall', 'onprem' ])
param egressMode string

@description('NAT gateway resource id, when egressMode is natGateway.')
param natGatewayId string = ''

@description('Next hop for 0.0.0.0/0 when egressMode is firewall or onprem.')
param egressNextHopIp string = ''

param tags object = {}

var needsRouteTable = egressMode == 'firewall' || egressMode == 'onprem'

// Rules that only make sense when the thing they describe was built. Each was
// unconditional, so a single-box deployment carried three holes for a load balancer, an
// overlay and a coordinator VM that do not exist - and the coordinator one fell back to
// mgmtSourcePrefix, making it an exact duplicate of allow-mgmt under a misleading name.
//
// concat() rather than the spread operator: spread needs Bicep 0.28, and preflight.sh
// only asks for 0.22.6.
var probeRule = enableLoadBalancer ? [
  {
    name: 'allow-lb-health-probe'
    properties: {
      priority: 110
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Tcp'
      sourceAddressPrefix: 'AzureLoadBalancer'
      sourcePortRange: '*'
      destinationAddressPrefix: hostsSubnetPrefix
      destinationPortRange: '8080'
      description: 'tak-coherence health endpoint. The probe must reflect cluster coherence, not just the port.'
    }
  }
] : []

var overlayRule = clusterMode ? [
  {
    name: 'allow-vxlan-between-hosts'
    properties: {
      priority: 120
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Udp'
      sourceAddressPrefix: hostsSubnetPrefix
      sourcePortRange: '*'
      destinationAddressPrefix: hostsSubnetPrefix
      destinationPortRange: '4789'
      description: 'The only inter-host port the VNet ever sees. Ignite and NATS ride inside the overlay.'
    }
  }
] : []

var coordSshRule = empty(coordSubnetPrefix) ? [] : [
  {
    name: 'allow-coordinator-ssh'
    properties: {
      priority: 125
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Tcp'
      sourceAddressPrefix: coordSubnetPrefix
      sourcePortRange: '*'
      destinationAddressPrefix: hostsSubnetPrefix
      destinationPortRange: '22'
      description: 'The coordinator drives Ansible and restart-on-heal. Hosts hold no key for each other, so this is the only automated SSH path into them.'
    }
  }
]

// Nuthatch on the coordinator (the cluster's management VM) checks each host from outside:
// ping, and TAK's client ports. Everything else it learns from checkd-agent on the host,
// which connects out to the coordinator.
var coordMonitorRules = empty(coordSubnetPrefix) ? [] : [
  {
    name: 'allow-coordinator-checks'
    properties: {
      priority: 126
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Tcp'
      sourceAddressPrefix: coordSubnetPrefix
      sourcePortRange: '*'
      destinationAddressPrefix: hostsSubnetPrefix
      destinationPortRanges: [ '8089', '8443', '8446' ]
      description: 'Nuthatch on the coordinator checks that TAK answers on its client ports.'
    }
  }
  {
    name: 'allow-coordinator-ping'
    properties: {
      priority: 127
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Icmp'
      sourceAddressPrefix: coordSubnetPrefix
      sourcePortRange: '*'
      destinationAddressPrefix: hostsSubnetPrefix
      destinationPortRange: '*'
      description: 'Nuthatch on the coordinator: is the host up.'
    }
  }
]

var coordSshRuleSvc = empty(coordSubnetPrefix) ? [] : [
  {
    name: 'allow-coordinator-ssh'
    properties: {
      priority: 196
      direction: 'Inbound'
      access: 'Allow'
      protocol: 'Tcp'
      sourceAddressPrefix: coordSubnetPrefix
      sourcePortRange: '*'
      destinationAddressPrefix: servicesSubnetPrefix
      destinationPortRange: '22'
      description: 'The coordinator drives Ansible on this host too.'
    }
  }
]

resource nsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: '${namePrefix}-HOSTS-NSG'
  location: location
  tags: tags
  properties: {
    securityRules: concat([
      {
        name: 'allow-tak-clients'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          // With Private Link in front, the hosts never see the client range: PLS
          // source-NATs, so the arriving address is from ${namePrefix}-PLS-SNET. Both are listed
          // because clientSourcePrefix still applies to any directly routed path.
          sourceAddressPrefixes: empty(plsSubnetPrefix)
            ? [ clientSourcePrefix ]
            : [ clientSourcePrefix, plsSubnetPrefix ]
          sourcePortRange: '*'
          destinationAddressPrefix: hostsSubnetPrefix
          destinationPortRanges: [ '443', '8089', '8443', '8446' ]
          description: 'CoT, cert-auth API, enrolment and web. L4 only - client certs must reach TAK intact.'
        }
      }
      {
        name: 'allow-mgmt'
        properties: {
          priority: 130
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: mgmtSourcePrefix
          sourcePortRange: '*'
          destinationAddressPrefix: hostsSubnetPrefix
          destinationPortRanges: [ '22', '5001' ]
          description: 'Human break-glass: SSH and the infra-TAK console, per host - never through the load balancer.'
        }
      }
      {
        name: 'deny-all-inbound'
        properties: {
          priority: 4096
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ], probeRule, overlayRule, coordSshRule, coordMonitorRules)
  }
}

resource servicesNsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = if (!empty(servicesSubnetPrefix)) {
  name: '${namePrefix}-SVC-NSG'
  location: location
  tags: tags
  properties: {
    securityRules: concat([
      {
        name: 'allow-service-clients'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          // Same reasoning as the TAK hosts: behind Private Link the arriving address
          // is a PLS NAT address, not the client range.
          sourceAddressPrefixes: empty(plsSubnetPrefix)
            ? [ clientSourcePrefix ]
            : [ clientSourcePrefix, plsSubnetPrefix ]
          sourcePortRange: '*'
          destinationAddressPrefix: servicesSubnetPrefix
          destinationPortRanges: [ '443', '1935', '8554', '8888', '8889', '9000', '9001' ]
          description: 'Web estate on 443; MediaMTX on 1935/8554/8888/8889; Federation Hub on 9000/9001. Trim to what is in use.'
        }
      }
      {
        name: 'allow-lb-health-probe'
        properties: {
          priority: 110
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: 'AzureLoadBalancer'
          sourcePortRange: '*'
          destinationAddressPrefix: servicesSubnetPrefix
          destinationPortRange: '443'
        }
      }
      {
        name: 'allow-from-tak-hosts'
        properties: {
          priority: 120
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: hostsSubnetPrefix
          sourcePortRange: '*'
          destinationAddressPrefix: servicesSubnetPrefix
          destinationPortRange: '443'
          description: 'TAK reaching the SSO broker for console and portal authentication.'
        }
      }
      {
        name: 'allow-mgmt'
        properties: {
          priority: 130
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: mgmtSourcePrefix
          sourcePortRange: '*'
          destinationAddressPrefix: servicesSubnetPrefix
          destinationPortRanges: [ '22', '5001' ]
          description: 'Human break-glass and the infra-TAK console on this host.'
        }
      }
      {
        name: 'deny-all-inbound'
        properties: {
          priority: 4096
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ], coordSshRuleSvc)
  }
}

resource coordNsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = if (!empty(coordSubnetPrefix)) {
  name: '${namePrefix}-COORD-NSG'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'allow-mgmt-ssh'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: mgmtSourcePrefix
          sourcePortRange: '*'
          destinationAddressPrefix: coordSubnetPrefix
          destinationPortRange: '22'
          description: 'Ansible and the operator. No client traffic ever reaches the coordinator.'
        }
      }
      {
        name: 'allow-mgmt-console'
        properties: {
          priority: 110
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: mgmtSourcePrefix
          sourcePortRange: '*'
          destinationAddressPrefix: coordSubnetPrefix
          destinationPortRanges: [ '5001', '7780' ]
          description: 'The management VM: infra-TAK console with Cluster operations (5001), Nuthatch (7780).'
        }
      }
      {
        name: 'allow-agents'
        properties: {
          priority: 120
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: hostsSubnetPrefix
          sourcePortRange: '*'
          destinationAddressPrefix: coordSubnetPrefix
          destinationPortRange: '4730'
          description: 'checkd-agent on each TAK host connects to checkd here (TLS, per-host certificate).'
        }
      }
      {
        name: 'deny-all-inbound'
        properties: {
          priority: 4096
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource routeTable 'Microsoft.Network/routeTables@2023-11-01' = if (needsRouteTable) {
  name: '${namePrefix}-HOSTS-RT'
  location: location
  tags: tags
  properties: {
    disableBgpRoutePropagation: false
    routes: [
      {
        name: 'default-via-egress'
        // An ExpressRoute or VPN gateway is the next hop when no appliance address is given.
        properties: empty(egressNextHopIp)
          ? {
              addressPrefix: '0.0.0.0/0'
              nextHopType: 'VirtualNetworkGateway'
            }
          : {
              addressPrefix: '0.0.0.0/0'
              nextHopType: 'VirtualAppliance'
              nextHopIpAddress: egressNextHopIp
            }
      }
    ]
  }
}

var hostsSubnet = {
  name: '${namePrefix}-HOSTS-SNET'
  properties: {
    addressPrefix: hostsSubnetPrefix
    networkSecurityGroup: { id: nsg.id }
    natGateway: egressMode == 'natGateway' ? { id: natGatewayId } : null
    routeTable: needsRouteTable ? { id: routeTable.id } : null
  }
}

var pgSubnet = {
  name: '${namePrefix}-PG-SNET'
  properties: {
    addressPrefix: pgSubnetPrefix
    delegations: [
      {
        name: 'pg-flexible'
        properties: { serviceName: 'Microsoft.DBforPostgreSQL/flexibleServers' }
      }
    ]
  }
}

var peSubnet = {
  name: '${namePrefix}-PE-SNET'
  properties: {
    addressPrefix: peSubnetPrefix
    privateEndpointNetworkPolicies: 'Disabled'
  }
}

var coordSubnet = {
  name: '${namePrefix}-COORD-SNET'
  properties: {
    addressPrefix: coordSubnetPrefix
    networkSecurityGroup: empty(coordSubnetPrefix) ? null : { id: coordNsg.id }
    natGateway: egressMode == 'natGateway' ? { id: natGatewayId } : null
    routeTable: needsRouteTable ? { id: routeTable.id } : null
  }
}

var servicesSubnet = {
  name: '${namePrefix}-SVC-SNET'
  properties: {
    addressPrefix: servicesSubnetPrefix
    networkSecurityGroup: empty(servicesSubnetPrefix) ? null : { id: servicesNsg.id }
    natGateway: egressMode == 'natGateway' ? { id: natGatewayId } : null
    routeTable: needsRouteTable ? { id: routeTable.id } : null
  }
}

var plsSubnet = {
  name: '${namePrefix}-PLS-SNET'
  properties: {
    addressPrefix: plsSubnetPrefix
    // Required by Private Link Service. Without this the PLS cannot be created.
    privateLinkServiceNetworkPolicies: 'Disabled'
  }
}

var fwSubnet = {
  name: 'AzureFirewallSubnet'
  properties: { addressPrefix: firewallSubnetPrefix }
}

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: '${namePrefix}-VNET'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [ vnetAddressPrefix ] }
    subnets: concat(
      [ hostsSubnet, peSubnet ],
      // Only exists for vnetInjection. A delegated subnet can hold nothing else, so in
      // privateEndpoint mode carving one would burn a /24 of spoke space for no tenant.
      empty(pgSubnetPrefix) ? [] : [ pgSubnet ],
      empty(coordSubnetPrefix) ? [] : [ coordSubnet ],
      empty(plsSubnetPrefix) ? [] : [ plsSubnet ],
      empty(servicesSubnetPrefix) ? [] : [ servicesSubnet ],
      egressMode == 'firewall' ? [ fwSubnet ] : []
    )
  }
}

output vnetId string = vnet.id
output vnetName string = vnet.name
output hostsSubnetId string = '${vnet.id}/subnets/${namePrefix}-HOSTS-SNET'
output pgSubnetId string = '${vnet.id}/subnets/${namePrefix}-PG-SNET'
output peSubnetId string = '${vnet.id}/subnets/${namePrefix}-PE-SNET'
output firewallSubnetId string = '${vnet.id}/subnets/AzureFirewallSubnet'
output coordSubnetId string = '${vnet.id}/subnets/${namePrefix}-COORD-SNET'
output plsSubnetId string = '${vnet.id}/subnets/${namePrefix}-PLS-SNET'
output servicesSubnetId string = '${vnet.id}/subnets/${namePrefix}-SVC-SNET'

// Azure Firewall with an FQDN allowlist. Keeps infra-TAK's update path working
// and gives infosec an audit trail of everything the hosts reach.
//
// The firewall always takes the first usable address in AzureFirewallSubnet, which
// is why the route table in network.bicep can point at it without a dependency cycle.

param location string
param namePrefix string
param firewallSubnetId string
@description('Source prefixes allowed out - every subnet routed through this firewall.')
param sourcePrefixes array
param tags object = {}

@description('FQDNs the hosts are allowed to reach over HTTP/HTTPS.')
param allowedFqdns array = [
  '*.ubuntu.com'
  '*.canonical.com'
  'packages.microsoft.com'
  '*.docker.io'
  '*.docker.com'
  'production.cloudflare.docker.com'
  'ghcr.io'
  '*.githubusercontent.com'
  'github.com'
  'api.github.com'
  'codeload.github.com'
  'registry.npmjs.org'
  'pypi.org'
  'files.pythonhosted.org'
]

resource pip 'Microsoft.Network/publicIPAddresses@2023-11-01' = {
  name: '${namePrefix}-FW-PIP'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

resource policy 'Microsoft.Network/firewallPolicies@2023-11-01' = {
  name: '${namePrefix}-FW-POLICY'
  location: location
  tags: tags
  properties: {
    sku: { tier: 'Standard' }
    threatIntelMode: 'Alert'
  }
}

resource rules 'Microsoft.Network/firewallPolicies/ruleCollectionGroups@2023-11-01' = {
  parent: policy
  name: 'tak-egress'
  properties: {
    priority: 200
    ruleCollections: [
      {
        ruleCollectionType: 'FirewallPolicyFilterRuleCollection'
        name: 'net-allow'
        priority: 200
        action: { type: 'Allow' }
        rules: [
          {
            ruleType: 'NetworkRule'
            name: 'dns-and-ntp'
            ipProtocols: [ 'TCP', 'UDP' ]
            sourceAddresses: sourcePrefixes
            destinationAddresses: [ '*' ]
            destinationPorts: [ '53', '123' ]
          }
        ]
      }
      {
        ruleCollectionType: 'FirewallPolicyFilterRuleCollection'
        name: 'app-allow'
        priority: 300
        action: { type: 'Allow' }
        rules: [
          {
            ruleType: 'ApplicationRule'
            name: 'package-and-image-sources'
            sourceAddresses: sourcePrefixes
            targetFqdns: allowedFqdns
            protocols: [
              { protocolType: 'Http', port: 80 }
              { protocolType: 'Https', port: 443 }
            ]
          }
        ]
      }
    ]
  }
}

resource firewall 'Microsoft.Network/azureFirewalls@2023-11-01' = {
  name: '${namePrefix}-FW'
  location: location
  tags: tags
  properties: {
    sku: { name: 'AZFW_VNet', tier: 'Standard' }
    firewallPolicy: { id: policy.id }
    ipConfigurations: [
      {
        name: 'ipconfig'
        properties: {
          subnet: { id: firewallSubnetId }
          publicIPAddress: { id: pip.id }
        }
      }
    ]
  }
  dependsOn: [ rules ]
}

output firewallPrivateIp string = firewall.properties.ipConfigurations[0].properties.privateIPAddress

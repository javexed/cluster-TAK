// NAT gateway for outbound-only internet. The VMs still have no public IP;
// the public address lives on the gateway. Choose egressMode 'onprem' instead
// if no Azure public address is acceptable at all.

param location string
param namePrefix string
param zone string = '1'
param tags object = {}

resource pip 'Microsoft.Network/publicIPAddresses@2023-11-01' = {
  name: '${namePrefix}-NAT-PIP'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  zones: [ zone ]
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
    idleTimeoutInMinutes: 10
  }
}

resource natGw 'Microsoft.Network/natGateways@2023-11-01' = {
  name: '${namePrefix}-NATGW'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  zones: [ zone ]
  properties: {
    idleTimeoutInMinutes: 10
    publicIpAddresses: [ { id: pip.id } ]
  }
}

output natGatewayId string = natGw.id
output egressPublicIp string = pip.properties.ipAddress

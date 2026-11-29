// Private Link Service in front of the internal load balancer.
//
// This is the boundary between the consumer network and the TAK VNet. The consumer creates a private
// endpoint pointing at this service's alias; nothing is peered, nothing is routed, and the
// two address spaces never meet. Connections are approved per consumer.
//
// It stays L4. TLS runs end to end to TAK, so client certificates on 8443/8446 survive -
// which is the whole reason this is a Private Link Service over an L4 load balancer rather
// than an Application Gateway or an App Service.
//
// Known trade, accepted deliberately: PLS source-NATs, so TAK sees a NAT address from
// plsNatSubnet instead of the device's own address. Azure's remedy is TCP Proxy protocol
// v2, which prepends a PROXY header that TAK cannot parse, so it stays OFF. Device identity
// still comes from the client certificate and the CoT UID; it is network-level attribution
// in the logs that is lost. Size the NAT subnet with that in mind - the addresses here are
// what will appear in TAK's connection logs.

param location string
param namePrefix string

@description('Subnet carrying the PLS NAT addresses. Must have privateLinkServiceNetworkPolicies disabled.')
param natSubnetId string

@description('Frontend IP configuration of the internal Standard load balancer.')
param frontendIpConfigId string

@description('''Number of NAT addresses. Each supports roughly 64k concurrent connections to
a given backend port. Three is ample for a TAK fleet and gives headroom per AZ.''')
@minValue(1)
@maxValue(8)
param natIpCount int = 3

@description('''Subscription IDs allowed to see and auto-approve a connection. Leave empty
and every connection waits for manual approval on the TAK side, which is the safer default
for a first deployment.''')
param autoApprovalSubscriptionIds array = []

@description('Subscription IDs the service alias is visible to. Empty means visible to all, restricted by approval.')
param visibilitySubscriptionIds array = []

param tags object = {}

resource pls 'Microsoft.Network/privateLinkServices@2023-11-01' = {
  name: '${namePrefix}-PLS'
  location: location
  tags: tags
  properties: {
    enableProxyProtocol: false
    loadBalancerFrontendIpConfigurations: [
      { id: frontendIpConfigId }
    ]
    ipConfigurations: [ for i in range(0, natIpCount): {
      name: 'nat-${i + 1}'
      properties: {
        primary: i == 0
        privateIPAllocationMethod: 'Dynamic'
        privateIPAddressVersion: 'IPv4'
        subnet: { id: natSubnetId }
      }
    } ]
    autoApproval: { subscriptions: autoApprovalSubscriptionIds }
    visibility: { subscriptions: visibilitySubscriptionIds }
  }
}

output privateLinkServiceId string = pls.id
// The consumer creates its private endpoint against this alias.
output alias string = pls.properties.alias

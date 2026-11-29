// Internal Standard Load Balancer, L4 only.
//
// Two rules that are not negotiable:
//   * No L7 anywhere on 8089/8443 - CoT is raw mutual TLS and the client certificate
//     has to reach TAK intact. That is also why there is no Application Gateway here.
//   * The health probe hits tak-coherence on 8080, NOT port 8089. A host whose TAK is
//     listening but which has fallen out of the Ignite grid must probe unhealthy, or
//     it will serve clients a partial picture and nothing will report an error.
//
// Azure does not support a backend VM reaching the frontend IP of its own internal
// load balancer. Host-side components address containers directly over the overlay.

param location string
param namePrefix string
param hostsSubnetId string

@description('Subnet of the services host, for its load balancer frontend.')
param servicesSubnetId string = ''
param frontendPrivateIp string
param idleTimeoutMinutes int = 30

@description('Frontend address for the services host. Empty omits the whole services path.')
param servicesFrontendIp string = ''

@description('''Ports the services host exposes. 443 is the web estate behind Caddy;
8554/1935/8888/8889 are MediaMTX; 9000/9001 are Federation Hub. Trim to what is actually in use.''')
param servicesPorts array = [ 443, 8554, 1935, 8888, 8889, 9000, 9001 ]
param tags object = {}

var lbName = '${namePrefix}-ILB'
var frontendName = 'fe-tak'
var poolName = 'bep-tak-hosts'
var probeName = 'probe-coherence'

var ports = [ 8089, 8443, 8446, 443 ]

var svcFrontendName = 'fe-svc'
var svcPoolName = 'bep-svc'
var svcProbeName = 'probe-svc'
var hasServices = !empty(servicesFrontendIp)

resource lb 'Microsoft.Network/loadBalancers@2023-11-01' = {
  name: lbName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
    tier: 'Regional'
  }
  properties: {
    frontendIPConfigurations: concat([
      {
        // No zones listed: a Standard internal frontend is zone-redundant by default.
        name: frontendName
        properties: {
          subnet: { id: hostsSubnetId }
          privateIPAddress: frontendPrivateIp
          privateIPAllocationMethod: 'Static'
          privateIPAddressVersion: 'IPv4'
        }
      }
    ], hasServices ? [
      {
        name: svcFrontendName
        properties: {
          subnet: { id: servicesSubnetId }
          privateIPAddress: servicesFrontendIp
          privateIPAllocationMethod: 'Static'
          privateIPAddressVersion: 'IPv4'
        }
      }
    ] : [])
    backendAddressPools: concat([ { name: poolName } ], hasServices ? [ { name: svcPoolName } ] : [])
    probes: concat([
      {
        name: probeName
        properties: {
          protocol: 'Http'
          port: 8080
          requestPath: '/health'
          intervalInSeconds: 5
          numberOfProbes: 2
        }
      }
    ], hasServices ? [
      {
        // A single VM with no coherence story - a TCP connect is the honest check.
        name: svcProbeName
        properties: {
          protocol: 'Tcp'
          port: 443
          intervalInSeconds: 5
          numberOfProbes: 2
        }
      }
    ] : [])
    loadBalancingRules: concat(map(ports, port => {
      name: 'rule-${port}'
      properties: {
        protocol: 'Tcp'
        frontendPort: port
        backendPort: port
        enableFloatingIP: false
        // The 4-minute default silently drops quiet CoT sessions.
        idleTimeoutInMinutes: idleTimeoutMinutes
        enableTcpReset: true
        frontendIPConfiguration: {
          id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', lbName, frontendName)
        }
        backendAddressPool: {
          id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools', lbName, poolName)
        }
        probe: {
          id: resourceId('Microsoft.Network/loadBalancers/probes', lbName, probeName)
        }
      }
    }), hasServices ? map(servicesPorts, port => {
      name: 'rule-svc-${port}'
      properties: {
        protocol: 'Tcp'
        frontendPort: port
        backendPort: port
        enableFloatingIP: false
        idleTimeoutInMinutes: idleTimeoutMinutes
        enableTcpReset: true
        frontendIPConfiguration: {
          id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', lbName, svcFrontendName)
        }
        backendAddressPool: {
          id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools', lbName, svcPoolName)
        }
        probe: {
          id: resourceId('Microsoft.Network/loadBalancers/probes', lbName, svcProbeName)
        }
      }
    }) : [])
  }
}

output loadBalancerId string = lb.id
output backendPoolId string = '${lb.id}/backendAddressPools/${poolName}'
output frontendIp string = frontendPrivateIp
output frontendIpConfigId string = '${lb.id}/frontendIPConfigurations/${frontendName}'
output exposedPorts array = ports
output servicesBackendPoolId string = '${lb.id}/backendAddressPools/${svcPoolName}'
output servicesFrontendIpConfigId string = '${lb.id}/frontendIPConfigurations/${svcFrontendName}'
output servicesFrontendIpOut string = servicesFrontendIp

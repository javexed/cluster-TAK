// The three infra-TAK cluster hosts, one per Availability Zone.
// No public IPs. Each gets a static private address so the VXLAN peer list is
// deterministic, and cloud-init brings the overlay up before Docker starts.

param location string
param namePrefix string
param hostsSubnetId string
@description('Load balancer backend pool. Empty when there is no load balancer.')
param backendPoolId string = ''

@description('''Static private addresses, one per host. Length sets the host count when
hostIpAllocation is 'static'. Ignored when it is 'dynamic'.''')
param hostPrivateIps array

@description('''static reserves the address below for the NIC. dynamic lets Azure pick the
next free address in the subnet, which removes the need to clear one with IPAM first - at
the cost of it being able to change across a deallocate.''')
@allowed([ 'static', 'dynamic' ])
param hostIpAllocation string = 'static'

@description('How many hosts to build when hostIpAllocation is dynamic. Ignored when static.')
@minValue(1)
@maxValue(3)
param hostCount int = 1

@description('Availability zones, aligned with hostPrivateIps.')
param zones array = [ '1', '2', '3' ]

param vmSize string = 'Standard_D8s_v5'
param adminUsername string = 'takadmin'

@description('SSH public key for adminUsername.')
param adminPublicKey string

param osDiskSizeGb int = 128
@description('Data disk capacity in GiB. Can grow later, never shrink.')
param dataDiskSizeGb int = 128

@description('Premium SSD v2 IOPS. 3000 is included in the price; adjustable on a live disk.')
@minValue(3000)
param dataDiskIops int = 3000

@description('Premium SSD v2 throughput in MB/s. 125 is included; adjustable on a live disk.')
@minValue(125)
param dataDiskMbps int = 125

// Premium SSD v2 allows at most 0.25 MB/s per provisioned IOPS above the 125 baseline. Clamp
// rather than let ARM refuse a hand-written parameter file twenty minutes in.
var dataDiskMbpsEffective = min(dataDiskMbps, max(125, dataDiskIops / 4))

param vxlanId int = 42

@description('''true builds cluster hosts: VXLAN overlay, peer list, per-host Docker
ip-range. false builds the basic single-box host - same disk layout, no overlay.''')
param clusterMode bool = true

@description('''Public half of the coordinator's SSH key. Added to the admin user's
authorized_keys so the coordinator can drive Ansible and restart-on-heal. The hosts never
hold the private half, and they hold no key for each other.''')
param coordinatorSshPublicKey string = ''

@description('Coordinator private address, recorded in /etc/tak-cluster.env.')
param coordinatorIp string = ''

param pgHost string = ''
param certStoreAccount string = ''
param dockerSubnet string = '10.80.0.0/16'

@description('''Base prefix Docker carves its bridge networks from, written to
/etc/docker/daemon.json before Docker is installed. Must not overlap anything reachable
over ExpressRoute - Docker's untouched default of 172.17.0.0/12 very often does.''')
param dockerPoolBase string = '10.41.0.0/16'
param tags object = {}

var cloudInitTemplate = clusterMode ? loadTextContent('../cloud-init/tak-host.yaml') : loadTextContent('../cloud-init/tak-host-basic.yaml')

var dynamicIps = hostIpAllocation == 'dynamic'
var hosts = dynamicIps ? hostCount : length(hostPrivateIps)
var indexes = range(0, hosts)

resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = [ for i in indexes: {
  name: '${namePrefix}-NIC-${i + 1}'
  location: location
  tags: tags
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          // Dynamic means OMITTING the address, not asking for one. Azure assigns the next
          // free address in the subnet and reports it back on the NIC, which is where the
          // DNS record, cloud-init and the outputs below all read it from.
          privateIPAddress: dynamicIps ? null : hostPrivateIps[i]
          privateIPAllocationMethod: dynamicIps ? 'Dynamic' : 'Static'
          subnet: { id: hostsSubnetId }
          loadBalancerBackendAddressPools: empty(backendPoolId) ? null : [ { id: backendPoolId } ]
        }
      }
    ]
  }
} ]

// There is deliberately no `var` for "the addresses the hosts actually have". A variable
// has to be computable before the deployment starts, and under dynamic allocation these
// come off the NICs at runtime - BCP182. Outputs and resource bodies may read runtime
// values, so the expression is used directly in both places below.
//
// Dynamic allocation is single-host only (main.bicep forces static whenever clusterMode is
// set), which is why the peer list collapses to empty and ALL_IPS to this host alone.

resource dataDisk 'Microsoft.Compute/disks@2023-10-02' = [ for i in indexes: {
  name: '${namePrefix}-DISK-${i + 1}'
  location: location
  tags: tags
  sku: { name: 'PremiumV2_LRS' }
  zones: [ zones[i] ]
  properties: {
    creationData: { createOption: 'Empty' }
    diskSizeGB: dataDiskSizeGb
    diskIOPSReadWrite: dataDiskIops
    diskMBpsReadWrite: dataDiskMbpsEffective
  }
} ]

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = [ for i in indexes: {
  name: '${namePrefix}-VM-${i + 1}'
  location: location
  tags: tags
  zones: [ zones[i] ]
  identity: { type: 'SystemAssigned' }
  properties: {
    hardwareProfile: { vmSize: vmSize }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        sku: 'server'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        diskSizeGB: osDiskSizeGb
        caching: 'ReadWrite'
        managedDisk: { storageAccountType: 'Premium_LRS' }
      }
      dataDisks: [
        {
          lun: 0
          createOption: 'Attach'
          // Premium SSD v2 does not support host caching.
          caching: 'None'
          managedDisk: { id: dataDisk[i].id }
        }
      ]
    }
    osProfile: {
      computerName: '${namePrefix}-VM-${i + 1}'
      adminUsername: adminUsername
      // Token substitution into cloud-init. Values the host needs at first boot:
      // its own and its peers' overlay addresses, the Key Vault holding the cluster
      // SSH key, and the service endpoints the bootstrap script reads.
      customData: base64(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(cloudInitTemplate, '__VXLAN_ID__', string(vxlanId)), '__SELF_IP__', dynamicIps ? nic[i].properties.ipConfigurations[0].properties.privateIPAddress : hostPrivateIps[i]), '__PEER_IPS__', dynamicIps ? '' : join(filter(hostPrivateIps, p => p != hostPrivateIps[i]), ' ')), '__ALL_IPS__', dynamicIps ? nic[i].properties.ipConfigurations[0].properties.privateIPAddress : join(hostPrivateIps, ' ')), '__PRIMARY_IP__', dynamicIps ? nic[0].properties.ipConfigurations[0].properties.privateIPAddress : hostPrivateIps[0]), '__COORDINATOR_IP__', coordinatorIp), '__PG_HOST__', pgHost), '__CERTSTORE_ACCOUNT__', certStoreAccount), '__DOCKER_IP_RANGE__', cidrSubnet(dockerSubnet, 24, i + 1)), '__DOCKER_POOL_BASE__', dockerPoolBase))
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true
        patchSettings: {
          patchMode: 'ImageDefault'
          assessmentMode: 'ImageDefault'
        }
        ssh: {
          // Two keys on the same path: the human operator's, and the coordinator's.
          // Both land on the unprivileged admin user and escalate through sudo - no
          // direct root SSH, and nothing here can be used to reach another host.
          publicKeys: empty(coordinatorSshPublicKey)
            ? [ { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: adminPublicKey } ]
            : [
                { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: adminPublicKey }
                { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: coordinatorSshPublicKey }
              ]
        }
      }
    }
    networkProfile: {
      networkInterfaces: [ { id: nic[i].id } ]
    }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    diagnosticsProfile: {
      bootDiagnostics: { enabled: true }
    }
  }
} ]

output hostNames array = [ for i in indexes: '${namePrefix}-VM-${i + 1}' ]
// What the hosts actually have, not what was asked for. With dynamic allocation this is
// the only place the address appears - nobody chose it.
output hostIps array = [ for i in indexes: dynamicIps ? nic[i].properties.ipConfigurations[0].properties.privateIPAddress : hostPrivateIps[i] ]
output principalIds array = [ for i in indexes: vm[i].identity.principalId ]
output ipAllocationUsed string = hostIpAllocation

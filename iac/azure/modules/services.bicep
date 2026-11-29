// The infra-TAK services host.
//
// Everything that is not the CoT path: the SSO broker, CloudTAK, TAK Portal, Node-RED,
// Federation Hub and MediaMTX. One VM, its own subnet, its own load balancer frontend.
//
// Deliberately NOT in the Ignite cluster and deliberately not highly available. Losing it
// costs new logins, the browser clients, video and partner federation - it does not cost
// field devices their picture, because 8089 and 8443 authenticate on client certificates
// and never touch the SSO path. That is a defensible split, but it has to be a stated one.

param location string
param namePrefix string
param servicesSubnetId string
@description('Load balancer backend pool. Empty when there is no load balancer.')
param backendPoolId string = ''

@description('Static private address.')
param privateIp string

param zone string = '1'

@description('''MediaMTX dominates this sizing - restreaming is CPU and network bound.
D4s_v5 suits the web estate alone; go up if video is significant.''')
param vmSize string = 'Standard_D8s_v5'

param adminUsername string = 'takadmin'
param adminPublicKey string

@description('Public half of the coordinator key, so Ansible can drive this host too.')
param coordinatorSshPublicKey string = ''

param coordinatorIp string = ''
param osDiskSizeGb int = 128

@description('Recordings and container layers. MediaMTX is the one that grows.')
param dataDiskSizeGb int = 512

param takServiceFqdn string = ''
param hostPrivateIps array = []
param pgHost string = ''
param certStoreAccount string = ''
param tags object = {}

var cloudInitTemplate = loadTextContent('../cloud-init/tak-services.yaml')

resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: '${namePrefix}-SVC-NIC'
  location: location
  tags: tags
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAddress: privateIp
          privateIPAllocationMethod: 'Static'
          subnet: { id: servicesSubnetId }
          loadBalancerBackendAddressPools: empty(backendPoolId) ? null : [ { id: backendPoolId } ]
        }
      }
    ]
  }
}

resource dataDisk 'Microsoft.Compute/disks@2023-10-02' = {
  name: '${namePrefix}-SVC-DISK'
  location: location
  tags: tags
  sku: { name: 'Premium_LRS' }
  zones: [ zone ]
  properties: {
    creationData: { createOption: 'Empty' }
    diskSizeGB: dataDiskSizeGb
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: '${namePrefix}-SVC-VM'
  location: location
  tags: tags
  zones: [ zone ]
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
          caching: 'ReadOnly'
          managedDisk: { id: dataDisk.id }
        }
      ]
    }
    osProfile: {
      computerName: '${namePrefix}-SVC-VM'
      adminUsername: adminUsername
      customData: base64(replace(replace(replace(replace(replace(cloudInitTemplate, '__TAK_FQDN__', takServiceFqdn), '__ALL_IPS__', join(hostPrivateIps, ' ')), '__COORDINATOR_IP__', coordinatorIp), '__PG_HOST__', pgHost), '__CERTSTORE_ACCOUNT__', certStoreAccount))
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true
        patchSettings: {
          patchMode: 'ImageDefault'
          assessmentMode: 'ImageDefault'
        }
        ssh: {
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
      networkInterfaces: [ { id: nic.id } ]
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
}

output name string = vm.name
output privateIp string = privateIp
output principalId string = vm.identity.principalId

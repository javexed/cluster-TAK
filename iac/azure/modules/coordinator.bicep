// The cluster coordinator, which is the cluster's management VM: control plane only.
//
// No public IP, no client-facing ports, not in the load balancer's backend pool, no TAK
// (infra-TAK's installer adds Docker; nothing runs in it). Ansible puts the infra-TAK console with its Cluster operations page,
// the operations runner and Nuthatch on it (ansible/cluster-ops.yml, the monitoring role);
// from the management network only. It exists so the three client-facing hosts hold no credentials
// for one another - compromise of a TAK host yields nothing with which to reach its
// peers. It also executes restart-on-heal, which cannot safely be delegated to the
// node that was segmented.

param location string
param namePrefix string
param coordSubnetId string

@description('Static private address.')
param privateIp string

param zone string = '1'

@description('Control plane only - Ansible, the infra-TAK console, the operations runner and Nuthatch; not TAK.')
param vmSize string = 'Standard_D2s_v5'

param adminUsername string = 'takadmin'

@description('SSH public key for adminUsername. The human operator path.')
param adminPublicKey string

param osDiskSizeGb int = 64

@description('Key Vault holding the cluster SSH key. This VM is the only reader.')
param keyVaultName string

param hostPrivateIps array
param pgHost string = ''
param certStoreAccount string = ''
param tags object = {}

var cloudInitTemplate = loadTextContent('../cloud-init/tak-coordinator.yaml')

resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: '${namePrefix}-COORD-NIC'
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAddress: privateIp
          privateIPAllocationMethod: 'Static'
          subnet: { id: coordSubnetId }
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: '${namePrefix}-COORD-VM'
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
    }
    osProfile: {
      computerName: '${namePrefix}-COORD-VM'
      adminUsername: adminUsername
      customData: base64(replace(replace(replace(replace(replace(replace(cloudInitTemplate, '__ALL_IPS__', join(hostPrivateIps, ' ')), '__PRIMARY_IP__', hostPrivateIps[0]), '__VAULT_NAME__', keyVaultName), '__PG_HOST__', pgHost), '__CERTSTORE_ACCOUNT__', certStoreAccount), '__ADMIN_USER__', adminUsername))
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true
        patchSettings: {
          patchMode: 'ImageDefault'
          assessmentMode: 'ImageDefault'
        }
        ssh: {
          publicKeys: [
            { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: adminPublicKey }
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

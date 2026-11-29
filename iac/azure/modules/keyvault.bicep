// Key Vault holding the cluster SSH private key, reachable only over a private
// endpoint. Every host's managed identity can read it, so whichever host you clone
// infra-TAK onto can become the bootstrap controller - no node is special.
//
// The key goes here rather than into cloud-init customData: customData is readable
// on the box and has no rotation or audit story.

param location string
param namePrefix string
param peSubnetId string
param vnetId string

@secure()
@description('Cluster SSH private key (ed25519, OpenSSH format). Generate out of band.')
param clusterSshPrivateKey string

@description('Existing privatelink.vaultcore.azure.net zone. Empty = create one, or none.')
param privateDnsZoneId string = ''

@description('''Create the privatelink zone for this endpoint. FALSE when private DNS is
managed centrally: a VNet can be linked to only one zone of a given name, so creating a
second one and linking it to a shared VNet fails outright. With no zone id supplied the
endpoint is still created and its address has to be registered by hand.''')
param createPrivateDnsZone bool = true

@description('Cluster SSH key secret. Empty = do not create it (basic build has no cluster).')
param createClusterSshSecret bool = true

@description('Purge protection. See keyVaultPurgeProtection in main.bicep.')
param enablePurgeProtection bool = true

param tags object = {}

var vaultName = 'kv-${uniqueString(resourceGroup().id, namePrefix)}'

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: vaultName
  location: location
  tags: tags
  properties: {
    sku: { family: 'A', name: 'standard' }
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    // Azure rejects false here: the property can only be set true or left out.
    enablePurgeProtection: enablePurgeProtection ? true : null
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

resource secret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (createClusterSshSecret) {
  parent: vault
  name: 'tak-cluster-ssh-key'
  properties: {
    value: clusterSshPrivateKey
    contentType: 'application/x-openssh-key'
  }
}

var makeZone = createPrivateDnsZone && empty(privateDnsZoneId)
var zoneId = empty(privateDnsZoneId) ? (makeZone ? dnsZone.id : '') : privateDnsZoneId

resource dnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = if (makeZone) {
  name: 'privatelink.vaultcore.azure.net'
  location: 'global'
  tags: tags
}

resource dnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = if (makeZone) {
  parent: dnsZone
  name: '${namePrefix}-KV-LINK'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
}

resource pe 'Microsoft.Network/privateEndpoints@2023-11-01' = {
  name: '${namePrefix}-KV-PE'
  location: location
  tags: tags
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'vault'
        properties: {
          privateLinkServiceId: vault.id
          groupIds: [ 'vault' ]
        }
      }
    ]
  }
}

// Skipped when nobody handed us a zone: the A record is then a manual request.
resource peDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = if (!empty(zoneId)) {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      { name: 'vault', properties: { privateDnsZoneId: zoneId } }
    ]
  }
  dependsOn: [ dnsLink ]
}

output vaultName string = vault.name
output vaultId string = vault.id
output secretName string = createClusterSshSecret ? secret.name : ''
output privateEndpointIp string = empty(pe.properties.customDnsConfigs) ? '' : pe.properties.customDnsConfigs[0].ipAddresses[0]

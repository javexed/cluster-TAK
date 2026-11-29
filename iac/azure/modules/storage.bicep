// Azure Files (ZRS) for the shared TAK certificate store, reachable only over a
// private endpoint. Mounted at /opt/tak/certs/files on every host so all nodes
// present the same server keypair, CA and truststore.
// Nominate ONE host as cert primary: infra-TAK's cert tooling writes into this
// directory and concurrent consoles would race.

param location string
param namePrefix string
param peSubnetId string
param vnetId string
param shareQuotaGb int = 100

@description('Existing privatelink.file zone. Empty = create one, or none.')
param fileDnsZoneId string = ''

@description('Existing privatelink.blob zone. Empty = create one, or none.')
param blobDnsZoneId string = ''

@description('''Blob endpoint, for off-box backups of the CA and cert material. Worth having:
infra-TAK's deploy path does rm -rf /opt/tak/certs/files before it regenerates.''')
param enableBlobEndpoint bool = true

@description('''Create the privatelink zone for this endpoint. FALSE when private DNS is
managed centrally: a VNet can be linked to only one zone of a given name, so creating a
second one and linking it to a shared VNet fails outright. With no zone id supplied the
endpoint is still created and its address has to be registered by hand.''')
param createPrivateDnsZone bool = true
param tags object = {}

var saName = toLower('st${uniqueString(resourceGroup().id, namePrefix)}takcerts')

resource sa 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: saName
  location: location
  tags: tags
  sku: { name: 'Standard_ZRS' }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Disabled'
    largeFileSharesState: 'Enabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

resource fileServices 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = {
  parent: sa
  name: 'default'
}

resource share 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = {
  parent: fileServices
  name: 'takcerts'
  properties: {
    shareQuota: shareQuotaGb
    enabledProtocols: 'SMB'
  }
}

var makeFileZone = createPrivateDnsZone && empty(fileDnsZoneId)
var makeBlobZone = enableBlobEndpoint && createPrivateDnsZone && empty(blobDnsZoneId)
var fileZoneId = empty(fileDnsZoneId) ? (makeFileZone ? dnsZone.id : '') : fileDnsZoneId
var blobZoneId = empty(blobDnsZoneId) ? (makeBlobZone ? blobZone.id : '') : blobDnsZoneId

resource dnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = if (makeFileZone) {
  name: 'privatelink.file.${environment().suffixes.storage}'
  location: 'global'
  tags: tags
}

resource dnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = if (makeFileZone) {
  parent: dnsZone
  name: '${namePrefix}-FILE-LINK'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
}

resource pe 'Microsoft.Network/privateEndpoints@2023-11-01' = {
  name: '${namePrefix}-FILE-PE'
  location: location
  tags: tags
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'files'
        properties: {
          privateLinkServiceId: sa.id
          groupIds: [ 'file' ]
        }
      }
    ]
  }
}

resource peDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = if (!empty(fileZoneId)) {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'file'
        properties: { privateDnsZoneId: fileZoneId }
      }
    ]
  }
  dependsOn: [ dnsLink ]
}

resource blobZone 'Microsoft.Network/privateDnsZones@2020-06-01' = if (makeBlobZone) {
  name: 'privatelink.blob.${environment().suffixes.storage}'
  location: 'global'
  tags: tags
}

resource blobLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = if (makeBlobZone) {
  parent: blobZone
  name: '${namePrefix}-BLOB-LINK'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
}

resource blobPe 'Microsoft.Network/privateEndpoints@2023-11-01' = if (enableBlobEndpoint) {
  name: '${namePrefix}-BLOB-PE'
  location: location
  tags: tags
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'blob'
        properties: {
          privateLinkServiceId: sa.id
          groupIds: [ 'blob' ]
        }
      }
    ]
  }
}

resource blobPeDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = if (enableBlobEndpoint && !empty(blobZoneId)) {
  parent: blobPe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'blob'
        properties: { privateDnsZoneId: blobZoneId }
      }
    ]
  }
  dependsOn: [ blobLink ]
}

output storageAccountName string = sa.name
output shareName string = share.name
output smbPath string = '//${sa.name}.file.${environment().suffixes.storage}/takcerts'
// The addresses to put in the manual DNS request, when the zones are somebody else's.
output fileEndpointIp string = empty(pe.properties.customDnsConfigs) ? '' : pe.properties.customDnsConfigs[0].ipAddresses[0]
output blobEndpointIp string = (enableBlobEndpoint && !empty(blobPe!.properties.customDnsConfigs)) ? blobPe!.properties.customDnsConfigs[0].ipAddresses[0] : ''

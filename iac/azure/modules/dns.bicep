// Split-horizon DNS for the TAK service name.
//
// The zone is named for the FULL service name - tak-dev.example.com, not example.com -
// and the A record sits at the apex. That is deliberate. An Azure private zone named
// example.com and linked to this VNet would become authoritative for ALL of example.com
// inside the VNet, so every other name in it (mail, SSO, www) would stop resolving unless
// it were recreated here. Scoping the zone to one FQDN overrides exactly that name and
// leaves the rest of the domain resolving publicly.
//
// The TAK server certificate's SAN must be this name. If the parent domain is one you
// actually own, a publicly trusted certificate via DNS-01 validation is an option even
// though the service has no public endpoint.

param namePrefix string
param vnetId string

@description('Private zone. Name it for the full service FQDN, e.g. tak-dev.example.com.')
param privateZoneName string

@description('''Record name inside the zone. Leave as "@" so the record sits at the apex
and the FQDN is the zone name itself.''')
param recordName string = '@'

@description('Address the service name resolves to: the load balancer frontend, or the host itself when there is no load balancer.')
param targetIp string

@description('''False when the platform team owns this name. Nothing is created and the
record has to be requested from them; the fqdn output still reports what it will be.''')
param createZone bool = true

param tags object = {}

resource zone 'Microsoft.Network/privateDnsZones@2020-06-01' = if (createZone) {
  name: privateZoneName
  location: 'global'
  tags: tags
}

// Linking a zone to a VNet in another resource group needs join on that VNet. On a
// platform-owned spoke that is their change, not ours - which is what createZone=false is for.
resource link 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = if (createZone) {
  parent: zone
  name: '${namePrefix}-TAK-LINK'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
}

resource aRecord 'Microsoft.Network/privateDnsZones/A@2020-06-01' = if (createZone) {
  parent: zone
  name: recordName
  properties: {
    ttl: 60
    aRecords: [ { ipv4Address: targetIp } ]
  }
}

output fqdn string = recordName == '@' ? privateZoneName : '${recordName}.${privateZoneName}'
output targetIpOut string = targetIp
output zoneCreated bool = createZone

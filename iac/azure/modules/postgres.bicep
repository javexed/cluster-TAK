// PostgreSQL Flexible Server, private only, zone-redundant HA. This is the shared-fate
// component: a failover is a documented 60-120 s event for every TAK node at once.
//
// Two networking shapes, and the choice is PERMANENT - a server created one way cannot be
// moved to the other:
//
//   privateEndpoint  (default) Public access disabled, reached through a private endpoint in
//                    the shared PE subnet. What a spoke VNet wants: no delegated subnet, so
//                    nothing else has to be carved out or reserved.
//   vnetInjection    The server lives IN a subnet delegated to
//                    Microsoft.DBforPostgreSQL/flexibleServers, which can then hold nothing
//                    else. Right for a dedicated VNet, wrong for a spoke.

param location string
param namePrefix string
@description('Delegated subnet. Required for vnetInjection, ignored for privateEndpoint.')
param pgSubnetId string = ''

@description('Subnet the private endpoint lands in. Required for privateEndpoint.')
param peSubnetId string = ''

param vnetId string

@allowed([ 'privateEndpoint', 'vnetInjection' ])
param networkMode string = 'privateEndpoint'

@description('''Resource id of an EXISTING privatelink.postgres.database.azure.com zone. Set
this when the platform team manages private DNS centrally: creating a second zone of that name
and linking it to a shared VNet overrides resolution for every Flexible Server on it, which is
somebody else's outage. Empty means create and link our own.''')
param existingPrivateDnsZoneId string = ''

@description('''Create our own zone when none is supplied. False with no zone id leaves DNS
to a manual request - only valid for privateEndpoint; vnetInjection REQUIRES a zone.''')
param createPrivateDnsZone bool = true

@description('Administrator login. Not "azure_superuser", "azure_pg_admin", "admin", "administrator", "root", "guest" or "public".')
param administratorLogin string

@secure()
param administratorPassword string

// 18 is required by TAK Server 5.8 - the console refuses a 5.8 install against 15.
@allowed([ '15', '16', '17', '18' ])
param postgresVersion string = '18'

param skuName string = 'Standard_D4ds_v5'

// Burstable is a CPU-credit tier: it runs at a baseline fraction of the vCores and banks
// credits while idle. Fine for DEV and QA, documented by Microsoft as not for production
// and not covered by 24/7 support. It supports neither HA nor the built-in PgBouncer.
@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param skuTier string = 'GeneralPurpose'

@description('''Storage in GiB. Also what buys provisioned IOPS on Premium SSD: 64 -> 240,
128 -> 500, 256 -> 1,100, 512 -> 2,300, 1024 -> 5,000. GROWS ONLY - Azure does not support
shrinking it - so undersize deliberately and leave autoGrow on.''')
param storageSizeGb int = 512

@description('''Enable Azure's built-in connection pooler on 6432. Authentik is Django and
opens many short-lived connections; pooling keeps it from eating the server's connection
slots out from under TAK.''')
param enablePgBouncer bool = true
param backupRetentionDays int = 35

@description('''Zone-redundant HA doubles the compute cost and is the only thing that makes
a monthly managed-maintenance restart a failover instead of an outage. With a single TAK VM
in front of it the VM is the weaker link, so this is a real choice, not an obvious one.''')
@allowed([ 'ZoneRedundant', 'SameZone', 'Disabled' ])
param highAvailabilityMode string = 'ZoneRedundant'

param tags object = {}

var serverName = toLower('${namePrefix}-pg')   // Flexible Server names must be lowercase
var useInjection = networkMode == 'vnetInjection'
// The || useInjection is a floor for callers who use this module directly: vnetInjection
// cannot come up without a zone, so one gets made even if the caller said not to. main.bicep
// never reaches it - it downgrades that combination to privateEndpoint before calling here,
// because creating and linking a zone to a VNet somebody else owns is not ours to do.
var makeOwnZone = empty(existingPrivateDnsZoneId) && (createPrivateDnsZone || useInjection)

// vnetInjection wants a zone named <anything>.private.postgres.database.azure.com, linked
// before the server is created. privateEndpoint wants the standard privatelink zone.
var zoneName = useInjection
  ? '${serverName}.private.postgres.database.azure.com'
  : 'privatelink.postgres.database.azure.com'

resource dnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = if (makeOwnZone) {
  name: zoneName
  location: 'global'
  tags: tags
}

resource dnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = if (makeOwnZone) {
  parent: dnsZone
  name: '${namePrefix}-PG-LINK'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
}

var zoneId = empty(existingPrivateDnsZoneId) ? (makeOwnZone ? dnsZone.id : '') : existingPrivateDnsZoneId

resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: serverName
  location: location
  tags: tags
  sku: {
    name: skuName
    tier: skuTier
  }
  properties: {
    version: postgresVersion
    administratorLogin: administratorLogin
    administratorLoginPassword: administratorPassword
    createMode: 'Create'
    storage: {
      // Autogrow plus a storage alert, because a full disk on a managed server is a
      // support ticket rather than a resize. (The cluster-era reason was Authentik's
      // django_channels_postgres_message table sharing this server; in the basic build
      // Authentik keeps its own container database, so TAK is the only tenant.)
      storageSizeGB: storageSizeGb
      autoGrow: 'Enabled'
    }
    backup: {
      backupRetentionDays: backupRetentionDays
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: highAvailabilityMode
    }
    network: useInjection ? {
      delegatedSubnetResourceId: pgSubnetId
      privateDnsZoneArmResourceId: zoneId
    } : {
      publicNetworkAccess: 'Disabled'
    }
  }
  // vnetInjection requires the zone linked to the VNet BEFORE the server is created; Azure
  // does not wait. Harmless in privateEndpoint mode, where the link is not on the path.
  dependsOn: [ dnsLink ]
}

// Reached through the shared PE subnet. The server FQDN does not change - it resolves to the
// endpoint's address through the privatelink zone, so nothing downstream needs reconfiguring.
resource pe 'Microsoft.Network/privateEndpoints@2023-11-01' = if (!useInjection) {
  name: '${namePrefix}-PG-PE'
  location: location
  tags: tags
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'postgres'
        properties: {
          privateLinkServiceId: pg.id
          groupIds: [ 'postgresqlServer' ]
        }
      }
    ]
  }
}

// Skipped when the platform team owns the zone: their policy registers the record instead,
// and two writers on one zone is how you get a stale A record nobody admits to.
resource peDnsGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = if (!useInjection && !empty(zoneId)) {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'postgres'
        properties: { privateDnsZoneId: zoneId }
      }
    ]
  }
}

// The allowlist is wider than the extensions TAK actually creates.
//
// TAK's SchemaManager opens `upgrade` with purge(), which unconditionally issues
//   DROP EXTENSION IF EXISTS fuzzystrmatch CASCADE;
//   DROP EXTENSION IF EXISTS postgis_topology CASCADE;
// Azure rejects a DROP naming an extension that is not allowlisted EVEN WITH
// IF EXISTS, so SchemaManager exits 2 and the database never gets a schema.
// POSTGIS and PGCRYPTO are the two TAK creates; the other two exist purely so the
// DROPs are permitted. ADDRESS_STANDARDIZER matches infra-TAK's recommended value.
resource extensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: pg
  name: 'azure.extensions'
  properties: {
    value: 'FUZZYSTRMATCH,POSTGIS,POSTGIS_TOPOLOGY,ADDRESS_STANDARDIZER,PGCRYPTO'
    source: 'user-override'
  }
}

// Azure's built-in pooler on 6432. Authentik connects through it; TAK stays on 5432.
resource pgbouncer 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = if (enablePgBouncer) {
  parent: pg
  name: 'pgbouncer.enabled'
  properties: {
    value: 'true'
    source: 'user-override'
  }
  dependsOn: [ extensions ]
}

output serverName string = pg.name
output fqdn string = pg.properties.fullyQualifiedDomainName

// Empty under vnetInjection - the server is in the subnet, there is no endpoint. Under
// privateEndpoint with a central zone this is the address the DNS team needs for
// <server>.postgres.database.azure.com, and without that record nothing resolves the
// database at all.
output privateEndpointIp string = (!useInjection && !empty(pe!.properties.customDnsConfigs)) ? pe!.properties.customDnsConfigs[0].ipAddresses[0] : ''

// ---------------------------------------------------------------------------
// TAK Server active-active on infra-TAK - Azure infrastructure
//
// Three Docker hosts across Availability Zones, joined by a VXLAN overlay that
// carries Ignite's multicast discovery as ordinary unicast UDP. No Kubernetes.
// No public IP on any VM. One internal L4 load balancer in front.
//
// What this template does NOT do, by design:
//   * install infra-TAK (the coordinator's bootstrap.sh does that over SSH)
//   * issue TAK certificates or the enterprise PKI certificate for 8446
//   * build the Docker Compose cluster topology or deploy tak-coherence
//   * create the consumer-side private endpoint (different VNet, usually a different
//     subscription - this template outputs the alias to point it at)
// See README.md for the hand-off list.
// ---------------------------------------------------------------------------

targetScope = 'resourceGroup'

@description('Azure region. Must support Availability Zones.')
param location string = resourceGroup().location

@minLength(3)
@maxLength(24)
@description('''Everything but the resource type: <org>-<env>-<project>-<region code>.
Each resource appends its own type, so this prefix plus '-VM', '-NIC-1', '-HOSTS-NSG' and
so on. For an index the number comes last, as in '-VM-1'.

  ORG-DEV-TAK-CC-VM        the TAK host
  ORG-DEV-TAK-CC-HOSTS-RT  the route table on the host subnet
  ORG-DEV-TAK-CC-PG-PE     the database's private endpoint

configure.sh builds this by asking for the four parts, so it is one answer per part rather
than a string to get wrong. The 24-character cap keeps every derived name inside its
service's limit; the tightest is Flexible Server at 63 characters, which also requires
lowercase - that one name is lowercased for you.

Two names cannot follow the convention because they must be globally unique across Azure:
the storage account and the key vault, which are built from uniqueString() instead.''')
param namePrefix string = 'ORG-DEV-TAK-CC'

@description('''VNet address space, used only when this template creates the network. On a
shared spoke it creates nothing and these are ignored.

A /24 holds the whole design, cluster shape included, and leaves 192.168.1.128/25 spare:

  192.168.1.0/26    AzureFirewallSubnet   /26 is Azure's minimum for it
  192.168.1.64/27   hosts                 27 usable: three VMs and the LB frontend
  192.168.1.96/28   postgres (delegated)  11 usable; a server with HA uses four
  192.168.1.112/28  private endpoints     11 usable; three are created
  192.168.1.128/28  coordinator           cluster shape only
  192.168.1.144/28  Private Link Service  cluster shape only
  192.168.1.160/28  services host         cluster shape only

Azure reserves five addresses in every subnet - the first four and the last - so the static
addresses below start at the subnet base plus four.

**192.168.1.0/24 is deliberate.** This path builds a standalone VNet, and the range says so:
it is the most common home and lab network there is, so nobody mistakes it for something
that routes into a corporate 10/8 estate. The flip side is the reason not to pick it if
that ever changes - a device on a home or hotel LAN numbered 192.168.1.0/24 cannot reach a
VNet numbered the same, and it fails for that device alone. Peer this to a hub, or admit
field devices over VPN, and renumber into 10/8 first.

**Address space cannot be resized once resources exist in it**, so clear it with IPAM
before deploying. That irreversibility is why this was a /16 until it was measured.''')
param vnetAddressPrefix string = '192.168.1.0/24'

param hostsSubnetPrefix string = '192.168.1.64/27'
param pgSubnetPrefix string = '192.168.1.96/28'
param peSubnetPrefix string = '192.168.1.112/28'
param firewallSubnetPrefix string = '192.168.1.0/26'

@description('''How Flexible Server attaches to the network. privateEndpoint keeps it out of a
delegated subnet, which is what a shared spoke wants; vnetInjection puts the server inside
${namePrefix}-PG-SNET. PERMANENT at create time - the two cannot be swapped later.
Ignored, and privateEndpoint used instead, when createPrivateDnsZones is false and no
pgPrivateDnsZoneId is supplied: see pgEffectiveMode. pgNetworkModeUsed reports what was used.''')
@allowed([ 'privateEndpoint', 'vnetInjection' ])
param pgNetworkMode string = 'privateEndpoint'

@description('''Existing private DNS zone id for the database. The two network modes need
DIFFERENTLY NAMED zones, and this one parameter carries whichever the chosen mode needs:
privateEndpoint wants privatelink.postgres.database.azure.com, vnetInjection wants
<server>.private.postgres.database.azure.com ALREADY LINKED to the VNet. One injection zone
can serve many servers - each registers its own A record - so an existing one is reusable.
Supplying a zone named for the other mode puts the record where nothing resolves against it,
so set this to match pgNetworkMode. Empty means create ours, subject to createPrivateDnsZones.''')
param pgPrivateDnsZoneId string = ''

// --- existing (platform-owned) network --------------------------------------
//
// Set these to deploy into subnets somebody else owns, which is the usual hub-and-spoke case. When
// they are set nothing network-side is created: no VNet, no subnets, no NSGs, no route
// table. Address prefixes, egressMode and firewallPrivateIp are then all ignored - egress
// is whatever the spoke's own UDR already does.
//
// Creating a VM or a private endpoint in a subnet owned by another resource group requires
// Microsoft.Network/virtualNetworks/subnets/join/action on that subnet.

@description('Resource id of the existing subnet for the TAK host. Empty = build our own VNet.')
param existingHostSubnetId string = ''

@description('''Resource id of the existing subnet for PostgreSQL. With pgNetworkMode
vnetInjection this must be delegated to Microsoft.DBforPostgreSQL/flexibleServers and hold
nothing else.''')
param existingDbSubnetId string = ''

@description('''Subnet for private endpoints (Key Vault, blob, file). Defaults to the host
subnet - endpoints can share a subnet with VMs, and a delegated subnet cannot hold them.
Needs privateEndpointNetworkPolicies disabled.''')
param existingPeSubnetId string = ''

@description('''Internal load balancer. Required for Private Link Service and for the
cluster; a single host on a reachable subnet does not need one.''')
param enableLoadBalancer bool = true

@description('Create the private DNS zone for the service name. False when the platform team owns it.')
param createPrivateDnsZone bool = true

@description('''Create the privatelink.* zones for the private endpoints. FALSE when private
DNS is managed centrally - a VNet can be linked to only one zone of a given name, so creating
a second and linking it to a shared VNet fails. The endpoints are still created; their
addresses come out as deployment outputs for the manual DNS request.''')
param createPrivateDnsZones bool = true

@description('Existing privatelink.vaultcore.azure.net zone id, if one is handed to us.')
param vaultDnsZoneId string = ''

@description('Existing privatelink.file.core.windows.net zone id.')
param fileDnsZoneId string = ''

@description('Existing privatelink.blob.core.windows.net zone id.')
param blobDnsZoneId string = ''

@description('''Key Vault for the PKI keypair, the console admin password and the database
password. Independent of the coordinator, which only ever used it for the cluster SSH key.''')
param enableKeyVault bool = true

@description('Blob endpoint on the cert storage account, for off-box backup of CA material.')
param enableBlobEndpoint bool = true

@description('''Reserve the addresses below, or let Azure pick.

static  - hostPrivateIps are reserved on the NICs. Needs an address cleared with whoever
          owns the subnet first, and is the only form the cluster can use: the VXLAN peer
          list is compiled into cloud-init at deploy time and cloud-init only runs once, so
          an address that moves afterwards cannot be picked up.
dynamic - the address is omitted and Azure assigns the next free one in the subnet. Nothing
          has to be cleared with IPAM and nothing can collide. The private DNS A record,
          cloud-init and the hostPrivateAddresses output all read the assigned address back
          off the NIC, so no step needs a human to look it up.

The catch with dynamic: a dynamic private address is released when the VM is DEALLOCATED,
and a stop/start can come back with a different one. The A record this template creates
would then be stale until the next deployment, and under central DNS it would need another
manual request. For a host that is never stopped, that is theoretical; for one that is
stopped out of hours to save money, it is not.''')
@allowed([ 'static', 'dynamic' ])
param hostIpAllocation string = 'static'

@description('Number of hosts when hostIpAllocation is dynamic. Ignored when static, where the length of hostPrivateIps decides.')
@minValue(1)
@maxValue(3)
param hostCount int = 1

@description('Static private addresses for the hosts. First usable address in a subnet is .4.')
param hostPrivateIps array = [ '192.168.1.70', '192.168.1.71', '192.168.1.72' ]

@description('Availability zones, aligned with hostPrivateIps.')
param zones array = [ '1', '2', '3' ]

@description('Internal load balancer frontend address.')
param lbFrontendIp string = '192.168.1.68'

@description('Private range the TAK clients arrive from (ExpressRoute, VPN or private APN).')
param clientSourcePrefix string

@description('Private range allowed to reach SSH and the infra-TAK console.')
param mgmtSourcePrefix string

@description('SSH public key for the admin user.')
param adminPublicKey string

param adminUsername string = 'takadmin'

@description('''Build the coordinator: a control-plane VM that owns the one SSH key able to
reach the TAK hosts, runs the cluster Ansible, and executes restart-on-heal. The TAK hosts
then hold no credentials for each other.''')
param enableCoordinator bool = true

@description('''Public half of the coordinator SSH key. Added to the admin user's
authorized_keys on all three hosts. Generate out of band:
ssh-keygen -t ed25519 -f takcluster -C tak-cluster -N "".''')
param clusterSshPublicKey string = ''

@secure()
@description('''Private half. Stored in Key Vault and fetched at boot by the coordinator
alone. Never written to cloud-init and never placed on a TAK host.''')
param clusterSshPrivateKey string = ''

param coordSubnetPrefix string = '192.168.1.128/28'

@description('''Expose the service to the consumer network through a Private Link Service rather
than by peering or routing the two VNets together. The consumer then creates a private endpoint
against the alias this template outputs.''')
param enablePrivateLink bool = true

@description('NAT addresses for the Private Link Service. These are what TAK sees as the client address.')
param plsSubnetPrefix string = '192.168.1.144/28'

@description('Subscriptions whose private-endpoint connections are approved automatically. Empty means manual approval.')
param plsAutoApprovalSubscriptionIds array = []

@description('Subscriptions the PLS alias is visible to. Empty means visible to all, gated by approval.')
param plsVisibilitySubscriptionIds array = []
param coordinatorPrivateIp string = '192.168.1.132'
param coordinatorVmSize string = 'Standard_D2s_v5'

// --- services host ----------------------------------------------------------

@description('''Build the infra-TAK services host: the SSO broker, CloudTAK, TAK Portal,
Node-RED, Federation Hub and MediaMTX. Kept off the TAK hosts because they compete for the
CPU and bandwidth the CoT path needs, and because none of them are life-safety.''')
param enableServicesHost bool = true

param servicesSubnetPrefix string = '192.168.1.160/28'
param servicesPrivateIp string = '192.168.1.165'

@description('Load balancer frontend for the services host.')
param servicesFrontendIp string = '192.168.1.164'

@description('MediaMTX dominates this. D4s_v5 suits the web estate alone.')
param servicesVmSize string = 'Standard_D8s_v5'

@description('''Point Authentik at the managed Flexible Server instead of the container
Postgres infra-TAK generates. It gets its own database and role on the SAME server as TAK -
one server, two databases - so it inherits zone-redundant HA and managed backups.
Ansible creates the database, the role and its connection limit; nothing here does.''')
param enableAuthentikDb bool = true

@description('Database and role name Ansible creates for Authentik on the TAK server.')
param authentikDbName string = 'authentik'
param authentikDbUser string = 'authentik'

@description('''VM size for the TAK hosts. D4s_v5 for dev, D8s_v5 for QA and production -
configure.sh asks and suggests by environment. Must be Generation 2 (TrustedLaunch) and
support Premium SSD v2. Resizing later is a reboot, not a rebuild.''')
param vmSize string = 'Standard_D8s_v5'

@description('Data disk capacity in GiB. Can grow later, never shrink. See iac/azure/README.md.')
param dataDiskSizeGb int = 128

@description('Data disk IOPS. 3000 is included in the price; adjustable on a live disk.')
param dataDiskIops int = 3000

@description('Data disk throughput in MB/s. 125 is included; adjustable on a live disk.')
param dataDiskMbps int = 125

@description('''PostgreSQL major version. TAK Server 5.8 requires 18, and the console refuses a
5.8 install while it can see 15 - so a greenfield 5.8 build provisions 18 up front rather than
paying for a managed major-version upgrade later.''')
param postgresVersion string = '18'

// --- database sizing --------------------------------------------------------
//
// Every one of these used to be a default inside modules/postgres.bicep with no way to
// reach it from a parameter file, so every environment got the same D4ds_v5 / 512 GiB /
// 35 days. They are surfaced here because the right answer is different for DEV, QA and
// PROD, and because two of them cannot be undone later.
//
// What to know before choosing, from the Azure docs:
//
//   * On Premium SSD you buy IOPS BY BUYING STORAGE. 64 GiB gives 240 provisioned IOPS,
//     128 GiB gives 500, 256 GiB gives 1,100, 512 GiB gives 2,300, 1 TiB gives 5,000. The
//     SKU caps it separately: a D4ds_v5 can do 6,400, so 512 GiB is the floor that keeps
//     the disk rather than the server the limit.
//   * STORAGE ONLY GROWS. Shrinking is not supported, at all, ever. Oversizing is a
//     permanent bill; undersizing is a resize. Undersize on purpose and let autoGrow work.
//   * At 95% full, or under 5 GiB free, the server goes READ-ONLY by itself. TAK retention
//     is off by default - nothing is ever deleted - so this is a when, not an if.
//   * Burstable is a CPU-credit tier. Run above baseline for long and credits run out and
//     the server can become unreachable. Microsoft documents it as not for production, not
//     qualifying for 24/7 support, and possibly without root cause analysis. DEV and QA
//     only, and even then QA numbers measured on it mean nothing.
//   * HA is not available on Burstable, and neither is the built-in PgBouncer.
//
// Starting points, not measurements - TAK's own load depends on client count, data feeds
// and whether anyone ever turns retention on:
//
//            tier             SKU                storage          HA             backups
//   DEV      Burstable        Standard_B2ms      64 GiB   (240)   Disabled       7 days
//   QA       GeneralPurpose   Standard_D2ds_v5   128 GiB  (500)   Disabled       7 days
//   PROD     GeneralPurpose   Standard_D4ds_v5   512 GiB  (2300)  ZoneRedundant  35 days
//
@description('Flexible Server SKU. Standard_B*ms is Burstable, Standard_D*ds_v5 is General Purpose.')
param pgSkuName string = 'Standard_D4ds_v5'

@description('Must match pgSkuName. Burstable supports neither HA nor PgBouncer.')
@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param pgSkuTier string = 'GeneralPurpose'

@description('''Premium SSD size in GiB, which is also what sets provisioned IOPS. GROWS ONLY -
there is no way to shrink this afterwards.''')
@allowed([ 32, 64, 128, 256, 512, 1024, 2048, 4096 ])
param pgStorageSizeGb int = 512

@description('7 is the minimum Azure allows, 35 the maximum. Independent of the SKU, and changeable later.')
@minValue(7)
@maxValue(35)
param pgBackupRetentionDays int = 35

@description('''Azure's pooler on 6432. Only Authentik uses it - TAK connects to 5432 directly -
so it follows enableAuthentikDb, and it is unavailable on Burstable either way.''')
param pgEnablePgBouncer bool = enableAuthentikDb

@description('Zone-redundant HA on the database. See the note in modules/postgres.bicep.')
@allowed([ 'ZoneRedundant', 'SameZone', 'Disabled' ])
param pgHighAvailabilityMode string = 'ZoneRedundant'

@description('PostgreSQL administrator login.')
param pgAdminUsername string = 'takadmin'

@secure()
@description('PostgreSQL administrator password. Supply from Key Vault, never inline.')
param pgAdminPassword string

@description('''Private DNS zone, named for the FULL service FQDN. Use a name under a domain
you own - tak-dev.example.com - rather than a .internal name, so a publicly trusted
certificate stays an option. Naming the zone for the whole FQDN keeps the override narrow:
a zone named example.com would hijack every example.com name inside this VNet.''')
param privateZoneName string = 'tak-dev.example.com'

@description('Record name inside the zone. "@" puts it at the apex, so the FQDN is the zone name.')
param dnsRecordName string = '@'

@description('''How the hosts reach the internet.
  none       - no egress resource; rely on a default route from an ExpressRoute or VPN gateway
  onprem     - force 0.0.0.0/0 to egressNextHopIp (your on-prem egress). No Azure public address at all.
  natGateway - outbound-only NAT gateway. Public address lives on the gateway, not the VMs.
  firewall   - Azure Firewall with an FQDN allowlist. Recommended: keeps infra-TAK updates
               working and gives infosec an audit trail.''')
@allowed([ 'none', 'onprem', 'natGateway', 'firewall' ])
param egressMode string = 'none'

@description('Next hop for 0.0.0.0/0 when egressMode is onprem.')
param onPremEgressNextHopIp string = ''

@description('''Azure Firewall private address, used by the route table when egressMode is
firewall. Azure always assigns the first usable address in AzureFirewallSubnet, so the
default matches firewallSubnetPrefix. Change both together.''')
param firewallPrivateIp string = '192.168.1.4'

// --- monitoring ---------------------------------------------------------------

@description('''Log Analytics workspace plus workspace-based Application Insights. The Java
agent goes into the TAK containers via Ansible; this template provisions the destination,
the host agent and the private path to it.''')
param enableAppInsights bool = false

@description('''Route telemetry through an Azure Monitor Private Link Scope. Leave true
unless the hosts have a working outbound path to the Azure Monitor ingestion endpoints -
with egressMode 'none' they do not.''')
param appInsightsPrivateLink bool = true

@description('Retention. 30 days is included in the per-GB price; beyond that is charged.')
param logAnalyticsRetentionDays int = 90

@description('Daily ingestion cap in GB. TAK messaging is chatty; -1 removes the guard rail.')
param logAnalyticsDailyCapGb int = 5

@description('''Cluster build (three hosts, VXLAN overlay, HAProxy behind the LB) or the
basic single-box build. false is the current direction: HA deferred 2026-11-25. The internal
load balancer is built either way - Private Link Service can only be created over a Standard
LB frontend, so the single host sits in a one-member backend pool.''')
param clusterMode bool = false

@description('''Base prefix Docker carves its bridge networks from. Docker's default
(172.17.0.0/12) collides with on-prem space often enough that under forced tunnelling it is a
standing outage waiting to happen - the host's own bridge route beats the 0.0.0.0/0 route and
those destinations silently disappear. Clear this with IPAM alongside vnetAddressPrefix.''')
param dockerPoolBase string = '10.41.0.0/16'

param vxlanId int = 42

@description('Address space the Docker overlay network carves per-host /24s out of.')
param dockerOverlaySubnet string = '10.80.0.0/16'

// topology is derived, not stated: tagging a single box active-active-multihost put
// "active-active-multihost" on all twelve resources of a one-host build. Override the whole
// object to tag differently; leave it alone to have it follow clusterMode.
// deployment is what lets teardown.sh tell two TAK deployments in one resource group
// apart - workload alone is the same for all of them.
param tags object = {
  workload: 'tak-server'
  deployment: namePrefix
  platform: 'infra-TAK'
  topology: clusterMode ? 'active-active-multihost' : 'single-host'
}

// --- egress -----------------------------------------------------------------

module natGateway 'modules/egress-nat.bicep' = if (egressMode == 'natGateway') {
  name: 'natgw'
  params: {
    location: location
    namePrefix: namePrefix
    zone: zones[0]
    tags: tags
  }
}

var egressNextHopIp = egressMode == 'firewall' ? firewallPrivateIp : onPremEgressNextHopIp

// --- network ----------------------------------------------------------------

var useExistingNet = !empty(existingHostSubnetId)

// A subnet id is <vnet id>/subnets/<name>, so the VNet is the part before the separator.
var netVnetId = useExistingNet ? split(existingHostSubnetId, '/subnets/')[0] : network!.outputs.vnetId
var netHostsSubnetId = useExistingNet ? existingHostSubnetId : network!.outputs.hostsSubnetId
var netPgSubnetId = useExistingNet ? existingDbSubnetId : network!.outputs.pgSubnetId
var netPeSubnetId = useExistingNet ? (empty(existingPeSubnetId) ? existingHostSubnetId : existingPeSubnetId) : network!.outputs.peSubnetId
// Cluster-only subnets. The coordinator, services host and PLS are off in the basic build;
// turning any of them on against an existing network means asking for more subnets first.
var netCoordSubnetId = useExistingNet ? '' : network!.outputs.coordSubnetId
var netPlsSubnetId = useExistingNet ? '' : network!.outputs.plsSubnetId
var netServicesSubnetId = useExistingNet ? '' : network!.outputs.servicesSubnetId

module network 'modules/network.bicep' = if (!useExistingNet) {
  name: 'network'
  params: {
    location: location
    namePrefix: namePrefix
    vnetAddressPrefix: vnetAddressPrefix
    hostsSubnetPrefix: hostsSubnetPrefix
    pgSubnetPrefix: pgNetworkMode == 'vnetInjection' ? pgSubnetPrefix : ''
    peSubnetPrefix: peSubnetPrefix
    firewallSubnetPrefix: firewallSubnetPrefix
    coordSubnetPrefix: enableCoordinator ? coordSubnetPrefix : ''
    plsSubnetPrefix: enablePrivateLink ? plsSubnetPrefix : ''
    servicesSubnetPrefix: enableServicesHost ? servicesSubnetPrefix : ''
    clientSourcePrefix: clientSourcePrefix
    mgmtSourcePrefix: mgmtSourcePrefix
    // Both gate NSG rules that mean nothing without the thing they describe: the load
    // balancer health probe, and the VXLAN port between hosts.
    enableLoadBalancer: enableLoadBalancer
    clusterMode: clusterMode
    egressMode: egressMode
    natGatewayId: egressMode == 'natGateway' ? natGateway!.outputs.natGatewayId : ''
    egressNextHopIp: egressNextHopIp
    tags: tags
  }
}

module firewall 'modules/egress-firewall.bicep' = if (egressMode == 'firewall') {
  name: 'firewall'
  params: {
    location: location
    namePrefix: namePrefix
    firewallSubnetId: network!.outputs.firewallSubnetId
    // Every subnet whose route table sends 0.0.0.0/0 here, not just the hosts: the
    // coordinator's cloud-init installs packages and the services host pulls images.
    sourcePrefixes: concat(
      [ hostsSubnetPrefix ],
      enableCoordinator ? [ coordSubnetPrefix ] : [],
      enableServicesHost ? [ servicesSubnetPrefix ] : []
    )
    tags: tags
  }
}

// --- cluster SSH key ---------------------------------------------------------

@description('''Key Vault purge protection. TRUE for anything that matters: nobody, not even
an owner, can purge the vault for 90 days. That also means teardown cannot purge it and a
rebuild into the same resource group with the same namePrefix collides with the
soft-deleted name until it expires. FALSE for throwaway dev builds you tear down and
rebuild. Once turned on it can never be turned off for that vault.''')
param keyVaultPurgeProtection bool = true

module keyVault 'modules/keyvault.bicep' = if (enableKeyVault || enableCoordinator) {
  name: 'keyvault'
  params: {
    enablePurgeProtection: keyVaultPurgeProtection
    location: location
    namePrefix: namePrefix
    peSubnetId: netPeSubnetId
    vnetId: netVnetId
    privateDnsZoneId: vaultDnsZoneId
    createPrivateDnsZone: createPrivateDnsZones
    createClusterSshSecret: enableCoordinator
    clusterSshPrivateKey: enableCoordinator ? clusterSshPrivateKey : 'unused'
    tags: tags
  }
}

// --- data and shared state ---------------------------------------------------

// vnetInjection needs a <server>.private.postgres.database.azure.com zone linked to the VNet
// BEFORE the server is created, and Azure will not wait for it. That is fine when we own DNS,
// or when the DNS team hands us the zone id - but with central DNS and no zone id the only way
// to satisfy it is to create and link a zone to a VNet we do not own, which needs
// Microsoft.Network/virtualNetworks/join/action on the VNet and is exactly what a central DNS
// team exists to prevent. So in that one combination the database goes behind a private
// endpoint instead: same private-only posture, one A record to request, no zone to link.
var pgEffectiveHaMode = pgSkuTier == 'Burstable' ? 'Disabled' : pgHighAvailabilityMode
var pgZoneReachable = createPrivateDnsZones || !empty(pgPrivateDnsZoneId)
var pgEffectiveMode = (pgNetworkMode == 'vnetInjection' && !pgZoneReachable) ? 'privateEndpoint' : pgNetworkMode

module postgres 'modules/postgres.bicep' = {
  name: 'postgres'
  params: {
    location: location
    namePrefix: namePrefix
    networkMode: pgEffectiveMode
    pgSubnetId: pgEffectiveMode == 'vnetInjection' ? netPgSubnetId : ''
    peSubnetId: netPeSubnetId
    existingPrivateDnsZoneId: pgPrivateDnsZoneId
    createPrivateDnsZone: createPrivateDnsZones
    // Burstable has no standby to fail over to, and asking for one is a deployment error
    // rather than a warning. pgHighAvailabilityModeUsed reports what was applied.
    highAvailabilityMode: pgEffectiveHaMode
    skuName: pgSkuName
    skuTier: pgSkuTier
    storageSizeGb: pgStorageSizeGb
    backupRetentionDays: pgBackupRetentionDays
    // Burstable cannot run it, so asking for it there fails the deployment rather than
    // being ignored.
    enablePgBouncer: pgSkuTier == 'Burstable' ? false : pgEnablePgBouncer
    vnetId: netVnetId
    administratorLogin: pgAdminUsername
    administratorPassword: pgAdminPassword
    postgresVersion: postgresVersion
    tags: tags
  }
}

module storage 'modules/storage.bicep' = {
  name: 'storage'
  params: {
    fileDnsZoneId: fileDnsZoneId
    blobDnsZoneId: blobDnsZoneId
    createPrivateDnsZone: createPrivateDnsZones
    enableBlobEndpoint: enableBlobEndpoint
    location: location
    namePrefix: namePrefix
    peSubnetId: netPeSubnetId
    vnetId: netVnetId
    tags: tags
  }
}

// --- front door (internal) ---------------------------------------------------

module loadBalancer 'modules/loadbalancer.bicep' = if (enableLoadBalancer) {
  name: 'loadbalancer'
  params: {
    location: location
    namePrefix: namePrefix
    hostsSubnetId: netHostsSubnetId
    frontendPrivateIp: lbFrontendIp
    servicesSubnetId: enableServicesHost ? netServicesSubnetId : ''
    servicesFrontendIp: enableServicesHost ? servicesFrontendIp : ''
    tags: tags
  }
}

// The consumer-facing boundary. L4 passthrough, so client certificates survive it.
module privateLink 'modules/privatelink.bicep' = if (enablePrivateLink) {
  name: 'privatelink'
  params: {
    location: location
    namePrefix: namePrefix
    natSubnetId: netPlsSubnetId
    frontendIpConfigId: loadBalancer!.outputs.frontendIpConfigId
    autoApprovalSubscriptionIds: plsAutoApprovalSubscriptionIds
    visibilitySubscriptionIds: plsVisibilitySubscriptionIds
    tags: tags
  }
}

// A second Private Link Service for the services estate. Separate from the TAK one so
// the consumer can approve, revoke and name the two paths independently.
module privateLinkServices 'modules/privatelink.bicep' = if (enablePrivateLink && enableServicesHost) {
  name: 'privatelink-svc'
  params: {
    location: location
    namePrefix: '${namePrefix}-SVC-VM'
    natSubnetId: netPlsSubnetId
    frontendIpConfigId: loadBalancer!.outputs.servicesFrontendIpConfigId
    natIpCount: 2
    autoApprovalSubscriptionIds: plsAutoApprovalSubscriptionIds
    visibilitySubscriptionIds: plsVisibilitySubscriptionIds
    tags: tags
  }
}

module dns 'modules/dns.bicep' = {
  name: 'dns'
  params: {
    namePrefix: namePrefix
    vnetId: netVnetId
    privateZoneName: privateZoneName
    recordName: dnsRecordName
    // hosts.outputs.hostIps, not hostPrivateIps: with dynamic allocation the second is
    // empty of meaning and the first is what the NIC ended up with.
    targetIp: enableLoadBalancer ? loadBalancer!.outputs.frontendIp : hosts.outputs.hostIps[0]
    createZone: createPrivateDnsZone
    tags: tags
  }
}

// A cluster host learns its own and its peers' overlay addresses from cloud-init, which is
// rendered at deploy time and runs exactly once. A dynamic address that changed afterwards
// could never reach it, so the overlay would come up pointing at addresses nobody holds.
var hostIpAllocationEffective = clusterMode ? 'static' : hostIpAllocation

// The service name, from the one place that knows it. Bicep inlines a variable that holds
// a runtime reference, so this is legal where the loop variable above was not.
var takFqdn = dns.outputs.fqdn

// --- hosts -------------------------------------------------------------------

module hosts 'modules/hosts.bicep' = {
  name: 'hosts'
  params: {
    location: location
    namePrefix: namePrefix
    hostsSubnetId: netHostsSubnetId
    backendPoolId: enableLoadBalancer ? loadBalancer!.outputs.backendPoolId : ''
    hostPrivateIps: hostPrivateIps
    hostIpAllocation: hostIpAllocationEffective
    hostCount: hostCount
    zones: zones
    vmSize: vmSize
    dataDiskSizeGb: dataDiskSizeGb
    dataDiskIops: dataDiskIops
    dataDiskMbps: dataDiskMbps
    adminUsername: adminUsername
    adminPublicKey: adminPublicKey
    coordinatorSshPublicKey: enableCoordinator ? clusterSshPublicKey : ''
    coordinatorIp: enableCoordinator ? coordinatorPrivateIp : ''
    pgHost: postgres.outputs.fqdn
    certStoreAccount: storage.outputs.storageAccountName
    dockerSubnet: dockerOverlaySubnet
    vxlanId: vxlanId
    clusterMode: clusterMode
    dockerPoolBase: dockerPoolBase
    tags: tags
  }
}

// --- services host -----------------------------------------------------------

module services 'modules/services.bicep' = if (enableServicesHost) {
  name: 'services'
  params: {
    location: location
    namePrefix: namePrefix
    servicesSubnetId: netServicesSubnetId
    backendPoolId: enableLoadBalancer ? loadBalancer!.outputs.servicesBackendPoolId : ''
    privateIp: servicesPrivateIp
    zone: zones[0]
    vmSize: servicesVmSize
    adminUsername: adminUsername
    adminPublicKey: adminPublicKey
    coordinatorSshPublicKey: enableCoordinator ? clusterSshPublicKey : ''
    coordinatorIp: enableCoordinator ? coordinatorPrivateIp : ''
    takServiceFqdn: takFqdn
    hostPrivateIps: hostPrivateIps
    pgHost: postgres.outputs.fqdn
    certStoreAccount: storage.outputs.storageAccountName
    tags: tags
  }
}

// --- monitoring --------------------------------------------------------------

module monitoring 'modules/monitoring.bicep' = if (enableAppInsights) {
  name: 'monitoring'
  params: {
    location: location
    namePrefix: namePrefix
    retentionDays: logAnalyticsRetentionDays
    dailyCapGb: logAnalyticsDailyCapGb
    usePrivateLink: appInsightsPrivateLink
    peSubnetId: netPeSubnetId
    vnetId: netVnetId
    tags: tags
  }
}

// --- coordinator -------------------------------------------------------------

module coordinator 'modules/coordinator.bicep' = if (enableCoordinator) {
  name: 'coordinator'
  params: {
    location: location
    namePrefix: namePrefix
    coordSubnetId: netCoordSubnetId
    privateIp: coordinatorPrivateIp
    zone: zones[0]
    vmSize: coordinatorVmSize
    adminUsername: adminUsername
    adminPublicKey: adminPublicKey
    keyVaultName: keyVault!.outputs.vaultName
    hostPrivateIps: hostPrivateIps
    pgHost: postgres.outputs.fqdn
    certStoreAccount: storage.outputs.storageAccountName
    tags: tags
  }
}

// Exactly one principal may read the cluster key, and it is not a TAK host.
module keyVaultAccess 'modules/keyvault-access.bicep' = if (enableCoordinator) {
  name: 'keyvault-access'
  params: {
    vaultName: keyVault!.outputs.vaultName
    principalIds: [ coordinator!.outputs.principalId ]
  }
}

// Agent and data collection rule, after every VM exists.
module monitoringAgent 'modules/monitoring-agent.bicep' = if (enableAppInsights) {
  name: 'monitoring-agent'
  params: {
    location: location
    namePrefix: namePrefix
    workspaceId: monitoring!.outputs.workspaceId
    vmNames: concat(
      hosts.outputs.hostNames,
      enableCoordinator ? [ coordinator!.outputs.name ] : [],
      enableServicesHost ? [ services!.outputs.name ] : []
    )
    tags: tags
  }
}

// --- outputs -----------------------------------------------------------------

output takServiceFqdn string = takFqdn
output loadBalancerFrontendIp string = enableLoadBalancer ? loadBalancer!.outputs.frontendIp : ''
output serviceTargetIp string = dns.outputs.targetIpOut
output hostNames array = hosts.outputs.hostNames
// With dynamic allocation this is the only place the addresses exist - nobody chose them.
// deploy.sh prints them, and the Ansible inventory is built from them.
output hostPrivateAddresses array = hosts.outputs.hostIps
output hostIpAllocationUsed string = hostIpAllocationEffective
output postgresFqdn string = postgres.outputs.fqdn
// Same server as TAK. Authentik connects through the pooler on 6432, TAK on 5432.
output authentikPostgresFqdn string = (enableServicesHost && enableAuthentikDb) ? postgres.outputs.fqdn : ''
output authentikDbNameOut string = authentikDbName
output authentikDbUserOut string = authentikDbUser
output certShareSmbPath string = storage.outputs.smbPath
output certStorageAccount string = storage.outputs.storageAccountName

// Feed these into the central DNS request when createPrivateDnsZones is false.
output filePrivateEndpointIp string = storage.outputs.fileEndpointIp
output pgPrivateEndpointIp string = postgres.outputs.privateEndpointIp
output blobPrivateEndpointIp string = storage.outputs.blobEndpointIp
output keyVaultPrivateEndpointIp string = (enableKeyVault || enableCoordinator) ? keyVault!.outputs.privateEndpointIp : ''
output egressModeUsed string = egressMode
// Not always what was asked for - see pgEffectiveMode above.
output pgNetworkModeUsed string = pgEffectiveMode
output pgHighAvailabilityModeUsed string = pgEffectiveHaMode
output pgSkuUsed string = '${pgSkuTier}/${pgSkuName}, ${pgStorageSizeGb} GiB'

output logAnalyticsWorkspaceName string = enableAppInsights ? monitoring!.outputs.workspaceName : ''
output appInsightsName string = enableAppInsights ? monitoring!.outputs.appInsightsName : ''
// Ansible reads this and writes it into the TAK containers' environment. It is not a
// password, but it is an ingestion credential - keep it out of git.
#disable-next-line outputs-should-not-contain-secrets
output appInsightsConnectionString string = enableAppInsights ? monitoring!.outputs.appInsightsConnectionString : ''

// Hand this alias to whoever builds the private endpoint on the consumer side.
output privateLinkServiceAlias string = enablePrivateLink ? privateLink!.outputs.alias : ''
output privateLinkServiceId string = enablePrivateLink ? privateLink!.outputs.privateLinkServiceId : ''
// Not cluster-specific any more: it holds the PKI keypair, the console password and the
// database password.
output keyVaultName string = (enableKeyVault || enableCoordinator) ? keyVault!.outputs.vaultName : ''
output servicesHostName string = enableServicesHost ? services!.outputs.name : ''
output servicesPrivateAddress string = enableServicesHost ? services!.outputs.privateIp : ''
output servicesPrivateLinkAlias string = (enablePrivateLink && enableServicesHost) ? privateLinkServices!.outputs.alias : ''
output coordinatorName string = enableCoordinator ? coordinator!.outputs.name : ''
output coordinatorPrivateAddress string = enableCoordinator ? coordinator!.outputs.privateIp : ''
// Read by ansible/inventory-from-outputs.sh into 91-infra.yml, so preflight checks
// /etc/docker/daemon.json against the value that was actually deployed.
output dockerPoolBase string = dockerPoolBase

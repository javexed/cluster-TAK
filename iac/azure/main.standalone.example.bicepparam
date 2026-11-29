using 'main.bicep'

// ---------------------------------------------------------------------------
// Basic single-box build on a VNet THIS TEMPLATE CREATES. Nothing outside the resource
// group is referenced, nothing has to be requested from another team, and the whole estate
// can be deleted and rebuilt without asking anyone.
//
// This is the parameter set for proving the build works before putting it on a shared
// spoke. The sequence is: deploy this, confirm TAK comes up, copy the certificate share
// off, delete the resource group, then deploy main.basic.example.bicepparam against the
// real spoke and put the certificates back.
//
// Copy to main.local.bicepparam (gitignored) and edit, or let ./configure.sh ask -
// answer "create one" when it asks about the network and "here" when it asks who owns
// private DNS.
//
// The difference from main.basic.example.bicepparam is four decisions:
//
//   network    created here, not joined          (existing*SubnetId all empty)
//   DNS        owned here, zones created         (createPrivateDnsZones = true)
//   database   injected into our own subnet      (pgNetworkMode = vnetInjection)
//   egress     a NAT gateway, because there is no other way out
//
// Everything else - sizes, versions, what is switched off - is deliberately identical, so
// that what this proves is also true of the spoke build.
// ---------------------------------------------------------------------------

// Names follow <org>-<env>-<project>-<region code>, with each resource appending its own
// type: ORG-DEV-TAK-CC-VM, ORG-DEV-TAK-CC-HOSTS-NSG, ORG-DEV-TAK-CC-PG-PE.
param namePrefix = 'ORG-DEV-TAK-CC'

param clusterMode = false

// A build to prove the template and tear down again. Purge protection would reserve the
// vault name for 90 days after every teardown. Leave it on (the default) for anything real.
param keyVaultPurgeProtection = false

// --- network (created) ------------------------------------------------------

// All three empty is what selects the created-VNet path. Set any one of them and the
// template joins an existing network instead and creates no VNet, subnets, NSG or route
// table - which is main.basic.example.bicepparam, not this file.
param existingHostSubnetId = ''
param existingDbSubnetId = ''
param existingPeSubnetId = ''

// A /24 is the whole estate, cluster included. 192.168.1.0/24 on purpose: it is obviously
// a standalone range that cannot route to anything else, which is the right signal for a
// network that is about to be thrown away. It will collide with a home or lab LAN if you
// ever VPN into this, so change it if that matters.
param vnetAddressPrefix = '192.168.1.0/24'
param hostsSubnetPrefix = '192.168.1.64/27'
param pgSubnetPrefix = '192.168.1.96/28'
param peSubnetPrefix = '192.168.1.112/28'

// Must fall inside hostsSubnetPrefix. Length sets the host count; one host, one zone.
param hostPrivateIps = [ '192.168.1.70' ]
param zones = [ '1' ]

// Nothing else is linked to this VNet, so the NSG rules are ours to make and the source
// ranges can be real. Narrow these to the addresses you will actually test from - the
// whole point of a standalone build is that nobody else's policy is protecting it.
param clientSourcePrefix = '10.0.0.0/8'
param mgmtSourcePrefix = '10.10.0.0/16'

// --- egress -----------------------------------------------------------------

// A NAT gateway, and this is not optional. Azure retired default outbound access for new
// VNets on 30 September 2025: a VM in a subnet created after that date, with no public IP,
// no NAT gateway and no load balancer outbound rule, has NO route to the internet at all.
// The install needs apt and the TAK release download, so egressMode 'none' here produces a
// VM that boots and then fails on the first package.
//
// The gateway and its public IP are created by this deployment and deleted with it. It is
// outbound only - it opens nothing inbound.
param egressMode = 'natGateway'
param onPremEgressNextHopIp = ''

// --- DNS (owned here) -------------------------------------------------------

// Nothing else links zones to this VNet, so we create and link our own and every private
// endpoint registers itself. No records to request, nothing to wait for - which is most of
// why a standalone run is worth doing first.
param createPrivateDnsZones = true

// The TAK host's own name. Created here, so the A record appears without asking. This name
// must match the SAN on the TAK server certificate.
param createPrivateDnsZone = true
param privateZoneName = 'tak-dev.example.com'
param dnsRecordName = '@'

// Empty: we are creating the zones, not being handed them.
param vaultDnsZoneId = ''
param fileDnsZoneId = ''
param blobDnsZoneId = ''
param pgPrivateDnsZoneId = ''

// --- database ---------------------------------------------------------------

// TAK Server 5.8 requires PostgreSQL 18, and the console refuses a 5.8 install while it
// can see 15.
param postgresVersion = '18'

// vnetInjection, which is available here precisely because we own DNS. Injection needs a
// <server>.private.postgres.database.azure.com zone linked to the VNet before the server
// starts; that is ours to create, so it happens. On a shared spoke under central DNS it is
// not ours to link, and main.bicep downgrades to privateEndpoint - so expect the spoke run
// to differ here, and expect that to be the only database difference.
//
// FIXED AT CREATION either way: the two modes do not convert.
param pgNetworkMode = 'vnetInjection'

// Standalone proving run. ZoneRedundant doubles the database compute cost to protect a
// tier sitting behind one VM, on an estate that is going to be deleted.
param pgHighAvailabilityMode = 'Disabled'

// Smallest thing that proves the build: 64 GiB provisions 240 IOPS, which is plenty to
// install a schema and connect some clients. Burstable supports neither HA nor PgBouncer,
// and is documented as not for production - correct for an estate you are about to delete,
// WRONG to carry into run 2 unchanged. STORAGE ONLY GROWS, so starting small costs nothing.
// Confirm the tier/version/SKU combination against 'list-skus' for your region first: ARM
// refuses an unsold combination with SkuNotAvailable during the create, and neither
// what-if nor validate catches it.
param pgSkuName = 'Standard_B2ms'
param pgSkuTier = 'Burstable'
param pgStorageSizeGb = 64
param pgBackupRetentionDays = 7

// --- host -------------------------------------------------------------------

// A throwaway estate, so the smallest size that meets the TrustedLaunch, Premium SSD v2
// and accelerated-networking constraints. D2s_v5 caps uncached disk at ~85 MB/s against
// infra-TAK's 400+ "good" bar, which is fine for proving the build and useless for
// measuring it. With the database external the local disk mostly carries logs and layers.
param vmSize = 'Standard_D2s_v5'

// Docker's untouched defaults are 172.17.0.0/16 for docker0 and successive /16s out of
// 172.17.0.0/12 for every compose network. Nothing on a standalone VNet can collide with
// that, but keep the value identical to the spoke run so the host configuration you prove
// here is the one you deploy there.
param dockerPoolBase = '10.41.0.0/16'

// --- not built --------------------------------------------------------------

param enableCoordinator = false
param enableServicesHost = false
param enableAuthentikDb = false
param enablePrivateLink = false
param enableLoadBalancer = false
param enableAppInsights = false
param appInsightsPrivateLink = true

// Off here as on the spoke. The storage account and its takcerts share are created either
// way; this is a SECOND private endpoint on the same account for blob backups of the CA,
// and nothing in this repo writes to it.
param enableBlobEndpoint = false

// Off here as on the spoke: nothing reads the vault on a single-box build. deploy.sh
// writes the database password into it and the same password already lives in
// group_vars/all/99-vault.yml, which is the store Ansible actually reads.
param enableKeyVault = false

// --- must be supplied -------------------------------------------------------

// The admin user's SSH public key. Validated as a well-formed ssh-ed25519 key.
param adminPublicKey = 'ssh-ed25519 AAAA... replace-me'

// From the environment, never from the command line - an az argument is visible in the
// process list to anyone on the box.
//
//   TAK_PG_ADMIN_PASSWORD='...' ./deploy.sh --params main.standalone.example.bicepparam
//
// The empty default exists only so a what-if still compiles; deploy.sh refuses a real
// deployment without it.
param pgAdminPassword = readEnvironmentVariable('TAK_PG_ADMIN_PASSWORD', '')

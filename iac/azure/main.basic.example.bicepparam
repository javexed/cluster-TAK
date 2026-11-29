using 'main.bicep'

// ---------------------------------------------------------------------------
// Basic single-box build into an existing spoke. Copy to main.local.bicepparam, which is
// gitignored, and put your own ids in it - or let ./configure.sh ask and write
// main.generated.bicepparam for you. The cluster parameter set is
// main.cluster.example.bicepparam.
//
// The network is NOT ours: the subnets already exist in somebody else's resource group,
// so this template creates no VNet, no subnets, no NSGs and no route table.
// Deploying needs Microsoft.Network/virtualNetworks/subnets/join/action on both
// subnets, granted to whatever identity runs the deployment.
// ---------------------------------------------------------------------------

// Names follow <org>-<env>-<project>-<region code>, with each resource appending its own
// type: ORG-DEV-TAK-CC-VM, ORG-DEV-TAK-CC-HOSTS-NSG, ORG-DEV-TAK-CC-PG-PE.
param namePrefix = 'ORG-DEV-TAK-CC'

param clusterMode = false

var spokeVnet = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ORG-DEV-SPOKENET-CC-RG/providers/Microsoft.Network/virtualNetworks/ORG-DEV-SPOKE-CC-VNET'

// The TAK host, and the private endpoints for Key Vault and storage.
// Endpoints can share a subnet with VMs; a delegated subnet cannot hold them at all, which
// is why they do not go in the DB subnet.
param existingHostSubnetId = '${spokeVnet}/subnets/ORG-DEV-TAK'

// Must be delegated to Microsoft.DBforPostgreSQL/flexibleServers for PostgreSQL to go IN
// it rather than behind an endpoint. configure.sh checks the delegation and sets
// pgNetworkMode from what it finds.
param existingDbSubnetId = '${spokeVnet}/subnets/ORG-DEV-TAK-DB'

// Empty = use the host subnet, which needs privateEndpointNetworkPolicies disabled to hold
// endpoints. configure.sh checks that too.
param existingPeSubnetId = ''

// One host, one zone. Length of hostPrivateIps sets the host count. Must be free in the
// host subnet - configure.sh checks with az network vnet check-ip-address.
// static reserves the address below; dynamic omits it and lets Azure assign the next free
// one in the subnet, reading it back off the NIC for the DNS record, cloud-init and the
// deployment outputs. dynamic is the honest answer when the subnet is somebody else's and
// no address has been cleared with IPAM - the cost is that a dynamic address is released
// on DEALLOCATE, so a stop/start can come back on a different one and leave the A record
// stale. Not available for the cluster: the VXLAN peer list is baked into cloud-init.
param hostIpAllocation = 'static'
param hostPrivateIps = [ '192.168.1.70' ]
param zones = [ '1' ]

// Not built in the basic estate.
param enableCoordinator = false
param enableServicesHost = false

// Authentik keeps its own container PostgreSQL, as shipped. Putting it on the shared
// Flexible Server was a cluster-era deviation and is gone.
param enableAuthentikDb = false

// --- front door -------------------------------------------------------------

// Field devices reach the spoke directly, so there is nothing for a Private Link Service to
// solve. Dropping PLS drops the internal load balancer with it: the LB existed only because
// a PLS can only be created over a Standard LB frontend. Devices connect to the host.
param enablePrivateLink = false
param enableLoadBalancer = false

// tak-dev.example.com lives in the central zone, managed manually. We create nothing; the A
// record pointing at 192.168.1.70 has to be requested from your DNS team, and the TAK
// certificate SAN must carry this exact name.
param createPrivateDnsZone = false
param privateZoneName = 'tak-dev.example.com'
param dnsRecordName = '@'

// Private DNS is centrally managed and MANUAL, so we create no privatelink zones. A VNet
// can be linked to only one zone of a given name; creating a second and linking it to the
// spoke would fail outright. The endpoints are still created, and the deployment outputs
// filePrivateEndpointIp / blobPrivateEndpointIp / keyVaultPrivateEndpointIp give the
// addresses to hand your DNS team. Records to request:
//
//   <account>.file.core.windows.net          A -> filePrivateEndpointIp
//   <server>.postgres.database.azure.com     A -> pgPrivateEndpointIp
//   tak-dev.example.com                      A -> 192.168.1.70
//
// and, only if you switch them on:
//
//   <account>.blob.core.windows.net          A -> blobPrivateEndpointIp
//   <vault>.vault.azure.net                  A -> keyVaultPrivateEndpointIp
//
// Nothing resolves until these exist. The file record is the one that stops the deploy:
// Ansible mounts //<account>.file.core.windows.net/takcerts, and an unresolvable name
// fails the mount rather than falling back to anything.
//
// If they would rather hand over zone ids, set the three below and the endpoints register
// themselves - no manual records, no drift.
param createPrivateDnsZones = false
param vaultDnsZoneId = ''
param fileDnsZoneId = ''
param blobDnsZoneId = ''

// PostgreSQL follows the same rule, which is why it is behind a private endpoint below.
// vnetInjection would need a <server>.private.postgres.database.azure.com zone created here
// and linked to ORG-DEV-SPOKE-CC-VNET before the server starts - that needs
// Microsoft.Network/virtualNetworks/join/action on a VNet the platform team owns, which is
// the thing central DNS exists to prevent. main.bicep downgrades that combination to
// privateEndpoint rather than attempt it; pgNetworkModeUsed in the outputs says what ran.
// If the platform team would rather own the zone, they create and link it, you point
// pgPrivateDnsZoneId at it, and vnetInjection becomes available again - the zone has to
// exist and be linked BEFORE the server is created.

// --- storage and secrets ----------------------------------------------------

// The Azure Files share is no longer shared between hosts - there is one host. It stays as
// the off-box copy of the CA and server keypair, which matters because infra-TAK's deploy
// path runs rm -rf /opt/tak/certs/files before regenerating.
// The storage account and its takcerts share are created either way - Ansible mounts the
// share over /opt/tak/certs/files as the off-box copy of the CA and server keypair, which
// matters because infra-TAK's deploy path runs rm -rf on that directory before
// regenerating. This is the SECOND private endpoint on the same account, for backing up CA
// material as blobs, and nothing in this repo uses it yet.
param enableBlobEndpoint = false

// Key Vault for the enterprise PKI keypair, the console admin password and the database password.
// It is RBAC-authorized and the template assigns nobody: whoever operates this needs Key
// Vault Secrets Officer on it, granted separately.
// Nothing reads the vault on a single-box build: deploy.sh writes the database password
// into it, and the same password already lives in group_vars/all/99-vault.yml, which is
// the store Ansible reads. Turn it on if you want that secret in a store with RBAC, audit
// and rotation - it costs one private endpoint. The cluster build needs it either way,
// because the hosts fetch the cluster SSH key from it.
param enableKeyVault = false

// --- database ---------------------------------------------------------------

// TAK Server 5.8 requires PostgreSQL 18, and the console refuses a 5.8 install while it
// can see 15. Greenfield on 18 avoids a managed major-version upgrade later - that is a
// scheduled outage, and Azure's upgrade dialog defaults to "Validate only".
param postgresVersion = '18'

// A private endpoint, because private DNS is central here - see the DNS block above. The
// DB subnet's delegation goes unused and the endpoint sits in the host subnet; the cost is
// one more record in the manual queue:
//
//   org-dev-tak-cc-pg.postgres.database.azure.com  A  -> the PG endpoint address
//
// FIXED AT CREATION - there is no conversion between the two modes afterwards, so changing
// this later means destroying the server and restoring a backup.
// DEV. Zone-redundant HA would roughly double the database compute cost to protect a
// tier that sits behind ONE TAK VM - the VM fails first. What it does buy is turning
// Azure's monthly managed-maintenance restart into a failover instead of a few minutes of
// downtime; decide that against what DEV is for. Production should be ZoneRedundant.
param pgHighAvailabilityMode = 'Disabled'


// --- database sizing --------------------------------------------------------

// DEV. On Premium SSD the storage size is also what buys IOPS: 64 GiB provisions
// 240 IOPS. STORAGE ONLY GROWS - Azure does not support shrinking it - so this is sized
// deliberately low with autoGrow left on, rather than sized for a year of growth.
//
// Watch it: TAK retention is off out of the box, so nothing is ever deleted, and at 95%
// full the server switches itself to READ-ONLY. Set a storage alert.
//
// Burstable is a CPU-credit tier: baseline CPU, credits spent to exceed it, and when they
// run out the server can stop answering. Microsoft documents it as not for production, not
// entitled to 24/7 support, and possibly without root cause analysis. It also supports
// NEITHER high availability NOR the built-in PgBouncer - main.bicep forces HA off here
// rather than letting the deployment fail on it. PROD wants GeneralPurpose/D4ds_v5/512 GiB.
//
// Tier, version and SKU are not independent, and SkuNotAvailable arrives from ARM during
// the create - neither what-if nor validate checks regional capacity. Confirm the exact
// combination with 'az postgres flexible-server list-skus -l canadacentral -o json'
// before changing any of the three.
param pgSkuName = 'Standard_B2ms'
param pgSkuTier = 'Burstable'
param pgStorageSizeGb = 64
param pgBackupRetentionDays = 7

param pgNetworkMode = 'privateEndpoint'
param pgPrivateDnsZoneId = ''

// --- host ---------------------------------------------------------------------

// This file is the DEV example, so it is sized for dev: 2 vCPU and 8 GiB, the smallest size
// that still meets the constraints below. It runs the JVM, Docker, Caddy and the console
// with the database external, but leaves little for the page cache - do not read
// performance numbers off it, and set the JVM heap deliberately rather than letting it
// default to a quarter of RAM. D4s_v5 is the step up; configure.sh suggests D8s_v5 for QA
// and PROD.
//
// Resizing is a reboot, not a rebuild - unlike the data disk and the database storage,
// which only ever grow. Undersize this on purpose.
//
// The VM is also the disk ceiling: D2s_v5 caps uncached disk at ~3,750 IOPS and 85 MB/s,
// D4s_v5 at ~6,400 and 145, D8s_v5 at ~12,800 and 290, against infra-TAK's 400+ MB/s
// "good" bar. With the database external the local disk mostly carries logs and container
// layers.
param vmSize = 'Standard_D2s_v5'

// Routing on the spoke is the platform team's. We neither create a route table nor touch
// theirs. NOT YET CONFIRMED whether ORG-DEV-TAK carries one: with no route table the VM
// egresses straight to the internet through Azure's default route, which is a different
// security posture from forced tunnelling and changes nothing in this template but changes
// what the deploy can reach.
param egressMode = 'none'
param onPremEgressNextHopIp = ''

// Docker's untouched defaults are 172.17.0.0/16 for docker0 and successive /16s out of
// 172.17.0.0/12 for every compose network - and infra-TAK brings up a lot of them. Any
// on-prem destination inside those ranges is silently unreachable from the host: the local
// bridge route beats the default route. CLEAR THIS RANGE WITH IPAM - it has to be free
// everywhere the host needs to reach, not just free on the spoke.
// ansible/verify.yml asserts it against onprem_prefixes.
param dockerPoolBase = '10.41.0.0/16'

param enableAppInsights = false
param appInsightsPrivateLink = true

// --- must be supplied -------------------------------------------------------

// These fed the NSG rules this template used to create. With the NSGs now platform-owned
// they are inert here, and the equivalent rules (8089/8443/8446 from devices, 22/5001 from
// management) have to be requested on the existing subnet NSGs instead.
param clientSourcePrefix = '10.0.0.0/8'
param mgmtSourcePrefix = '10.10.0.0/16'

// The admin user's SSH public key. Validated as a well-formed ssh-ed25519 key (32-byte
// public key, no trailing bytes).
param adminPublicKey = 'ssh-ed25519 AAAA... replace-me'

// The vault is created BY this deployment, so the database password cannot come from it on
// the first run. It is read from the environment instead: a value on the az command line is
// visible in the process list to anyone on the box, an environment variable is not.
//
//   TAK_PG_ADMIN_PASSWORD='...' ./deploy.sh
//
// deploy.sh writes it into the new vault afterwards, so the next run can use a reference.
// The empty default exists only so the template still compiles for a what-if or a build;
// deploy.sh refuses to run a real deployment without it.
param pgAdminPassword = readEnvironmentVariable('TAK_PG_ADMIN_PASSWORD', '')

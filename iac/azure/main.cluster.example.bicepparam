using 'main.bicep'

// --- must be supplied -------------------------------------------------------

// Where TAK clients arrive from: the client range reachable over ExpressRoute,
// site-to-site VPN or the private cellular APN. Not an internet range.
param clientSourcePrefix = '10.0.0.0/8'

// Where SSH and the infra-TAK console (5001) may be reached from.
param mgmtSourcePrefix = '10.10.0.0/16'

// SSH public key for the admin user.
param adminPublicKey = 'ssh-ed25519 AAAA... replace-me'

// Supply from Key Vault in the pipeline:
//   az deployment group create ... --parameters pgAdminPassword=@Microsoft.KeyVault(...)
param pgAdminPassword = ''

// --- commonly adjusted ------------------------------------------------------

param namePrefix = 'ORG-DEV-TAK-CC'

// What makes this the cluster: the overlay cloud-init, the VXLAN NSG rule and static
// addresses. Without it main.bicep's default (false) builds three standalone boxes behind
// a load balancer whose health probe none of them answers.
param clusterMode = true
// The name devices connect to, and the name that must be in the certificate SAN.
// Changing it later means re-issuing enrolment packages to the whole fleet, so settle
// it before Phase 1. Production is tak.example.com (confirmed).
param privateZoneName = 'tak-dev.example.com'
param dnsRecordName = '@'

// 'none' assumes a default route arrives from an ExpressRoute or VPN gateway.
// 'firewall' is the recommendation once an egress policy is agreed.
param egressMode = 'none'

// D8s_v5 caps disk throughput at roughly 290 MB/s against infra-TAK's 400+ MB/s
// "good" bar. With the database external the local disk mostly carries logs, so
// this is a conscious trade. D16s_v5 reaches 600 MB/s.
param vmSize = 'Standard_D8s_v5'

// --- Private Link ingress ---------------------------------------------------

// The consumer-facing boundary. The consumer creates a private endpoint against the alias
// this template outputs; the two VNets are never peered or routed to each other.
param enablePrivateLink = true

// PLS source-NATs from its own subnet, so those are the addresses TAK will log as the
// client address. Device identity still comes from the client cert and the CoT UID. The
// subnet numbering is left to main.bicep, which carves every subnet out of one
// vnetAddressPrefix - override one prefix here only together with that one.

// Leave empty and every private-endpoint connection waits for manual approval on the
// TAK side. Add the consumer's subscription id here once the pattern is agreed.
param plsAutoApprovalSubscriptionIds = []
param plsVisibilitySubscriptionIds = []

// --- coordinator ------------------------------------------------------------

// The control-plane VM. It owns the only SSH key that can reach the TAK hosts, runs
// the cluster Ansible, and executes restart-on-heal. Set false only if you intend to
// drive the three hosts from your own Ansible control node outside this VNet.
param enableCoordinator = true

param coordinatorVmSize = 'Standard_D2s_v5'

// Public half: added to the admin user's authorized_keys on all three TAK hosts.
param clusterSshPublicKey = ''

// Private half: stored as the Key Vault secret 'tak-cluster-ssh-key' and fetched at
// boot by the coordinator's managed identity alone. Never enters cloud-init, and never
// lands on a TAK host.
//   --parameters clusterSshPrivateKey=@Microsoft.KeyVault(...)
param clusterSshPrivateKey = ''

// --- services host ----------------------------------------------------------

// The SSO broker, CloudTAK, TAK Portal, Node-RED, Federation Hub and MediaMTX.
// Kept off the TAK hosts: they compete for the CPU and bandwidth the CoT path needs,
// and none of them are life-safety. Losing this host costs new logins, the browser
// clients, video and partner federation - it does NOT cost field devices their picture.
param enableServicesHost = true

// MediaMTX dominates this. D4s_v5 is enough for the web estate alone; size up once the
// stream count and resolution are known.
param servicesVmSize = 'Standard_D8s_v5'

// --- Authentik database -----------------------------------------------------

// Authentik's backend on the managed Flexible Server rather than the container Postgres
// infra-TAK generates. Same server as TAK, separate database and role.
//
// Watch item: Authentik's django_channels_postgres_message table has a documented history
// of runaway growth. Sharing a server means that growth consumes TAK's storage too, so
// autogrow stays on, the role gets a connection limit, and a storage alert is required
// rather than optional. infra-TAK's own channels-table monitor covers the other half.
param enableAuthentikDb = true
param authentikDbName = 'authentik'
param authentikDbUser = 'authentik'

// --- monitoring -------------------------------------------------------------

// Log Analytics + workspace-based Application Insights. Off by default: enabling it
// attaches a Java agent to every TAK JVM, which changes their command lines, and Guard
// Dog matches on process. Confirm that before turning it on in anger.
param enableAppInsights = false

// With egressMode 'none' the hosts have no path to the Azure Monitor ingestion endpoints,
// so telemetry has to go through an Azure Monitor Private Link Scope. Leave true unless
// you have deliberately opened an egress path.
param appInsightsPrivateLink = true

param logAnalyticsRetentionDays = 90

// Guard rail, not a nicety: Log Analytics bills per GB and TAK messaging is chatty.
param logAnalyticsDailyCapGb = 5

// --- database sizing --------------------------------------------------------

// Production shape. 512 GiB provisions 2,300 IOPS, which is the point where the D4ds_v5's
// own 6,400 cap becomes the limit rather than the disk. STORAGE ONLY GROWS, and with TAK
// retention off the database does too - at 95% full the server goes READ-ONLY, so set a
// storage alert rather than relying on autoGrow alone.
param pgSkuName = 'Standard_D4ds_v5'
param pgSkuTier = 'GeneralPurpose'
param pgStorageSizeGb = 512
param pgBackupRetentionDays = 35

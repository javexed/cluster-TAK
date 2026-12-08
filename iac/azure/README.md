# TAK active-active on infra-TAK — Azure infrastructure (Bicep)

Deploys the infrastructure for the multi-host Docker design: three hosts across
Availability Zones joined by a VXLAN overlay, an internal L4 load balancer, a
VNet-integrated PostgreSQL Flexible Server, and a private Azure Files share for the
shared certificate store. **No VM carries a public IP.**

Compiled and linted clean with Bicep CLI 0.48.1.

```
iac/
  main.bicep              entry point
  main.standalone.example.bicepparam  single box on a VNet this creates — nothing external
  main.basic.example.bicepparam   single box into an existing spoke — copy, do not edit in place
  main.cluster.example.bicepparam cluster parameters
  deploy.sh               validate, what-if, confirm, create
  cloud-init/
    tak-host.yaml         VXLAN overlay unit, laid down before Docker starts
  modules/
    network.bicep         VNet, subnets, NSG, route table
    egress-nat.bicep      NAT gateway        (egressMode = natGateway)
    egress-firewall.bicep Azure Firewall     (egressMode = firewall)
    loadbalancer.bicep    internal Standard LB
    postgres.bicep        Flexible Server, zone-redundant, private access
    storage.bicep         Azure Files ZRS behind a private endpoint
    hosts.bicep           three VMs, static IPs, Premium SSD v2
    dns.bicep             private zone + A record
```

## Prerequisites

Two tools, and only one of them is optional:

| Tool | Minimum | Why |
|---|---|---|
| Azure CLI (`az`) | **2.53.0** | The only thing that can submit a deployment. 2.53 is where `.bicepparam` parameter files became usable. |
| Bicep | **0.22.6** | Compiles `main.bicep`. `az` manages its own copy — `az bicep install` — so a separate install is optional. 0.22.6 is where the `using` statement landed. |

`configure.sh` and `deploy.sh` check both and say what to do about it. `configure.sh`
carries on without `az` (you can build a parameter file on any laptop, it just will not
be validated against Azure); `deploy.sh` stops, because without `az` and a current login
there is nothing it can do.

```bash
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash   # Ubuntu/Debian
az login                 # or: az login --use-device-code on a headless box
az account list -o table  # the subscriptions this login can see
az bicep install         # optional; az does it on first use anyway
az bicep version
```

`configure.sh` lists those subscriptions for you and asks which one, so the GUID never
has to be typed. `az bicep install` downloads from GitHub releases, which is the step
most likely to be blocked by a proxy — hence the check before, rather than during, a
deployment.

## Deploy

```bash
./configure.sh            # or ../../configure.sh azure, which comes here
./deploy.sh --what-if --params main.generated.bicepparam
./deploy.sh --params main.generated.bicepparam   # asks for the DB password
```

With no `--params`, `deploy.sh` uses `main.generated.bicepparam` when one exists and the
basic example otherwise. It **refuses** any parameter file still carrying the example
placeholder subscription `00000000-...`: what-if does not resolve ids outside the current
subscription, so a plan against placeholder subnets comes back clean and reads as a real
one. An `ORG-` name prefix is only a warning - it deploys, it just names everything after
nobody.

## Start over

```bash
./teardown.sh                 # print what would be deleted, and stop
./teardown.sh --yes           # delete it, after typing the resource group name
./teardown.sh --keep-storage  # leave the certificate storage account alone
```

It selects resources in the group tagged `workload=tak-server`, which `main.bicep` puts on
everything it creates, plus untagged resources matching the name prefix - the OS disk Azure
makes implicitly. Everything else in the group is listed and left alone, and nothing outside
the group is touched: joining a subnet does not make the subnet ours.

A dry run is the default. `--yes` still requires the group name typed in full, or
`--confirm <group>` for a pipeline. `--group` deletes the whole resource group, and refuses
if the group holds anything this deployment did not create.

Four things it cannot undo, all printed before it asks: the database goes with its data,
the certificate share goes with the storage account, a Key Vault is purged rather than left
soft-deleted (otherwise the name stays reserved and the next deployment fails on it), and
any DNS records requested by hand are left pointing at addresses that will be reassigned.

`./deploy.sh --destroy` hands over to the same script. It is deliberately a separate file:
`--destroy` sitting next to `--what-if` on a line typed twenty times a week is one
keystroke from a deleted estate.

### How the database attaches

`configure.sh` asks the mode and then asks for the subnet that mode needs - a delegated
one for VNet integration, an endpoint one (blank meaning the host subnet) for a private
endpoint. The choice is **permanent at server creation**; there is no conversion either way.

VNet integration additionally needs a private DNS zone linked to the VNet *before* the
server is created. With `createPrivateDnsZones = true` the deployment makes one. Under
central DNS it cannot, and another team's PostgreSQL zone is no substitute: Azure names
these zones after the **server**, with the record at the apex, so their zone resolves their
name and not ours. One of these has to exist and be linked:

- `private.postgres.database.azure.com` - the shared form, a record per server
- `<our-server>.private.postgres.database.azure.com`

`configure.sh` says so and offers a private endpoint instead. If the zone does get created,
set `pgPrivateDnsZoneId` to its id; `main.bicep` falls back to a private endpoint rather
than failing when it is empty.

On the private-endpoint path nothing resolves until the records exist. `deploy.sh` prints
every address to request at the end of a deployment - that is the hand-off to the DNS team,
and it is the only manual step the basic build has.
### Database sizing

Four parameters, suggested from the environment code `configure.sh` already asks for. All
of them stay editable, and one of them is permanent.

| | DEV | QA | PROD |
|---|---|---|---|
| `pgSkuTier` | `Burstable` | `GeneralPurpose` | `GeneralPurpose` |
| `pgSkuName` | `Standard_B2ms` (2 vCore, 8 GiB) | `Standard_D2ds_v5` (2, 8 GiB) | `Standard_D4ds_v5` (4, 16 GiB) |
| `pgStorageSizeGb` | 64 → 240 IOPS | 128 → 500 IOPS | 512 → 2,300 IOPS |
| `pgHighAvailabilityMode` | `Disabled` | `Disabled` | `ZoneRedundant` |
| `pgBackupRetentionDays` | 7 | 7 | 35 |

Four things decide those numbers:

**On Premium SSD you buy IOPS by buying storage.** The size sets the provisioned rate —
64 GiB gives 240, 128 gives 500, 256 gives 1,100, 512 gives 2,300, 1 TiB gives 5,000. The
SKU caps it separately (a D4ds_v5 tops out at 6,400), so below 512 GiB the *disk* is the
limit and not the server. That, not data volume, is why PROD is 512 GiB.

**Storage only grows.** Azure does not support shrinking it, so oversizing is a permanent
bill and undersizing is an online resize. Undersize deliberately; `autoGrow` is on.

**TAK retention is off out of the box**, so the database grows without bound — and at 95%
full, or under 5 GiB free, the server switches itself to **read-only**. `autoGrow` buys
time, not immunity. Set a storage alert, and consider turning retention on.

**Burstable is a credit tier, for DEV and QA only.** It runs at baseline CPU and spends
credits to exceed it; when they run out the server can stop answering. Microsoft documents
it as not for production, not entitled to 24/7 support, and possibly without root cause
analysis. It also supports **neither high availability nor the built-in PgBouncer** —
`main.bicep` forces HA to `Disabled` and PgBouncer off on Burstable rather than letting
the deployment fail, and reports what it used as `pgHighAvailabilityModeUsed` and
`pgSkuUsed`.

QA on Burstable is the trap worth naming: QA is where you measure, and a number taken after
the credits ran out is not a number.

### Which parameter set

| | `--standalone` | default (basic) | `--cluster` |
|---|---|---|---|
| VNet | created here | joined, platform-owned | joined |
| private DNS | created and linked here | central, records requested | central |
| database | `vnetInjection` | `privateEndpoint` | `privateEndpoint` |
| egress | NAT gateway created here | `none` — the spoke's route table | the spoke's |
| references outside the RG | none | two subnets, needs `join/action` | several |

**Prove the build standalone first.** `--standalone` depends on nothing another team owns,
so it fails for template reasons only — not for a missing DNS record or an ungranted
`join/action`. Delete it and redeploy against the spoke once it works:

```bash
./deploy.sh --standalone                               # run 1: prove it
# ... confirm TAK comes up, then copy the takcerts share off ...
az group delete -n ORG-DEV-TAK-CC-RG
./deploy.sh                                            # run 2: the real spoke
```

**Copy the certificate share off before you delete.** Run 1 generates the CA, and the
storage account goes with the resource group — every client certificate issued against
that CA stops verifying. The account name is derived from the resource group id and the
name prefix, so it comes back identically on run 2; the contents do not.

Two things genuinely differ between the runs and both are deliberate. The database is
injected on run 1 and behind a private endpoint on run 2, because `vnetInjection` needs a
DNS zone linked to the VNet and that is not yours to link on a shared spoke — `main.bicep`
downgrades it rather than fail, and `pgNetworkModeUsed` in the outputs says which ran. And
run 1 creates a NAT gateway because **Azure retired default outbound access for new VNets
on 30 September 2025**: a VM with no public IP, no NAT gateway and no load balancer
outbound rule has no route to the internet at all, so the install cannot reach apt.

**A real deployment what-ifs first.** `deploy.sh` validates, runs the what-if, prints it
and waits for a yes before it creates anything — so the second command above is not a
blind run, and `--what-if` is for when you want the answer without being asked the
question. A what-if that fails stops the deployment: it uses the same template and the
same permissions, so it failing is the deployment failing a minute earlier.

`--yes` skips the confirmation, and is the only form that works unattended — without a
terminal to confirm on, `deploy.sh` refuses rather than assuming yes.

### The resource group

`configure.sh` checks whether the group exists. If it does, it reports the group's region
and carries on. If it does not, it says so and asks whether `deploy.sh` should create it;
the answer is saved, so you are asked once.

`deploy.sh` then stops rather than deploying into nothing, and before creating anything it
prints the name, the region **and the subscription** and waits for a yes — the subscription
being the part nobody checks and the expensive one to get wrong.

```bash
./deploy.sh --create-rg      # create it if missing, after confirming
./deploy.sh --no-create-rg   # never create it, whatever configure.sh recorded
./deploy.sh --create-rg --yes  # no confirmation, for an unattended run
```

Creating a resource group needs **Contributor on the subscription**, which is a different
grant from Contributor on the group. Groups are often pre-created for you by a
platform team under their own naming and policy, so `AuthorizationFailed` or
`RequestDisallowedByPolicy` here is the expected answer, not a misconfiguration — ask them
for the group instead. A group's own location is only metadata; resources deploy to the
region in the parameter file either way.


### Where the database password ends up

The password is passed in the environment, never as `--parameters`, because a parameter
is visible in the process list for as long as the deployment runs.

After a successful deployment `deploy.sh` records it. If the parameter file created a Key
Vault it goes there as `tak-pg-admin`, which needs **Key Vault Secrets Officer** on the
vault — the template assigns nobody, so this step is where you find out whether you have
it. With `enableKeyVault: false`, which is the basic build, there is no vault, and the
only copy of the password is the shell it was typed into. So `deploy.sh` offers to put it
in `ansible/inventory/group_vars/all/99-vault.yml` instead, which is the store the
playbooks read and is gitignored.

```bash
./deploy.sh --vault      # record it there without asking
./deploy.sh --no-vault   # never offer; you are keeping it somewhere else
```

It is written as a **per-variable `!vault` block**, so adding one value never decrypts the
others and an interrupted run cannot leave the file in plaintext. Neither the password nor
the passphrase is ever an argument: the password goes to `ansible-vault` on stdin and the
passphrase through a file in a private directory removed on exit.

Two things it will not do. It will not append to a file that is **encrypted as a whole** —
it says so and points you at `ansible-vault edit`. And it will not write a block under a
passphrase that does not match the blocks already in the file: a file holding two
passphrases cannot be loaded at all, and it reports itself as a decryption failure on
whichever value you did not touch. Without a terminal it records nothing rather than
hanging on a passphrase prompt, and says so.

### Parameter files and the password

A `.bicepparam` file names its own template in its `using` statement, so **do not pass
`--template-file` alongside one** — `az` rejects the combination. To deploy by hand:

```bash
az deployment group create -g ORG-DEV-TAK-CC-RG --parameters main.basic.example.bicepparam
```

The parameter file reads the database password with `readEnvironmentVariable()`, because a
password passed as `--parameters` is visible in the process list. `deploy.sh` fills that
variable from the first of three places that has it: the environment, `pg_admin_password`
in `ansible/inventory/group_vars/all/99-vault.yml`, or a prompt.

A password typed at the prompt is written to the vault file **before** the deployment runs,
not after it succeeds. The Flexible Server admin password cannot be read back off the
server and resetting it restarts the server, so a deployment that fails at the database -
which is twenty minutes in - must not take the only copy of it with it. After a successful
deployment it also goes into the Key Vault, when there is one.

## Resource names

`<org>-<env>-<project>-<region code>-<resource type>`. `namePrefix` holds everything but
the type, and each resource appends its own; where there are several, the index comes last.

```
ORG-DEV-TAK-CC-VM          the TAK host            ORG-DEV-TAK-CC-NIC-1    its NIC
ORG-DEV-TAK-CC-PG          Flexible Server         ORG-DEV-TAK-CC-PG-PE    its endpoint
ORG-DEV-TAK-CC-HOSTS-NSG   on the host subnet      ORG-DEV-TAK-CC-HOSTS-RT its route table
ORG-DEV-TAK-CC-VNET        created-network path    ORG-DEV-TAK-CC-PE-SNET  its PE subnet
```

`configure.sh` asks for the four parts separately rather than for one string, and derives
the region code from the region (`canadacentral` → `CC`). `namePrefix` is capped at 24
characters so every derived name stays inside its service's limit; the tightest is
Flexible Server at 63 characters, which also requires lowercase, so that one name is
lowercased for you.

**Two names cannot follow the convention.** The storage account and the key vault must be
globally unique across all of Azure, so they are built from `uniqueString()` —
`st<hash>takcerts` and `kv-<hash>`. The deployment outputs the vault name; `deploy.sh`
prints it.

## What you must supply

| Parameter | What it is |
|---|---|
| `clientSourcePrefix` | The private range TAK devices arrive from, over ExpressRoute, site-to-site VPN or a private cellular APN. **Not an internet range** — there is no public ingress. |
| `mgmtSourcePrefix` | Where SSH (22) and the infra-TAK console (5001) may be reached from. |
| `adminPublicKey` | SSH public key for the admin user. Password auth is disabled. |
| `pgAdminPassword` | PostgreSQL administrator password. Key Vault, not inline. |
| `enableKeyVault` | A Key Vault for the database password, console password and PKI keypair, behind a private endpoint. **`false` on the basic build** — nothing reads it there, and the database password is already in `99-vault.yml`. Forced on by `enableCoordinator`. |
| `enableBlobEndpoint` | A second private endpoint on the certificate storage account, for CA backups as blobs. **`false`** — nothing in this repo writes to it. The `takcerts` file share is unaffected and always created. |
| `enableClusterKey` | Provision a Key Vault and distribute a host-to-host SSH key so any host can bootstrap the cluster from `./start.sh`. Default `false`. |
| `clusterSshPublicKey` | Public half, added to `/root/.ssh/authorized_keys` on all three hosts. Required when `enableClusterKey` is true. |
| `clusterSshPrivateKey` | Private half, stored as the Key Vault secret `tak-cluster-ssh-key`. Fetched at boot by each host’s managed identity; never written to `customData`. |
| `privateZoneName` | Private DNS zone for the TAK name. **your enterprise DNS needs a conditional forwarder for it**, or devices cannot resolve the service. |

## Decisions baked in

**L4 only.** Rules on 8089, 8443, 8446 and 443 go through an internal Standard Load
Balancer in TCP mode. No Application Gateway and no L7 anywhere — CoT is raw mutual TLS
and the client certificate has to reach TAK intact.

**The health probe hits `tak-coherence` on 8080, not 8089.** A host whose TAK is
listening but which has fallen out of the Ignite grid must probe *unhealthy*. Probing
8089 would leave a partitioned host serving clients a partial picture with nothing
reporting an error. The probe is the safety mechanism; do not simplify it.

**Idle timeout is 30 minutes with TCP reset enabled.** The 4-minute default silently
drops quiet CoT sessions.

**Backends cannot reach the load balancer frontend.** Azure does not support that
hairpin. HAProxy, `tak-coherence` and anything else host-side must address containers
directly over the overlay, never the VIP.

**Only UDP 4789 passes between hosts in the VNet.** Ignite discovery (47500–47599),
Ignite communication (47100–47199) and NATS (4222) all ride *inside* the overlay and are
never exposed.

**Static private IPs on the hosts**, so the VXLAN peer list in cloud-init is
deterministic. The firewall's private address is likewise assumed to be the first usable
address in `AzureFirewallSubnet` — which is how Azure assigns it, and which is what lets
the route table exist without a dependency cycle. Change `firewallSubnetPrefix` and
`firewallPrivateIp` together.

**PostGIS is allowlisted** via the `azure.extensions` server parameter. Flexible Server
refuses `CREATE EXTENSION` otherwise.

**Premium SSD v2 with provisioned throughput, no host caching** (v2 does not support it).
`Standard_D8s_v5` caps disk throughput near 290 MB/s against infra-TAK's 400+ MB/s "good"
bar; `D16s_v5` reaches 600. With the database external the local disk mostly carries logs,
so D8s_v5 is a conscious trade rather than a default.

**Trusted Launch** with secure boot and vTPM on all three hosts.

## Egress

A VM with no public IP behind an internal-only Standard Load Balancer has **no default
outbound access at all**. infra-TAK installs and updates by pulling from GitHub, Docker
Hub and the distro repositories. Pick one:

| `egressMode` | Behaviour |
|---|---|
| `none` *(default)* | No egress resource. Assumes a default route arrives from an ExpressRoute or VPN gateway. |
| `onprem` | Forces `0.0.0.0/0` to `onPremEgressNextHopIp`, or to the VNet gateway if that is empty. **No Azure public address anywhere.** |
| `natGateway` | Outbound-only NAT gateway. The public address is on the gateway, never on a VM. |
| `firewall` | Azure Firewall with an FQDN allowlist. **Recommended** once an egress policy is agreed — updates keep working and infosec gets an audit trail. |

## What this template deliberately does not do

1. **Install infra-TAK.** `start.sh` is interactive; run it per host after the VMs are up.
2. **Issue certificates.** The TAK CA, the server keypair, and the enterprise PKI
   certificate (used for both the console and 8446) are all outside this template.
3. **Build the cluster topology** — the Compose files for config / messaging / api /
   plugins / NATS, the Ignite and NATS TLS material, HAProxy, and `tak-coherence`.
4. **Create ExpressRoute or VPN connectivity**, or the enterprise DNS conditional forwarder.
5. **Replace Guard Dog's certificate monitoring.** It watches `takserver-le.jks` and the
   Let's Encrypt renewal path, which does not apply here. The enterprise PKI certificate needs its
   own expiry alerting.

## After deployment

1. Confirm the overlay: `systemctl status tak-overlay` and `bridge fdb show dev vxlan-tak`
   on each host. The peer list should name the other two.
2. Mount the certificate share at `/opt/tak/certs/files` on all three hosts
   (`certShareSmbPath` output; credentials in `/etc/smbcredentials`, mode 700).
3. Install infra-TAK per host, in `external_db` mode against the `postgresFqdn` output.
4. Nominate one host as **cert primary** — all `makeCert`, `keytool`, `UserManager` and CA
   rotation happen there only.
5. Run Phase 0 test T2 before anything else: two TAK containers across the overlay forming
   a single Ignite grid. It decides whether the rest of the design exists.

## Private Link ingress

`enablePrivateLink = true` (the default) puts a **Private Link Service** in front of the
internal load balancer. The consumer then creates a **private endpoint** against the alias this
template outputs:

```bash
az deployment group show -g <rg> -n main --query properties.outputs.privateLinkServiceAlias.value
```

The two networks are never peered and never routed to each other. Every consumer
connection is approved explicitly on the TAK side unless its subscription is listed in
`plsAutoApprovalSubscriptionIds`.

It stays **L4**. TLS runs end to end to TAK, so client certificates on 8443 and 8446 are
validated by TAK itself. This is why the ingress is a Private Link Service over a Standard
load balancer and not an Application Gateway or an App Service — both terminate TLS and
forward the certificate as a header, which TAK does not read. App Service additionally
cannot listen on 8089 at all.

**The trade, accepted deliberately.** PLS source-NATs. TAK sees an address from
`<prefix>-PLS-SNET`, not the device's own address, so network-level attribution in TAK's connection
logs is lost. Azure's remedy is TCP Proxy protocol v2, which prepends a PROXY header that
TAK cannot parse — `enableProxyProtocol` is therefore hard-coded `false`. Device and user
identity are unaffected: they come from the client certificate and the CoT UID.

**DNS is two-sided.** The private zone in this template points `tak-dev.example.com` at the
load balancer frontend, which is what the hosts themselves resolve. The consumer side needs its
own record pointing at the private endpoint's address, and it must resolve to the **same
name**, because that name is in the certificate.

## The coordinator

`enableCoordinator = true` (the default) adds a fourth VM, `<prefix>-COORD-VM`, and changes
the trust model of the whole deployment.

**What it gets.** Its own subnet (`<prefix>-COORD-SNET`) and NSG. Inbound: SSH, the infra-TAK
console (5001) and Nuthatch (7780) from `mgmtSourcePrefix`, and checkd-agent's connections
(4730) from the hosts subnet. No client-facing ports, not in the load balancer's backend
pool, no TAK (infra-TAK's installer adds Docker; nothing runs in it). `Standard_D2s_v5`.

**It is the cluster's management VM.** `configure.sh` always builds it for a cluster, and
`inventory-from-outputs.sh` lists it in the inventory's `management` group; Ansible refuses
`cluster_mode` without one. `cluster-ops.yml` puts the infra-TAK console with its Cluster
operations page and the operations runner on it, and `site.yml` (the monitoring role) Nuthatch,
which checks the hosts from here (ping and 8089/8443/8446, host NSG rules
`allow-coordinator-checks` and `allow-coordinator-ping`) and takes the rest from checkd-agent
on each host. Application monitoring on Azure is Application Insights, not Grafana: there is
no observability VM and no OpenTelemetry Collector on Azure builds (`observability_enabled`). See
`docs/cluster-ops-design.md`, "The management VM".

**What it holds.** A system-assigned identity with **Key Vault Secrets User** on the vault,
and it is the only principal with that role. At boot `tak-cluster-key.service` fetches
`tak-cluster-ssh-key` to `/root/.ssh/id_ed25519_takcluster`.

**What the TAK hosts get.** The *public* half only, appended to the admin user's
`authorized_keys` — not root's. Ansible escalates with sudo, so there is no direct root
SSH anywhere. The hosts hold no credential for each other, so compromising one yields
nothing with which to reach the other two. Host NSG rule `allow-coordinator-ssh` permits
22 from the coordinator subnet; the `allow-mgmt` rule stays for human break-glass.

Generate the pair out of band and keep neither half locally:

```bash
ssh-keygen -t ed25519 -N '' -C tak-cluster -f ./tak-cluster
az keyvault secret set --vault-name <vault> --name tak-cluster-ssh-key --file ./tak-cluster
# pass ./tak-cluster.pub as clusterSshPublicKey, then shred both local files
```

The cluster control plane — coordinator bootstrap, `tak-heal`, chaos testing and its own
Ansible tree — is **not in this repository.** It was written, then set aside with the rest
of the high-availability work; [docs/backlog.md](../../docs/backlog.md) records where it
stands. What it did: install infra-TAK on the three hosts over SSH using the stock
installer, with no patch to `start.sh` and no fork to maintain.

**Setting `enableCoordinator = false`** skips the VM, the Key Vault and the coordinator
subnet, and leaves `allow-coordinator-ssh` sourced from `mgmtSourcePrefix`. Use it only
when you are driving the hosts from an existing Ansible control node that can reach the
VNet. You then have no restart-on-heal executor, which matters: a segmented Ignite node
will not rejoin without a container restart, and something has to perform it.

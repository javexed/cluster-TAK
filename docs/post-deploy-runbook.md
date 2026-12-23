# Deploying basic infra-TAK on top of the Bicep infrastructure

**Last updated:** 2026-11-25
**Status:** live. Reissue the file in place.
**Covers:** everything between `az deployment group create` finishing and a working
single-host TAK Server on the managed database.

Verified against infra-TAK **v10.3.5-alpha** and the `takserver-docker-5.6-RELEASE-22` bundle;
re-pull and re-pin before you run it.

---

> **No automation layer this time.** The earlier cluster runbook was the manual reference behind
> `tak-cluster-control`'s `bootstrap.sh`. There is no coordinator in the basic build and nothing
> to orchestrate across hosts — you log into one box and work through the console, which is what
> infra-TAK is designed for. The stages below *are* the procedure, not a description of one.

## The short version

1. Verify the disk and the name resolution Bicep left you. Run the throughput test **before**
   anything is installed.
2. `git clone` + `sudo ./start.sh`. One password prompt.
3. Put the enterprise certificate on the console, lock 5001, snapshot.
4. External database: fill host → save → **Provision** → **Test Connection**.
5. Upload the `.deb` and deploy TAK Server — **native**, not container.
6. Authentik, LDAP, Entra federation.
7. Guard Dog, Cyber Controls Hardened, retention, audit shipping, backups.
8. Enrolment: 8446, the MDM trust anchor, device packages.

Stages 1–7 are ordinary infra-TAK. Nothing in this runbook is a deviation except the
certificate mode and the absence of a public IP.

---

## Stage 0 — before you SSH anywhere

| Needed | Why |
|---|---|
| `takserver_*.deb` **5.8** from tak.gov | The native path. Upload the **GPG key** and **policy file** alongside it or package verification is skipped. |
| enterprise PKI certificate + key for the service FQDN | There is no Let's Encrypt path here. The same certificate serves the console **and** 8446. |
| PostgreSQL admin credentials | From Key Vault, the ones the deployment used. |
| Enterprise DNS conditional forwarder for the private zone | Without it nothing resolves the service name. |
| Working egress | `egressMode = 'onprem'`. Nothing installs without it, and under forced tunnelling that means your egress firewalls must already allow github.com, Docker Hub, ghcr.io, download.docker.com and the Ubuntu archives. |
| The VNet peering that makes the route work | A 0.0.0.0/0 route to `VirtualNetworkGateway` needs that gateway reachable from this VNet — normally a peering to the hub with `allowGatewayTransit` there and `useRemoteGateways` here. **Not created by this template.** |
| SSH from `mgmtSourcePrefix` | There are no public IPs; you arrive over ExpressRoute or VPN. |
| Enterprise root CA on devices | Devices must already trust it (pushed by MDM, for example): that is what makes a private-CA certificate on 8446 work. Confirm it before Stage 8. |

### Bicep parameters for the basic build

```bicep
param hostPrivateIps   = [ '192.168.1.70' ]   // one host
param zones            = [ '1' ]
param enableCoordinator    = false          // no control plane to run Ansible from
param enableServicesHost   = false          // Authentik and friends live on the TAK box
param enableAuthentikDb    = false          // Authentik keeps its own container Postgres
param postgresVersion      = '18'           // TAK 5.8 requires PostgreSQL 18
param clusterMode          = false          // selects the basic cloud-init, no overlay
param enablePrivateLink    = true           // unchanged
param enableAppInsights    = false          // unchanged
```

`clusterMode = false` selects `cloud-init/tak-host-basic.yaml`, which keeps the data-disk mount,
`cifs-utils` and `jq` and drops the overlay entirely. With a one-element `hostPrivateIps` the
overlay would otherwise come up with no peers: harmless, but a service that can fail and alarm
for no reason.

**The internal load balancer is still built, and that is deliberate.** A Private Link Service can
only be created over a Standard Load Balancer frontend, so with PLS ingress the LB stays and the
single host sits in a one-member backend pool. What does go away is the per-host HAProxy inside
the VM, which existed for invisible rolling upgrades across three hosts.

---

## Stage 1 — verify what Bicep left you

Before installing anything.

```bash
# The data disk is carrying /var/lib/docker, not the 128 GB OS disk
findmnt /var/lib/docker

# Throughput — infra-TAK's own bar is 400+ MB/s good, under 200 "poor"
sudo dd if=/dev/zero of=/var/lib/docker/.ddtest bs=1M count=4096 oflag=direct status=progress
sudo rm -f /var/lib/docker/.ddtest

# The service name resolves inside the VNet, to this host
dig +short tak-dev.example.com

# Egress works - and under forced tunnelling this is testing the on-prem perimeter, not Azure
curl -sI https://github.com | head -1
curl -sI https://registry-1.docker.io/v2/ | head -1
curl -sI https://download.docker.com | head -1

# The default route actually points where you think it does
ip route get 1.1.1.1

# Docker has NOT taken 172.17.0.0/12 - cloud-init seeds default-address-pools before
# Docker installs, and a bridge that already exists will not move when daemon.json changes
cat /etc/docker/daemon.json
docker network ls -q | xargs -r docker network inspect -f '{{.Name}} {{range .IPAM.Config}}{{.Subnet}}{{end}}'

# The database is reachable and on the version you expect
psql "host=<postgresFqdn> user=<pgadmin> dbname=postgres sslmode=require" -c 'select version();'
```

**If `dd` lands under 200 MB/s, fix it here.** This is the most common cause of a deployment
that works but behaves badly, and it is close to undiagnosable once TAK is on top of it. The VM
size caps throughput before the disk does: D8s_v5 ≈ 290 MB/s, D16s_v5 ≈ 600.

---

## Stage 2 — install infra-TAK

```bash
sudo apt-get update -qq && sudo apt-get install -y git
git clone https://github.com/takwerx/infra-TAK.git
cd infra-TAK
git checkout <pinned-tag>
sudo ./start.sh
```

`start.sh` detects OS, package manager and architecture, installs dependencies including Docker,
and asks for **one** thing: the console admin password. The console comes up on
`https://<host-private-ip>:5001` with a self-signed certificate.

**Expect ~10 seconds of dead air part-way through.** `detect_server_ip()` is public-preferring —
Azure IMDS, then AWS IMDS, then `api.ipify.org` and `ifconfig.me` — and with no public IP the
IMDS field is blank and the two lookups time out or are blocked. It then falls back to
`hostname -I | awk '{print $1}'`.

**Check what it landed on before going further.** That value becomes `server_ip` in
`.config/settings.json` *and* the CN of the self-signed console certificate. On a single-NIC host
it will be the private NIC address, which is right — but `start.sh` installs Docker, so confirm
it did not pick up a bridge address:

```bash
sudo jq -r .server_ip /root/infra-TAK/.config/settings.json   # or wherever the clone lives
hostname -I
```

If it is wrong, fix `server_ip` in the console and regenerate the console certificate. Recoverable,
just confusing. *(The sharper version of this trap — `br-tak`'s gateway becoming `server_ip` —
belonged to the cluster build and does not apply here.)*

Unattended installs are possible by pre-seeding `.config/auth.json` (werkzeug `pbkdf2:sha256`)
**and** `.config/settings.json` together — `first_time_setup` writes both, and seeding one alone
leaves the console without settings. **Don't.** For one host it saves nothing and couples us to a
schema that moved 43 releases in six weeks. If the estate ever grows, the answer is an Azure
Compute Gallery image built from a known-good host, not schema pre-seeding.

---

## Stage 3 — console certificate, lockdown, snapshot

1. Console → settings → **`ssl_mode: custom`**, upload the enterprise PKI certificate and key
   (`_custom_cert_paths()`). Caddy's ACME is HTTP and TLS-ALPN only — there is no DNS-01 option
   anywhere in `app.py`, so Let's Encrypt cannot work behind a private endpoint.
2. Confirm 5001 is reachable only from the admin ranges in the NSG.
3. **Snapshot the VM.** Everything from here is harder to unwind.
4. Note the pinned infra-TAK tag somewhere durable. The console will offer updates; take them
   deliberately, after a snapshot, having read the release notes.

**Exit criterion:** console on the real FQDN over HTTPS with the organisation certificate, no browser warning.

---

## Stage 4 — the managed database

Console → **TAK Server → Deployment mode → External database.** The sequence is strict and the
console enforces it:

1. **Fill in the host** — the `postgresFqdn` output — and **save the config**.
2. **Provision Database.** Connects as the Postgres admin, creates `martiuser`, grants
   `azure_pg_admin`, stores the generated password.
3. **Test Connection.** Reports *Azure extensions allow-listed* among other checks.
4. Only then deploy.

Skip ahead and you get, verbatim: *"Provision Database (step 2) has not been completed — no
martiuser password stored."*

**The `azure.extensions` parameter is not optional.** SchemaManager opens its schema build with:

```sql
DROP EXTENSION IF EXISTS fuzzystrmatch CASCADE;
DROP EXTENSION IF EXISTS postgis_topology CASCADE;
```

On RDS those are no-ops. On Azure, a `DROP EXTENSION IF EXISTS` that merely *names* a
non-allow-listed extension is refused, SchemaManager dies with `exit 2`, and the database ends up
with **no schema at all**. Our Bicep sets the full list
(`FUZZYSTRMATCH,POSTGIS,POSTGIS_TOPOLOGY,ADDRESS_STANDARDIZER,PGCRYPTO`); Provision refuses with
the exact missing names if anything changed it.

**Confirm the server is on PostgreSQL 18** and that PostGIS is enabled and current for that
engine version before you deploy. The console refuses a 5.8 install against 15 by design,
precisely so you cannot get halfway.

---

## Stage 5 — deploy TAK Server (native)

Upload the package: console upload, or scp to the host and register it with
`/api/upload/takserver/existing`. Upload the `.deb` **with** the GPG key and the policy file —
the endpoint reports `has_verification: true` only when both are present.

> Case matters less than it used to but check anyway: mixed-case names from tak.gov
> (`TAKSERVER-...​.ZIP`) used to upload and then be invisible to every downstream `.deb`/`.zip`
> classifier. Fixed in the current release by normalising the extension on upload.

Then deploy. **Native is the amd64 default, so the safe move is to pass it explicitly rather
than rely on inference** — the deploy route auto-corrects an un-pinned `native` to `container`
if it finds only a `takserver-docker-*.zip` in the upload directory.

```bash
curl -sk -c cookies.txt -X POST https://192.168.1.70:5001/login \
     -d "password=$CONSOLE_PASS"

curl -sk -b cookies.txt -X POST https://192.168.1.70:5001/api/deploy/takserver \
  -H 'Content-Type: application/json' -d '{
    "deployment_mode": "external_db",
    "install_method": "native",
    "cert_country": "CA", "cert_state": "ON", "cert_city": "City",
    "cert_org": "ORG", "cert_ou": "TAK",
    "root_ca_name": "ORG-TAK-ROOT-CA-01",
    "intermediate_ca_name": "ORG-TAK-INT-CA-01",
    "server_cert_signer": "intermediate"
  }'

curl -sk -b cookies.txt https://192.168.1.70:5001/api/deploy/log
```

**Certificate subject fields are mandatory and are not persisted.** `makeRootCa.sh` exits 255
without `cert_country`, `cert_state`, `cert_city`, `cert_org` and `cert_ou`, and they reset to
blank after a Remove — so a redeploy needs them typed again. The console refuses up front with
the missing names rather than failing mid-cert-gen.

The deploy generates the root CA, the intermediate CA and the server certificate, writes
CoreConfig, and creates `webadmin`. **Record the root CA fingerprint and back
`/opt/tak/certs/files` up off the box** — that directory is what a future second host would read,
and the console's own TAK deploy path deletes it unconditionally on redeploy.

Then: back up the CA share to the Azure Files share provisioned for it, even though nothing reads
it today.

### Verify the schema — do not trust the deploy log

**This is the sharp edge of 5.8 on a managed database.** 5.8 moved `CREATE EXTENSION` out of its
migrations into `setup.sql`, which only runs on a local install. On a managed database
SchemaManager dies at migration V7 with *"function addgeometrycolumn does not exist"* — **and the
deploy still prints DEPLOYMENT COMPLETE** (observed on RDS PG18, 2026-09-04). `upgrade-db.sh`
has the same shape: exit 0, success message, failed migration.

```bash
psql "host=<postgresFqdn> user=martiuser dbname=cot sslmode=require" <<'SQL'
select count(*) from information_schema.tables where table_schema = 'public';
select * from schema_version order by installed_rank desc limit 5;
select postgis_full_version();
SQL
```

Expect a few hundred tables, a complete migration history with no failed entry, and a PostGIS
version. A near-empty schema with a cheerful deploy log is the documented failure.

**Also know this, for upgrade time:** in `external_db` mode **nothing re-runs SchemaManager on a
TAK restart.** The console runs it once at deploy and again only in the explicit 5.8 migrate
flow — unlike our current stack, where `tak-db-init` checks on every start.

**Exit criterion:** schema verified as above; 8089, 8443 and 8446 listening; a test device
connects on 8089 and appears on the map.

**ufw:** on Ubuntu `start.sh` only opens 5001 — **the TAK Server deploy is what enables ufw.**
Verify your SSH path and 5001 survived it before you log out.

---

## Stage 6 — identity

1. Deploy **Authentik** and **TAK Portal** from the console. Both stay on this box; Authentik
   keeps its own container Postgres (the shared-Flexible-Server arrangement was a cluster
   deviation and is gone).
2. Console → **Connect TAK Server to LDAP**. One click; the outpost sits on loopback.
3. Configure **Entra as a federated OIDC source inside Authentik**. This is standard Authentik
   work that we own — infra-TAK does not automate it. Their Entra integration is **SCIM
   provisioning, not SSO**: it pushes users in, it does not authenticate them.
4. Verify an enterprise account signs in end to end.
5. **Run "Update Config & Reconnect" and verify it again.** That action rewrites Authentik
   blueprints and is the most likely thing to silently undo step 3. Find out now, on purpose.

---

## Stage 7 — Guard Dog, hardening, retention, backups

**Guard Dog, as shipped.** Nine monitors, restart-loop discipline, boot sequencer. In the basic
build its Process monitor's expectation of five Java processes on the host is simply correct —
that was only a problem in the cluster topology.

**On a cluster, the delivery canary.** `site.yml` gives each member a client certificate of its
own (`cluster-guarddog-canary.yml`; `guarddog_canary`, on by default): `takguard-canary-<host>`,
in the TAK group `takguard-canary`, written to `/etc/tak-cluster-guard/canary/` (root only). The
TAK cluster guard (`roles/tak_cluster_guard`, docs/cluster-guard.md) finds it and starts
`tak-cluster-guard-canary.service`, which sends CoT through the member's own 8089 every 20 s. A
member that is up and delivers nothing answers 503 at `/health` after two misses and is restarted
in order after 3 minutes; the other members' canaries missing raise an alert only. Check it at
`http://<member>:8098/cluster`:
`"delivery": "ok"`, a `canary_seq` that climbs, and `delivery_peers_seen` equal to
`delivery_peers`. No user should be in the `takguard-canary` group.

**Its certificate monitoring does cover the custom certificate** —
`_caddy_letsencrypt_days_left()` branches on `ssl_mode == 'custom'` and reads the expiry out of
the uploaded PEM, so the page countdown and Guard Dog's expiry alerting both keep working
(v0.9.51 onward). One upload, one date, covering the console and 8446 alike.

**What it cannot do is renew it.** There is no ACME in custom mode, so renewal is a manual
re-upload. Confirm the Guard Dog alert actually fires in this stage — set the threshold where
your certificate-issuing process can realistically respond — and put the re-upload in the
operations calendar rather than relying on someone noticing the countdown.

**Cyber Controls → Hardened.** Per-user JSONL audit log (`ts, user, ip, event, detail`, 5 MB
rotation), enforced MFA, console off the public internet, 30-minute idle logout. Then off-box
syslog/CEF shipping to the WORM storage account with the 365-day retention floor.

**Retention.** Set the TAK Server retention policy per class, then Guard Dog → **Diagnose** and
**Run Retention Now** to prove it actually deletes. The console warns on every page while no
policy is set, and Guard Dog alerts if retention silently stops. If the server this replaces ran with
retention **off**, these will be the first deletions it has ever made — confirm the periods with
whoever owns your records policy before you turn it on.

**Backups.** Scheduled full-stack snapshots with database dumps, plus Azure Backup on the VM,
plus the Flexible Server's own PITR. Then **perform a restore.** With no HA, restore-from-snapshot
*is* the recovery plan, and a snapshot you have never restored from is not a backup.

---

## Stage 8 — enrolment

1. 8446 serves the **enterprise PKI certificate** — the same one as the console.
2. Devices validate it against their **system** trust store, so the enterprise root CA has to be
   installed on them (by MDM, for example) — that is what makes a private-CA certificate on 8446
   work. infra-TAK's own documentation warns that without that anchor, phones refuse QR enrolment
   and CloudTAK refuses to log in, so confirm it before enrolling anyone.
3. ATAK and TAK Aware: QR from TAK Portal.
4. **iTAK: file upload, not QR.** Its in-app scanner decodes only the 4-field quick-connect CSV
   (`desc,host,port,protocol`). Camera scan → download → Settings → Network → Servers → + →
   Upload Server Package. Upstream's CA-rotation copy claims otherwise; it is wrong, and saying
   so is a field report that needs no CLA.

---

## Order of operations, condensed

```
  Bicep deployment (basic parameter set)
        │
        ├─ verify:   /var/lib/docker on the data disk · dd ≥ 200 MB/s · DNS · egress · pg version
        │
        ├─ install:  git clone + git checkout <pin> + sudo ./start.sh
        │            └─ check server_ip, then custom TLS, lock 5001, SNAPSHOT
        │
        ├─ database: fill host → save → Provision → Test Connection
        │
        ├─ deploy:   upload .deb + gpg + policy → deploy install_method=native
        │            └─ record CA fingerprint · back up /opt/tak/certs/files · check ufw
        │
        ├─ identity: Authentik · TAK Portal · Connect LDAP · Entra OIDC source
        │            └─ Update Config & Reconnect, then verify sign-in AGAIN
        │
        ├─ verify:   THE SCHEMA — the 5.8 managed-DB failure reports success
        │
        ├─ harden:   Guard Dog · Cyber Controls Hardened · audit shipping · retention
        │            └─ confirm the cert expiry alert fires; renewal is manual
        │
        ├─ backups:  scheduled snapshots + Azure Backup + PITR → PERFORM A RESTORE
        │
        └─ enrol:    MDM root CA anchor → 8446 → ATAK/TAKAware QR · iTAK file upload
```

---

## What is deliberately not in here

The cluster conversion — Docker overlay network, split role containers, `TAKIgniteConfig.xml`
per node, NATS, HAProxy, `tak-coherence` — was stage 6 of the earlier cluster runbook and is now
dormant. It lives in the archived `tak-cluster-control` repo, tagged against infra-TAK
v10.3.5-alpha and TAK 5.6-RELEASE-22, and **it will need re-verifying rather than resuming**: the
upstream surface it reaches into moved from 393 to 519 `docker` argv sites in six weeks.

**Since 2026-12, on Proxmox:** a native cluster (no Docker: TAK's packages, an Ignite server
and NATS on each member) is built by `site.yml` stage 6, `roles/tak_cluster` and `roles/tak_lb`;
see `iac/proxmox/README.md`, "The TAK cluster, and adding or removing a member".

Nothing in this runbook forecloses it. The database is already external, the certificate
authority is already backed up to the share the other hosts would read, the subnets are already
sized for three hosts in three zones, and the service FQDN already points at a name rather than
an address.

---

*Prepared 2026-11-25. infra-TAK behaviour read from the v10.3.5-alpha clone
(`app.py`, `start.sh`, `docs/MANAGED-DB-UPGRADE-FOR-TAK-5.8.md`, `docs/GUARDDOG.md`); TAK
internals from the `takserver-docker-5.6-RELEASE-22` bundle.*

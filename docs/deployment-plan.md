# infra-TAK on Azure — deployment plan (basic build)

**Last updated:** 2026-11-25
**Status:** live. Reissue the file in place.
**Target:** one VM, stock infra-TAK, TAK Server on the managed Flexible Server,
~20 devices today → ~200 expected.
**Decisions this reflects (2026-11-25):** stay close to the basic infra-TAK
deployment · **HA deferred, not cancelled** · **PostgreSQL 18, therefore TAK Server 5.8** ·
console and 8446 on an enterprise PKI certificate, no Let's Encrypt patching · the T1/T2
Ignite-over-overlay lab test goes ahead.

---

## 0. What changed, in one paragraph

The three-host active-active cluster is on the shelf. This plan builds the thing infra-TAK
is actually designed to be — one box, console-managed, Guard Dog running, update buttons
usable — on the Azure platform we already have in Bicep, with the no-public-IP and
Private Link Service constraints intact. The cluster work is archived rather than deleted,
and §5 below lists the handful of decisions that keep that door open at no extra cost today.

The single deviation that *stops* being a deviation, and the single new decision it forces,
are both about the database. Read §1.

---

## 1. The one real decision: install method, and therefore the database

infra-TAK's **container** deploy is single-server only. Its own docstring says so — *"Two-server
/ external DB and Authentik/LDAP auto-wiring are NOT done here"* — and
`_deploy_takserver_container()` unconditionally builds and starts a local `takserver_db`
container. There is no external-database branch in that path. External managed Postgres lives in
the **native** (`.deb`) path, which is also infra-TAK's default on amd64:
`_tak_install_method()` returns `'container' if arm64 else 'native'`.

So "basic" and "Azure Flexible Server" together mean **the native install**. The container mode
the cluster design was built on comes out.

| | Native + Flexible Server **(recommended)** | Container + local DB container |
|---|---|---|
| Upstream support | Supported, and the amd64 default | Supported, but strands the Flexible Server |
| Database location | Final — the cluster needs it there too | On the VM; moving it later is a dump/restore of all CoT, missions, chat and Enterprise Sync, into the `azure.extensions` trap |
| Backup / PITR | Azure-managed, independent of the VM | Inside a Docker volume, VM-coupled |
| Cost of the later HA move | Rebuild the TAK install on new hosts, carry the CA — ~half a day plus a cutover window | The above, **plus** a database migration |

Move the cheap thing later. Go native.

---

## 2. What the build is — and what it is not

| | Basic build (this plan) | Cluster design (dormant) |
|---|---|---|
| TAK hosts | 1 | 3, one per AZ |
| TAK install | native `.deb`, one `/opt/tak` | container, split role containers, pinned bundle symlink |
| Database | Azure Flexible Server, `external_db` mode | same server, shared across three nodes |
| Cluster mode | **off** | on, Kubernetes off, Ignite multicast on |
| Networking | VNet NIC | VXLAN overlay, MTU 1450, `nolearning` |
| Load balancing | internal Standard LB, **one-member backend pool** — a Private Link Service can only be created over a Standard LB frontend, so it stays | internal Standard LB → per-host HAProxy |
| Partition detection | n/a | `tak-coherence` + `tak-heal` |
| Services (Authentik, TAK Portal, CloudTAK, MediaMTX) | **on the same box**, as shipped | own services host |
| Authentik database | its own container, as shipped | Flexible Server via pgbouncer |
| LDAP outpost | loopback, as shipped | `ldaps:636` to the services host |
| Guard Dog | **on**, as shipped | off on TAK hosts |
| Retention / VACUUM | console-owned | one nominated owner, manually enforced |
| Updates | the console's own buttons | Ansible across four hosts, then `verify.yml` |
| Ingress | Private Link Service, no public IP | unchanged |
| Console / 8446 TLS | enterprise PKI, `ssl_mode custom` | unchanged |
| Coordinator VM | **not built** | control plane, owns the only SSH key |

Everything in the right-hand column that we wrote — `tak-cluster-control`, `tak-heal`,
`chaos.yml`, the cluster Ansible roles — is archived against infra-TAK **v10.3.5-alpha** and
TAK **5.6-RELEASE-22**, not deleted. See §5 for what that archive is worth over time.

---

## 3. Phase 0 — what is decided, and what is left

**Decided 2026-11-25:**

- **PostgreSQL 18, therefore TAK Server 5.8.** `postgresVersion = '18'` and the 5.8 `.deb`.
  Chosen over 5.6 + PG 16 to avoid a managed major-version upgrade later — that is a scheduled
  outage: ~3 minutes of validation then ~4–5 minutes unavailable on a small database (their
  measured figure), plus the install, and Azure's upgrade dialog defaults to *Validate only*.
  **See the 5.8 schema hazard below — it is the one thing this choice brings with it.**
- **TLS: an enterprise PKI certificate in `ssl_mode custom`.** No Let's Encrypt, no patching
  of their Caddy. One upload covers the console and 8446 (converted to `takserver-le.jks` and
  wired into CoreConfig), and the expiry countdown and Guard Dog alerting both read the uploaded
  PEM in custom mode, so the certificate is monitored. Renewal is a manual re-upload. A publicly
  trusted certificate through the same mechanism remains available if third-party devices ever need
  to trust it.
- **T1/T2 lab test goes ahead** — see §5.

**Closed earlier:** the MDM trust anchor (earlier — **the enterprise root CA is already installed on
the devices**, which is why T7 was dropped; server-side the certificate is simply uploaded, and
device-side trust is already in place) · OS (Ubuntu 24.04 is supported upstream, with an in-place
22.04 → 24.04 path) · public IP (no — PLS ingress) · region · the AGPL/CLA questions
(upstream contribution only, not the deploy).

**Still outstanding — neither blocks the start of the build:**

| # | Decision | Owner | Recommendation |
|---|---|---|---|
| **0.2** | **Module scope** — CloudTAK, MediaMTX / TAK Video Restreamer, Node-RED, Federation Hub, WebODM, ATLAS: in or out? | owner | Start with Authentik + TAK Portal only; add from the console's Marketplace once the core soaks. Drives VM size and ~12 NSG rules. |
| **0.4** | **Data retention periods per class** | records management | Needed for Phase 6 config, not for the build. TAK retention is currently **off entirely** on the existing TAK Server — nothing is ever deleted, so these will be the estate's first deletions. |
| **0.5** | ~~Egress model~~ — **decided 2026-11-25: forced tunnelling** (`egressMode = 'onprem'`), 0.0.0.0/0 out through the on-prem egress firewalls. No Azure public address anywhere. | — | **Closed.** Two things it depends on are now the open items: the route has to reach the gateway or appliance (peering to the hub, not to the firewalls), and the address space has to be clear of on-prem — including **Docker's own bridge pools**, which default to `172.17.0.0/12`. |

### The 5.8 schema hazard — the one thing to carry into every stage

TAK 5.8 moved `CREATE EXTENSION` out of its migrations into `setup.sql`, which only runs on a
local install. On a **managed** database SchemaManager then dies at migration V7 with
*"function addgeometrycolumn does not exist"* — **and the deploy still reports DEPLOYMENT
COMPLETE** (observed on RDS PG18, 2026-09-04). Their `upgrade-db.sh` likewise exits 0 printing
success when SchemaManager has failed.

Upstream's fix is to have the console pre-create POSTGIS and PGCRYPTO, which is exactly why the
`azure.extensions` allow-list is load-bearing. Two standing consequences:

1. **Verify the schema explicitly after any deploy or upgrade** — table count and
   `schema_version` — rather than trusting the deploy log.
2. In `external_db` mode **nothing re-runs SchemaManager on a TAK restart.** The console runs it
   once at deploy, and again only in the explicit 5.8 migrate flow. That is a regression against
   our current stack, where `tak-db-init` checks on every start. Survivable on one box; it
   matters at TAK upgrade time, so it belongs in the upgrade procedure rather than in someone's
   head.

---

## 4. Phases

### Phase 1 — Azure landing zone (≈0.5 day)

The existing Bicep with the basic parameter set (`clusterMode = false`): one host, no
coordinator, no services host, overlay stripped from cloud-init. **The internal load balancer
stays** — PLS requires a Standard LB frontend — with the single host in a one-member pool. Flexible Server, Azure Files cert share,
private DNS zone for `tak-dev.example.com` with the A record at the apex, Private Link Service,
NSG, Key Vault, WORM storage account for audit, Recovery Services Vault.

- `postgresVersion = '18'` — TAK 5.8 requires PostgreSQL 18, and the console refuses a 5.8
  install while it can see 15.
- `azure.extensions` = `FUZZYSTRMATCH,POSTGIS,POSTGIS_TOPOLOGY,ADDRESS_STANDARDIZER,PGCRYPTO`
  — already set, and not optional: SchemaManager opens its schema build by dropping
  `fuzzystrmatch` and `postgis_topology`, and Azure refuses a `DROP EXTENSION IF EXISTS` that
  merely *names* a non-allow-listed extension. Miss it and you get `exit 2` and **no schema at all**.
- **Exit criterion: `dd` write test clears 200 MB/s, ideally 400.** Run it before anything is
  installed. D8s_v5 caps at ~290 MB/s regardless of disk; D16s_v5 reaches 600.

### Phase 2 — base install and console (≈0.5 day)

`git clone` + `sudo ./start.sh`. One prompt: the console admin password. Then switch console
TLS to `ssl_mode custom` with the enterprise PKI certificate — Caddy's ACME is HTTP and
TLS-ALPN only, there is no DNS-01 path, so Let's Encrypt cannot work here. Lock 5001 to the
admin ranges. **Pin the infra-TAK version and snapshot the VM before going further.**

**Exit criterion:** console reachable over HTTPS on the real FQDN with the organisation certificate.

### Phase 3 — TAK Server on the managed database (≈1 day)

Upload the `.deb` (plus the GPG key and policy file so package verification passes), set
**External database** mode, then **Provision → Test Connection → deploy**, in that order —
the console refuses out of order and says so. Provision creates `martiuser` and grants
`azure_pg_admin`; Test Connection reports *Azure extensions allow-listed*.

**Exit criterion:** the schema verified directly against the database — table count,
`schema_version` history, `postgis_full_version()` — **not** the deploy log, which prints
DEPLOYMENT COMPLETE over a failed migration; then a test device connects on 8089 and appears on
the map.

### Phase 4 — identity (≈1 day)

Authentik and TAK Portal as shipped, on the same box, with the LDAP outpost on loopback and
the console's own one-click *Connect TAK Server to LDAP*. Then Entra as a **federated OIDC
source inside Authentik** — Authentik configuration we own, not something infra-TAK automates.

**Exit criterion:** an enterprise account signs in end to end, **and still does after an
"Update Config & Reconnect"**, which rewrites Authentik blueprints. This remains the thing most
likely to silently undo our work.

### Phase 5 — port what's ours (≈2 days)

Event links (shared QR), group management beyond TAK Portal, bulk user import, enterprise truststore
packaging. Everything else the old tooling does is covered by TAK Portal — **port the four gaps and
retire it.** Build them as console Marketplace modules (`modules/<key>.py` +
`templates/<key>.html`, contract in `docs/MODULE-DEVELOPMENT.md`) so they survive upstream
updates rather than being re-applied after each one.

Validate iTAK enrolment explicitly here. Their CA-rotation copy tells users "on mobile (ATAK,
iTAK, TAK Aware) scan a new QR code from TAK Portal"; per our own testing that fails for iTAK,
whose in-app scanner is a 4-field CSV parser. That is a reportable upstream defect needing no CLA.

### Phase 6 — hardening, audit and retention (≈1 day) — the infosec phase

Cyber Controls → **Hardened**: per-user JSONL audit log (`ts, user, ip, event, detail`, 46 call
sites, 5 MB rotation), enforced MFA, console off the public internet, 30-minute idle logout.
Then off-box syslog/CEF shipping to the WORM sink with the 365-day retention floor, the TAK
Server retention policy per decision 0.4, Guard Dog → Diagnose to prove retention actually
deletes, scheduled full-stack backups with DB dumps, Azure Backup on the VM, and the printable
readiness report.

This is where the basic build earns its keep: every gap we reported to infosec earlier is
closed by features we now simply switch on.

**Exit criterion:** an admin action appears in the audit log with the right Entra identity, in
Log Analytics, within the hour.

### Phase 7 — pilot and cutover (1–2 weeks elapsed)

Five devices across ATAK, iTAK and WinTAK in parallel with the existing TAK Server. Soak a week watching Guard
Dog, disk, retention. **Reboot test — confirm everything returns unattended; this has never been
run.** Then re-enrol the rest: at ~20 devices this is a non-event, and it is the reason to
migrate now rather than at 200. Decommission the existing TAK Server after an agreed overlap, keeping a database
archive for the retention period.

### Phase 8 — living with it

Alpha software on near-daily releases: pin a version, update deliberately, snapshot before
every console update, read the release notes — they are unusually detailed. Never auto-update a
life-safety system. Contribute back: the iTAK QR defect first as a field report, no CLA needed.

---

## 5. Keeping the HA door open

Cheap now, expensive later. None of these cost build time:

1. **Subnet layout** — keep the address space and subnets sized for three VMs across three AZs
   plus the delegated Postgres subnet. Resizing a subnet with resources in it is the genuinely
   nasty one.
2. **The FQDN** — `tak-dev.example.com`, zone named for the full FQDN, A record at the apex, pointing
   at the box today and at an internal LB frontend later. Clients never learn the difference.
   (A zone named `example.com` would hijack mail, SSO and www inside the VNet.)
3. **The CA** — one root CA, deliberate subject fields, backed up off the box. Free to get right
   now; at 200 devices it stops being free.
4. **The Azure Files cert share** — leave it provisioned behind its private endpoint even though
   the single box writes locally. It costs almost nothing and it is where hosts 2 and 3 read from.
5. **The database** — §1. The cluster requires a shared external database, and the schema
   SchemaManager builds is the same one the cluster uses.
6. **App Insights** — stays as built, default off. The Azure Monitor Agent and the private link
   scope survive; only the `tak-heal` KQL goes dormant.

**And one thing that is not free: ice melts.** The cluster design is pinned to a moving target —
their `docker` argv count went 393 → 519 and compose invocations 154 → 348 in six weeks. When HA
returns you will be **re-verifying that design, not resuming it**.

**Recommended two-day spend regardless:** Phase 0 tests **T1 and T2** — an Ignite grid forming
across the VXLAN overlay. Nobody has run TAK cluster mode outside Kubernetes; that test is the
pivot the whole HA option rests on, and it runs on two small lab VMs entirely independently of
this deployment. Skip it and HA is on the backburner as an *unproven* option rather than a
deferred one — and you find out which on the day you need it.

Deferred on 2026-11-25 with the rest of the HA work, and tracked as **multi-host testing**
in [backlog.md](backlog.md).

---

## 6. Deviations that survive the simplification

The register shrinks from 20 entries to five, all platform, none cluster:

| ID | Deviation | What puts it back |
|---|---|---|
| **D11** | No public IP; FQDN mode on `tak-dev.example.com` | `selfheal_ip.py`, every console start (`ExecStartPre`) |
| **P1** | Ingress is Private Link Service | PLS source-NATs — the NSG rule needs both the client prefix and the PLS range |
| **P2** | `azure.extensions` allow-list | Nothing re-asserts it, but nothing warns if it is wrong either |
| **P3** | Private DNS zone named for the full FQDN | — |
| **New** | Custom TLS instead of Let's Encrypt | Nothing re-asserts it. Expiry **is** monitored in custom mode (the countdown and Guard Dog alerting read the uploaded PEM), but **renewal is manual** — a re-upload, with no ACME to do it unattended |

`verify.yml --tags drift` reduces to these checks. The dormant cluster entries (D1–D10, D12,
D13, S1–S4) move to an appendix in the archived register.

---

## 7. Timeline

| Phase | Effort |
|---|---|
| 0 — Decisions | not blocking the start; 0.5 (egress) blocks updates, not the build |
| 1 — Azure landing zone | 0.5 day |
| 2 — Base install + console TLS | 0.5 day |
| 3 — TAK Server + managed DB | 1 day |
| 4 — Identity | 1 day |
| 5 — Port our four gaps | 2 days |
| 6 — Hardening / audit / retention | 1 day |
| 7 — Pilot + cutover | 1–2 weeks elapsed |
| **Total** | **~6 working days, ~3 weeks including soak** |

Against 8–10 weeks for the cluster. Phase 0 testing effectively disappears: T1, T2, T3, T5 and
T6 were all overlay and Ignite tests that do not apply to one box, T4 was the second-node-against-
a-populated-schema test, and T7 — the 8446 trust-anchor test — was dropped earlier when the
the enterprise root CA turned out to be on every device already. What replaces it is the explicit schema
check in Phase 3, which is cheap and non-negotiable.

The T1/T2 lab (§5) is **two days in parallel**, not on this critical path.

---

## 8. Top risks

| Risk | Impact | Mitigation |
|---|---|---|
| enterprise PKI certificate renewal missed | 8446 stops enrolling and CloudTAK login breaks | Expiry is alerted in custom mode, but renewal is manual — put the re-upload in the operations calendar and confirm the Guard Dog alert fires in Phase 6 |
| Entra federation undone by a console update | Silent loss of staff sign-in | Explicit re-test after every update |
| Single box, no HA | Recovery is restore-from-snapshot: tens of minutes to hours | Scheduled full-stack backups, Azure Backup, **a restore you have actually performed** |
| 5.8 schema build fails silently on the managed DB | TAK runs against a half-built or empty schema, and the deploy says COMPLETE | The allow-list, plus an explicit schema check as a deploy exit criterion |
| Alpha software, single maintainer | Regression in a life-safety system | Pin, snapshot, read release notes, soak |
| HA design rots while shelved | Re-verification cost grows each month | The T1/T2 lab spend in §5 |

---

*Prepared 2026-11-25. infra-TAK behaviour read from the v10.3.5-alpha clone
(`app.py`, `start.sh`, `docs/MANAGED-DB-UPGRADE-FOR-TAK-5.8.md`); TAK internals from the
`takserver-docker-5.6-RELEASE-22` bundle. Re-pull and re-pin infra-TAK at build time.*

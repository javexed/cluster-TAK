# infra-TAK deployment automation

Automates stages 1 to 5 of the post-Bicep runbook: check what the infrastructure layer
left behind, install infra-TAK, deploy TAK Server **natively** (the `.deb`, not
containers) against the external PostgreSQL, deploy Guard Dog, and on Azure seed the
shared certificate store.

Native because infra-TAK's container deploy has no external-database branch - see
`takserver_install_method` in `inventory/group_vars/all/10-defaults.yml`.

**It does not do the cluster conversion.** Splitting TAK into config / messaging / api /
plugins containers, NATS, Ignite TLS, HAProxy and `tak-coherence` is Phase 1 engineering,
and automating it before Phase 0 tests T2 and T4 have answered would be automating a guess.

```
ansible/
  site.yml                    build
  verify.yml                  health and drift check for a single server build, safe any time
  verify.cluster.yml          the same for a cluster build: runs verify.yml, then the members,
                              the grid, the load balancers, and CoT delivery through each member
  cluster-delivery-check.yml  the delivery check's certificate and script on the management VM
                              (site.yml runs it)
  cluster-restart.yml         cluster operation: ordered restart of every member
  cluster-restart-ignite.yml  cluster operation: the same with a fresh Ignite grid
  cluster-heap.yml            cluster operation: TAK heap on every member, then restart
  cluster-client-cert.yml     cluster operation: a client certificate from the shared CA
  cluster-os-patch.yml        cluster operation: OS patches, plan or apply, one VM at a time
  infratak-upgrade.yml        a cluster's infra-TAK to infratak_version, one host at a time
                              (the console's Update Now is refused on a cluster; on a member the
                              console runs only for this and upgrade.yml's TAK update:
                              infratak_member_console, tasks/member_console.yml)
  cluster-ca-signer.yml       cluster operation: server certificates signed by the root or the intermediate
  cluster-ca-rotate.yml       cluster operation: a new intermediate CA, the old one trusted for 30 days
  cluster-ca-revoke-old.yml   cluster operation: the old intermediate out of the truststore
  cluster-ca-rotate-root.yml  cluster operation: a new root and intermediate; every device re-enrols
  cluster-ops.yml             installs the cluster-operation runner, and the infra-TAK console with its
                              Cluster operations page, on the management VM
                              (docs/cluster-ops-design.md)
  ansible.cfg
  requirements.yml
  inventory-from-outputs.sh   writes hosts.yml + 91-infra.yml from the deployment
  vault-init.sh               creates 99-vault.yml (also: ../provision.sh secrets)
  inventory/
    hosts.yml                 generated; basic build = one host in tak_primary
    group_vars/all/
      10-defaults.yml         defaults and pins - committed
      90-site.yml             your site (copy 90-site.yml.example)
      91-infra.yml            generated from Bicep / OpenTofu outputs - wins over 90
      99-vault.yml            secrets, ansible-vault encrypted (copy the .example)
  roles/
    os_updates/               cluster/Patroni builds: automatic OS upgrades off
    postgres/                 Proxmox (or local_database) only: PostgreSQL + PostGIS;
                              with pg_ha: patroni, a Patroni + etcd cluster
    preflight/                data disk, egress, overlay (cluster) - fails loudly
    infratak/                 unattended install, pinned to a tested release
    takserver/                console API: provision, test, deploy, verify schema
    certstore/                Azure only: shared Azure Files certificate store
    guarddog/                 deploy, and disable the monitors that do not apply here
    tak_cluster_guard/        cluster only, TAK members: ordered start, cluster watch, delivery canary, /health (docs/cluster-guard.md)
    appinsights/              optional: Application Insights Java agent
    cluster_ops/              cluster only: runner unit + operations list, management VM
    monitoring/               cluster only, the management VM: checkd and nuthatch, the agents' listener
    monitoring_agent/         cluster only, every other VM: checkd-agent, its plugins (updates, reboot waiting)
    observability/            cluster only, the observability VM: Grafana, VictoriaMetrics, VictoriaLogs, Tempo, the OTLP gateway
    otel_agent/               cluster only, every VM: the OpenTelemetry Collector, sending to the observability VM
    otel_java/                cluster only, TAK members: the OpenTelemetry Java agent in TAK's JVMs (otel_java_agent)
  files/                      staged binaries - see files/README.md
```

## Run

The usual way is `../provision.sh`, which regenerates the inventory, checks SSH and runs
one stage at a time. By hand:

```bash
ansible-galaxy collection install -r requirements.yml
./inventory-from-outputs.sh azure          # or: proxmox
cp inventory/group_vars/all/90-site.yml.example inventory/group_vars/all/90-site.yml
./vault-init.sh                            # writes and encrypts 99-vault.yml

ansible-playbook site.yml --ask-vault-pass --tags preflight   # checks only
ansible-playbook site.yml --ask-vault-pass
ansible-playbook verify.yml --ask-vault-pass
```

### Does CoT get through (a cluster)

A member can be up, listening on 8089, in the grid and healthy to its health checks and the load
balancers, and deliver nothing, not even between two of its own clients. So the last play of
`verify.cluster.yml` sends CoT. From the management VM it connects one client straight to each
member's 8089 and two through the cluster address, each sending a position report a second for
`delivery_check_seconds` (20). Every client must receive every other's. It fails if any pair lost
a message or a client never connected, and prints the pairs and the sequence numbers missing:

```
FAIL: 4 of 20 pairs lost messages:
  tak-1@192.0.2.11 -> tak-3@192.0.2.13: lost 20 of 20 (seq 1-20)
```

Losses on every pair to and from one member: that member delivers nothing (the ordered restart
brings it back). Losses only between members, each delivering to its own clients: the grid.

The clients connect with a certificate of their own, `tak-delivery-check`, issued from the
cluster's CA by `cluster-delivery-check.yml` (site.yml runs it) and kept on the management VM in
`/etc/tak-delivery-check` (root's, the key 0600). It is in a TAK group of its own, so nobody
else sees its reports, set in the user file with TAK's `UserManager certmod`; TAK reads a
certificate's groups from the file with either `cluster_user_store`, so with Authentik there is
no Authentik user for it. Its reports go stale after a minute, under fixed uids
(`tak-delivery-check-<client>`). On a cluster built before this, `verify.cluster.yml` skips the
check and says to run `ansible-playbook cluster-delivery-check.yml` once.
`verify_delivery: false` turns it off.

### Your own computer, for a cluster on private names

With `web_cert_mode` `internal` (the management console's own CA) or `custom` on names only
your network knows, `workstation.yml` sets up the computer you run Ansible from and browse
on. It puts the console's names in `/etc/hosts`: each page goes to the management VM, and the
cluster's name to the load balancers. With `internal` it also adds the console's root CA to the
system trust store, so browsers trust the pages, and to each Firefox profile it finds (normal,
snap or flatpak): Firefox keeps its own certificates and does not read the system's. That part
needs `certutil` (package `nss`, or `libnss3-tools` on Debian/Ubuntu); restart Firefox after.

```bash
ansible-playbook workstation.yml --ask-vault-pass -K                              # add
ansible-playbook workstation.yml --ask-vault-pass -K -e workstation_state=absent  # take out
```

It needs sudo on that computer (`-K`), so run it in a terminal that can ask for the password.
It writes the names the console serves when it runs: **run it again after deploying a module
that adds a page** (TAK Portal, a map or video server), or its name stays unknown ("server not
found"). It works on:

- **Linux**: the Arch, Debian/Ubuntu and Fedora/RHEL trust stores, found by what is installed.
  Elsewhere it stops before changing anything; use the folder below, or install the root by hand.
- **macOS**: `/etc/hosts`, and the root in the System keychain, trusted for TLS (macOS may ask
  for your password in a window as well). Safari, Chrome and Firefox 120 or later use the keychain.
  A copy of the root in `/Library/Application Support/infra-TAK` says which one it added, so a
  rebuilt cluster's new root replaces it, and `workstation_state=absent` takes it out.
- **Windows**: Ansible does not run there, and under WSL it would change WSL's own hosts file
  and trust store, not the ones Windows' browsers use (it refuses there). Instead it writes the
  names, the root and `workstation.ps1` to a folder, with no sudo, and you run the script in an
  administrator PowerShell. It edits the hosts file, and puts the root in the computer's Trusted
  Root store, for Edge, Chrome and Firefox 120 or later:

```bash
ansible-playbook workstation.yml --ask-vault-pass -e workstation_bundle=/mnt/c/Users/me/infra-tak
```

```powershell
powershell -ExecutionPolicy Bypass -File C:\Users\me\infra-tak\workstation.ps1           # add
powershell -ExecutionPolicy Bypass -File C:\Users\me\infra-tak\workstation.ps1 -Remove   # take out
```

The same folder serves a Windows computer that is not the one running Ansible: copy it there.
Write it again, and run the script again, after deploying a module that adds a page.
Phones and other computers need the names in your network's DNS, and the root installed from
the console's Caddy page.

The VMs need the names as well: infra-TAK checks that Authentik's resolves before deploying it,
and Authentik's containers reach it by name. When your network's DNS should not have them (a
lab), `lab_dns: true` (configure.sh asks) runs dnsmasq on the management VM for every name under
`web_domain` and the cluster's name, and points only the management and observability VMs at it,
for those names only. Everything else, and the rest of your network, keeps its own DNS.
`lab_dns: false` takes it out again (`site.yml --tags lab_dns`).

## How the unattended install works, and why it is built this way

`start.sh` is interactive in exactly one place — it prompts for the console admin
password, gated by `if [ ! -f "$AUTH_FILE" ]`. So the role:

1. writes a **throwaway** `.config/auth.json` so that branch is skipped,
2. seeds `.config/settings.json`, which the same skipped function would have written
   (`_heal_settings_core_keys()` re-derives on boot anything we get wrong),
3. runs `start.sh`,
4. sets the **real** password by piping it into infra-TAK's own
   `reset-console-password.sh`, once its virtualenv exists,
5. verifies the credential by logging in.

The only thing hand-written is a field that is immediately overwritten. We never guess
their password hash format.

**The release is pinned and asserted.** infra-TAK shipped 43 releases in six weeks and
its console config is not a stable interface. `infratak_version_str` is checked against
`VERSION` in `app.py`, and the play fails rather than automating against something
untested. Raise it deliberately, after re-reading `start.sh` and `first_time_setup()`.

## Things the roles deliberately refuse to do quietly

**Preflight fails, it does not warn.** A missing FDB entry, multicast snooping left on,
a wrong MTU, or `/var/lib/docker` still on the OS disk all stop the run. An MTU mismatch
in particular shows up later as large messages failing while small ones work, which is
miserable to diagnose.

**It refuses to run if the Docker overlay network already exists.** infra-TAK's
`detect_server_ip()` falls back to the first address `hostname -I` returns, so `br-tak`'s
gateway address can end up as `server_ip` and in the console certificate's CN. Order
matters: infra-TAK first, Docker network second.

**It verifies the schema rather than trusting the deploy.** infra-TAK has reported
DEPLOYMENT COMPLETE against a database with no schema — TAK 5.8 moved `CREATE EXTENSION`
out of its migrations into `setup.sql`, which only runs on a local install. The role
counts tables in `public` and fails under 40.

**`app_pass` is set explicitly, not generated.** A generated `martiuser` password would
exist only on the host that ran Provision, and the secondaries need the same value.

## The rough edge in `certstore`

infra-TAK's deploy creates the certificate directory itself while extracting the bundle
and symlinking `/opt/tak`, and there is no supported way to point it at a share
beforehand. So each secondary deploys, generates a CA it will never use, and then has its
certificate directory replaced by the shared one. Wasteful but deterministic.

**Phase 0 test T4** — a second infra-TAK against an already-provisioned external database
— is what confirms this is safe. Run it before pointing this playbook at anything real.

## Not automated, on purpose

- The cluster conversion (stage 6).
- Console TLS — switch to `ssl_mode: custom` with the enterprise PKI certificate.
- Expiry alerting for that certificate. Guard Dog's watcher follows `takserver-le.jks`
  and is disabled here because there is no Let's Encrypt path.
- Guard Dog's Process monitor, which expects five Java processes on the host and will
  need adapting once TAK runs as split containers.

## Monitoring

With `pg_ha: patroni`, the witness runs checkd and nuthatch (`https://<witness>:7780/`), and
every other VM runs checkd-agent, which connects out to the witness on 4730 over TLS
(nothing opens on the VM). Each agent has its own token, made on the witness; the
certificates do not expire, and the CA key is deleted once they are made.

| Where | Check | Alerts when |
| --- | --- | --- |
| witness, from outside | CoT, API, enrolment ports; database, etcd, Patroni | not answering |
| each VM, its agent | Disk /, Memory, Load | as checkd's defaults |
| each VM, hourly | Security updates | an update from `-security` is waiting (WARNING) |
| each VM, hourly | Reboot waiting | `/run/reboot-required` is there (WARNING) |
| TAK host, its agent | Cluster guard health (a cluster member, port 8098) or Guard Dog health | `/health` is not 200 |
| cluster member, its agent | Cluster quorum, NATS link, Ignite grid, users agree, subscriptions | that field of the cluster guard's `/cluster` is not `true` |
| cluster member, its agent | Cluster every NATS server | it does not reach every member's NATS server |
| cluster member, its agent | Cluster guard watch | `tak-cluster-guard-watch.timer` is not active |
| load balancer (`tak_lb`), its agent | haproxy, keepalived | the unit is not active |
| witness, from outside | `tak-address` (`tak_lb_vip`): CoT, API, enrolment ports | not answering |

**The TAK cluster diagram.** Nuthatch also gets a shared dashboard, *TAK cluster*: a diagram
drawn from the inventory (`roles/monitoring/templates/tak-cluster.drawio.j2`), a row per part
(clients and the floating address, load balancers, TAK Server, database, operations) and a box
per VM, outlined in its state, marked with how many of its services are not OK; the TAK members
show their memory use; the lines from the load balancers show each member's CoT port. With
observability, a box also shows the TAK clients connected to each member, the sessions open on
each load balancer (the one holding the address has them) and the commits a second on each
database VM (the leader has them): *Clients*, *Sessions* and *Commits* checks, never a problem,
only a number, which the observability VM's agent reads from VictoriaMetrics
(`check_tak_number`). A click opens
the host on Nuthatch. The infra-TAK console's Nuthatch page shows the same diagram, through its
read-only token. A rerun redraws it when the inventory changes; a drawing put in its place by
hand (another file, in draw.io) stays. Needs a Nuthatch with diagram panels (0.4.0 or later);
`nuthatch_diagram: false` leaves it out.

The cluster checks need `cluster_mode: true` and the TAK cluster guard on the members
(`roles/tak_cluster_guard`, docs/cluster-guard.md). Every host is pinged from the witness: the role puts checkd's group inside
`net.ipv4.ping_group_range` (some images allow no group, and every host then shows DOWN).

Automatic OS upgrades are off (`roles/os_updates`), so these two warnings are how a patch
run comes due. A check whose agent is down shows UNKNOWN.

## Sign-in through Authentik (`authentik_sso`)

Off by default, as upstream; `configure.sh` asks, and recommends it. Recommended because it
gives one account per person instead of shared admin passwords, a user disabled in Authentik
is out of every tool at once, and Authentik's groups say who is an admin where. Off by default
because each tool then depends on Authentik for its usual sign-in, and Authentik is deployed
later, from the console.

Needs a cluster with the console's names (`web_cert_mode` other than `self-signed`, and
`lab_dns` when your DNS lacks them). Deploy Authentik from the console, then:

```bash
ansible-playbook cluster-ldap.yml      # with cluster_user_store: directory
ansible-playbook cluster-sso.yml
```

| Tool | How | Who |
| --- | --- | --- |
| Grafana | OpenID Connect (`GF_AUTH_GENERIC_OAUTH_*`, a systemd drop-in on the observability VM) | `authentik_sso_admin_group` (default `authentik Admins`), as Grafana Admin |
| Nuthatch | the console's Caddy asks Authentik first (`forward_auth`), then hands Nuthatch the username and a shared secret (Nuthatch's `[proxy_login]`) | `authentik_sso_admin_group` |
| TAK Server's web pages and WebTAK | infra-TAK's own "Single sign-on for TAK Server" (`modules/takserver_sso.py`): the application `tak-server-sso` and the `<oauth>` block on every member; TAK's login page offers "Authentik" | every Authentik user; the `tak_` groups decide what each may do, `tak_ROLE_ADMIN` the admin pages |
| infra-TAK's console, TAK Portal, CloudTAK | already Authentik's (infra-TAK) | as infra-TAK sets them |

- **Each tool keeps its own login**, for when Authentik is down: Grafana's admin user, Nuthatch's
  admin user on its own address, TAK's form and certificates.
- **TAK Server's part restarts the whole cluster** with its Ignite servers, as `cluster-ldap.yml`
  does; a run where every member already has it restarts nothing. It needs `cluster_user_store:
  directory` (Authentik's users); without it the TAK part is skipped. The members read
  Authentik's OpenID configuration themselves, so with `lab_dns` they ask the management VM for
  names, and with `internal` they trust the console's CA.
- **Turning it off**: `authentik_sso: false`, then `cluster-sso.yml` again. It takes out the
  applications, the drop-in, the `<oauth>` blocks and the Caddy check.

## OpenTelemetry Java agent (TAK's JVMs)

Off by default; `configure.sh` asks when there is an observability VM. `otel_java_agent: true`
in `90-site.yml`, then `ansible-playbook site.yml --tags monitoring` (or `--tags otel_java`
once the collectors have it).

- **What it adds in Grafana**: the **TAK JVMs** dashboard (each component's heap, garbage
  collection, CPU, threads, HTTP requests and database pool), and on **Services** each
  component as `tak-<component>`: requests, errors, latency, operations, database calls, the
  service graph and its traces (Explore, Tempo; or Drilldown, Traces). CoT streaming on 8089 is
  not HTTP, so it is not traced per message: it shows in the JVM metrics.
- **How**: `JAVA_TOOL_OPTIONS` in a systemd drop-in per component unit
  (`takserver-<component>.service.d/otel.conf`), so TAK's own scripts stay untouched. The agent
  sends to the collector on the same VM (127.0.0.1:4318), which sends on with the rest.
  `otel_java_trace_ratio` (1.0) is the share of requests traced. TAK's log files already go
  through the collector, so the agent sends no logs.
- **Which traces are kept** is decided on the observability VM, once each trace has finished
  (tail sampling in the gateway): every trace with an error, every trace slower than
  `observability_trace_slow_ms` (1000), and `observability_trace_keep_percent` (10) of the
  rest. Requests, errors, latency and the service graph on **Services** are counted from every
  trace, before that choice. Changing these restarts the gateway only (`--tags monitoring
  --limit observability`), not TAK.
- **Failures and performance**, as Application Insights' pages of those names: failed requests
  by operation, by HTTP response code and by exception type; operations by p50, p95 and p99;
  a heatmap of request durations; calls out to the database and other services; and the failed
  and slow traces behind them (click an operation to narrow them to it). **Traces Drilldown**
  (Explore > Drilldown > Traces) breaks the kept traces down by any attribute. The dashboard's
  counts are of every request; its trace lists and Traces Drilldown see only the kept traces,
  so Drilldown's rates count every failed and slow request but only a share of the rest.
- **What recording every trace costs** (lab, 3 members, 150 clients for 20 minutes, 10 % then
  100 %): TAK's CPU 0.75 to 0.78 cores over the three members, within the minute-to-minute
  spread; delivery latency no worse; 4 to 40 spans/s into the observability VM, where the
  gateway and Tempo stay under 0.1 core. CoT streaming is not traced per message, so a load
  heavy on TAK's web API makes more spans than this one.
- **Turning it on or off restarts the members one at a time** (`tasks/cluster_member_restart.yml`:
  drained, stopped, started, healthy), while the others serve.
- **The agent jar** (pinned version and sha256 in `roles/otel_java/defaults`) is fetched once to
  `files/` on the controller; without internet there, put it there by hand.
- **What it costs** (lab, 3 members, 150 clients streaming for 45 minutes): about 12 % more
  TAK CPU (0.62 to 0.69 cores over the three members), p95 delivery latency 13.8 to 16.1 ms,
  and some 100 to 150 MB more memory per JVM. No connection or message lost either way.

## Application Insights

Off by default. `enable_appinsights: true` plus `appinsights_connection_string` in
`99-vault.yml` attaches the Java agent to every TAK JVM. On the native build that is a
systemd drop-in (`/etc/systemd/system/takserver.service.d/50-appinsights.conf`) whose
environment every JVM the `takserver` unit starts inherits.

Stage `applicationinsights-agent.jar` in `files/` first — the hosts have no internet.

### What becomes queryable

Host syslog and performance counters arrive through the Azure Monitor Agent; JVM, HTTP,
JDBC and exception telemetry through the Java agent. The useful part is that `tak-heal`
logs to syslog `local0`, so the cluster's own invariants land in the same workspace:

```kusto
// Nodes disagreeing about grid size - the split-brain signal.
Syslog
| where ProcessName == "tak-heal" and SyslogMessage startswith "views:"
| parse SyslogMessage with * "views: " views " (expected"
| project TimeGenerated, Computer, views
| order by TimeGenerated desc
```

```kusto
// Any node segmented, or healed by a container restart.
Syslog
| where ProcessName == "tak-heal"
| where SyslogMessage has_any ("SEGMENTED", "HEAL", "ALERT")
| project TimeGenerated, Computer, SyslogMessage
```

```kusto
// TAK heap pressure per node. OOM is a listed failure mode.
AppMetrics
| where Name == "jvm_memory_used"
| summarize max(Value) by bin(TimeGenerated, 5m), cloud_RoleInstance
```

Alerts worth having from day one: grid views disagreeing, any `ALERT` line from
`tak-heal`, `/var/lib/docker` above 85%, and a daily-cap breach.

### Two cautions

**Guard Dog.** `JAVA_TOOL_OPTIONS` lengthens every TAK command line. Guard Dog's Process
monitor matches on process, and a false "TAK is down" triggers its clean restart
(`stop → pkill -u tak → rm -rf /opt/tak/work → start`). The role checks and warns; confirm
Guard Dog is still happy before you walk away.

**Drift.** On a container build infra-TAK owns the container environment and regenerates
it. The role is idempotent - re-run it with `--tags appinsights` after any infra-TAK or
TAK update. `verify.yml` does not yet recheck the instrumentation.

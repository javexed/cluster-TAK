# Deviation register

**Written:** 2026-11-12
**Read against:** TAK Server 5.6-RELEASE-22 · infra-TAK v10.3.5-alpha
**Pin is now:** infra-TAK v10.4.7-alpha — see the status note below.

**Status.** Written for the three-host cluster, which was deferred on 2026-11-25 in favour
of the basic single-box build. It stays live because the *mechanisms* are what matter and
they do not care about shape: the "what puts it back" column and §G are true of any
infra-TAK deployment. Four entries are cluster-only and marked **[cluster]** — they do not
apply to the basic build. **This needs a pass against the basic build before the first
deploy**, which is when the pin also moves from v10.3.5 to v10.4.7 (see
[upstream-pin-review.md](upstream-pin-review.md)).

---

## What this document is for

We fork neither infra-TAK nor TAK Server. There is no patch set, no merge, nothing to
rebase. What we carry instead is **configuration and layout that upstream does not know
about**, and the failure mode is not a merge conflict — it is silent re-assertion.
infra-TAK writes its own assumptions back over ours, and nothing reports an error.

The known re-writers, all verified in the v10.3.5-alpha clone:

| Mechanism | Fires when | What it re-asserts |
|---|---|---|
| `_post_update_auto_deploy` | every console update | re-deploys Guard Dog, reconfigures Authentik |
| `selfheal_ip.py` | every console start — `ExecStartPre` | `server_ip`, console cert, **firewall scoping** |
| Authentik `.env` / compose regeneration | Authentik reconfigure, update | DB host, LDAP outpost address |
| Container hardening / permission passes | console startup migrations | file ownership and modes under `/opt/tak` |
| `_deploy_takserver_container` | the console's TAK deploy button | re-extracts `/opt/tak`, **deletes `/opt/tak/certs/files`** |

So the register below is not documentation. It is the list of things that must be
**checked after every update**, and each line has an automated check behind it.

**How to run it:**

```bash
ansible-playbook verify.yml --tags drift --ask-vault-pass
```

Read-only. It reports and fails; it never repairs. Repair is `site.yml`.

---

## A. TAK hosts — automated in `verify.yml` (`--tags drift`)

| ID | What we do differently | Upstream assumption broken | What puts it back | Check |
|---|---|---|---|---|
| **D1** | `/opt/tak` symlinked at a pinned 5.6-RELEASE-22 bundle | one current bundle per host, managed by the console | console TAK deploy re-extracts and re-points the symlink | `readlink -f /opt/tak` carries the pinned version |
| **D2** [cluster] | Cluster mode on, Kubernetes off, multicast on | TAK clusters only under Kubernetes | any redeploy; CoreConfig reset | `<cluster` in CoreConfig; `clusterEnabled/clusterKubernetes/igniteMulticast` in TAKIgniteConfig |
| **D3** | External managed PostgreSQL on the **container** path | the console's container deploy has **no external-DB branch** — it always starts a local `takserver_db` | console TAK deploy | CoreConfig JDBC still names the Flexible Server on 5432 |
| **D4** | No monolithic `takserver`, no local DB container | `TAK_CONTAINER = 'takserver'`, one container per host | console TAK deploy | forbidden container names absent |
| **D5** [cluster] | TAK split per role; config/plugins a floating singleton on an advisory lease | all five JVMs on every host | manual start; a redeploy | role containers present; **at most one** singleton holder cluster-wide |
| **D6** [cluster] | Shared CA on Azure Files at `/opt/tak/certs/files`, read-only off the cert primary | per-host certificates generated locally | `rm -rf /opt/tak/certs/files` in the deploy path, unconditional | mount is CIFS and read-only off the primary; **one root-CA fingerprint across all hosts** |
| **D7** | LDAP outpost on the services host over `ldaps:636` | outpost on `127.0.0.1:389` | console's own "Connect TAK Server to LDAP" | CoreConfig ldap url matches; no `127.0.0.1:389` |
| **D8** | Guard Dog **not installed** on TAK hosts | Guard Dog on every TAK host | Update Now re-deploys it; an operator clicks Deploy | `/opt/tak-guarddog` absent |
| **D9** | One owner for VACUUM / retention / repack | one host, one database | Guard Dog deploy or Update Now reinstates per-host timers | at most one host has the timers, and it is the nominated owner |
| **D10** | infra-TAK pinned to v10.3.5-alpha | update whenever the console offers | Update Now | `git describe --tags` equals the pin |
| **D10a** [cluster] | infra-TAK pinned to a build whose Guard Dog stands down on the managed-externally marker (`infratak_version`; `configure.sh` offers `upstream/tak-managed-externally-dev` of `javexed/infra-TAK`) | Update Now to takwerx's newest release | Update Now is refused on a cluster member and the management VM; upgrade with `ansible/infratak-upgrade.yml`, which refuses a build without the marker | every console's HEAD is `infratak_version`; its `scripts/guarddog/_gd-tak-lib.sh` has `gd_tak_managed_externally` (`roles/infratak` and `infratak-upgrade.yml` check it) |
| **D10b** [cluster] | `/etc/infratak/tak-managed-externally` on every member (root, 0644), first line `infratak_managed_marker_text` (`cluster-TAK`): the console there refuses single-host TAK changes and Update Now, its CoreConfig self-repairs stand down, and a notice bar names the deployment. `tasks/infratak_update.yml` lifts it for infra-TAK's own TAK update and puts it back | the console manages its host's TAK Server on its own | deleting the file; `infratak_managed_marker: false` | the file is there with that line (`verify.cluster.yml`), or absent when the toggle is off |
| **D10c** [cluster] | The TAK cluster guard runs each member (`roles/tak_cluster_guard`, docs/cluster-guard.md): its own start (`takserver.service` skips itself by a drop-in, `tak-cluster-guard.conf`), watch, delivery canary and `/health` on 8098, which the load balancers check. Infra-TAK's Guard Dog stays for the host checks and stands its TAK checks down (D10b's marker). This replaces the infra-TAK fork's Guard Dog cluster features: infra-TAK itself is no longer changed for the cluster | Guard Dog runs `takserver.service` and judges TAK by it | removing the drop-in or the guard's units; a Guard Dog that ignores the marker would start `takserver.service` (skipped) and judge TAK on 8080 (the load balancers do not ask it) | the guard's units active, its `/health` 200 and its watch in the majority with CoT delivered (`verify.cluster.yml`) |
| **D10d** [cluster] | infra-TAK's console (`takwerx-console`) and its daily restart (`takconsolerestart.timer`) stopped and disabled on every member once TAK Server and Guard Dog are installed (`infratak_member_console: false`, `tasks/member_console.yml`); started only for `infratak-upgrade.yml` and `upgrade.yml`'s TAK update, after a check that its startup repairs have nothing to do (no `fqdn`, no TAK single sign-on in the console, no Let's Encrypt renewal script), and stopped again whatever happens. The broker and Guard Dog keep running | the console runs on every host and repairs its TAK on its own (8446 certificate, Authentik deploy after an update, LDAP recycle, session and CoreConfig repairs) | a reboot does not start it (disabled); an operator starting it by hand, or `infratak_member_console: true` | `verify.cluster.yml`: console and timer inactive unless `infratak_member_console` |
| **D10e** [cluster] | Guard Dog's alert units on every member carry a drop-in (`/etc/systemd/system/<unit>.d/50-cluster-alert-relay.conf`, `Environment=CONSOLE_PORT=5011`) that points its senders at the cluster alert forwarder (`tak-cluster-alert-forward`) instead of the stopped console; the forwarder sends to the relay on the management VM, which sends through that console (`cluster_alert_relay`, docs/cluster-guard.md "Alerts") | Guard Dog alerts through the console on its own host | a Guard Dog deploy rewrites the unit files but not their drop-in folders; a new alert unit in a later infra-TAK is not in `tak_cluster_guard_alert_units`, and its alerts fail as "console unreachable" until it is added | `verify.cluster.yml`, "Alerts": every alert unit's `CONSOLE_PORT`, and an alert without a subject through the forwarder to the relay (the secret, the firewall, the pinned certificate) |
| **D11** | No public IP; FQDN mode on `tak-dev.example.com` | a public, self-detected `server_ip` | `selfheal_ip.py`, every console start | console settings still hold this host's address and the service FQDN |
| **D12** [cluster] | VXLAN overlay, MTU 1450, `nolearning`, snooping off | a normal VNet NIC | reboot, cloud-init re-run, package update | link properties on `vxlan-tak` / `br-tak` |
| **D13** | App Insights reachable **only** via private endpoint | public ingestion endpoint | private DNS zone link removed or VNet unlinked | ingestion hostname resolves to a private address |

---

## B. Services host — register entries, **not yet automated**

The inventory has no `services_hosts` group, so these are manual today. They should be
automated at the same time the services host is brought under Ansible.

| ID | Deviation | What puts it back |
|---|---|---|
| **S1** | Authentik's database on the shared Flexible Server via pgbouncer (6432) | `AUTHENTIK_POSTGRESQL__HOST` is a **literal** in the generated compose; infra-TAK rewrites `.env` wholesale and patches compose in place |
| **S2** | Local `postgresql` and pgbouncer containers stopped and removed | the same regeneration brings them back |
| **S3** | Authentik federated to Entra as an OIDC source | survives only as local config; "Update Config & Reconnect" is the risk |
| **S4** | Guard Dog **kept** here, with the LE certificate timers disabled | an update re-deploys Guard Dog and re-enables them |

## B2. Management VM [cluster] — checked in `verify.cluster.yml`

| ID | Deviation | What puts it back | Check |
|---|---|---|---|
| **M1** [cluster] | The Cluster operations site (`roles/cluster_ops_site`): its own app, user (`takopsweb`) and unit on `127.0.0.1:5081`, behind the console's Caddy at `/cluster/` through the include folders (`/etc/caddy/sites.d/<console name>/50-cluster-ops-site.caddy`), with Authentik's check as the console's, or basic auth. With a plain infra-TAK console also `/etc/caddy/snippets.d/50-cluster-tak-sites.caddy` (the cluster's name for the members' 8446, and the monitoring sites) and the hourly `cluster-web-cert-follow.timer`. | Nothing rewrites the files: the console keeps the include folders across every Caddyfile it writes. But one include that breaks the Caddyfile makes the console's next write leave **every** include out, so the role validates before it reloads and puts the old files back if Caddy refuses them. A console Caddy page that loses the imports drops the site until `cluster-ops.yml` runs again. | `cluster-ops-site` active; the app refuses a request that did not come through Caddy; `https://<console name>/cluster/` answers 302 or 401 without a sign-in |
| **M2** [cluster] | The cluster alert relay (`cluster-alert-relay.service`, `roles/cluster_ops_site/tasks/alert_relay.yml`): the members' Guard Dog and cluster guard alerts on TLS port 5012, open in ufw to the members' addresses only, sent on to this VM's console on its loopback as Guard Dog would send them here | Nothing of infra-TAK's touches it. A management console with no Guard Dog alert recipient, or one paused or in a quiet window, suppresses or holds every member's alerts (the member logs which) | `verify.cluster.yml`: the members' "Alerts" check reaches it, and "Who gets the members' alerts" looks for a recipient |

---

## C. Platform — asserted by Bicep, confirmed with `what-if`

| ID | Deviation | Note |
|---|---|---|
| **P1** | No public IP on any VM; ingress is Private Link Service | PLS source-NATs — the NSG rule must carry **both** the client prefix and the PLS range |
| **P2** | `azure.extensions` = `FUZZYSTRMATCH,POSTGIS,POSTGIS_TOPOLOGY,ADDRESS_STANDARDIZER,PGCRYPTO` | SchemaManager's `purge()` drops two of these unconditionally; Azure rejects a DROP naming a non-allowlisted extension, even with `IF EXISTS` |
| **P3** | Private DNS zone named for the **full FQDN**, A record at the apex | a zone named `example.com` would hijack mail, SSO and www inside the VNet |

---

## D. Known gaps — deliberately not covered by any check

1. **Firewall source scoping.** `selfheal_ip.py` can rescope ufw/firewalld rules on a
   detected IP change. D11 catches the settings change that accompanies it, but nothing
   asserts the rule set itself.
2. **enterprise PKI certificate expiry for 8446.** Guard Dog never watched it, and
   with Guard Dog off the TAK hosts the CA-expiry monitor goes with it. This needs the
   replacement check on the coordinator — currently unbuilt, and the single most
   load-bearing unmonitored date in the estate.
3. **End-to-end CoT continuity.** `verify.yml` proves grid agreement, not that a device
   on host 1 can see a device on host 3. That is `tak-coherence`'s job (Phase 1).

---

## E. What an upgrade actually costs

| Update | Procedure | Realistic effort |
|---|---|---|
| infra-TAK patch | Ansible across all four hosts, then `verify.yml` in full | ~1 hour, mostly waiting |
| infra-TAK minor touching Authentik, compose, hardening or the TAK deploy path | read the release against this register first, then as above | ~half a day |
| **TAK Server release** | re-run the Phase 0 subset (T2, T3, T5, T6) in the lab, then roll | **2–4 days**, and it needs a standing lab |
| TAK 5.8 | PostgreSQL 18, the SchemaManager extension regression, hardened images running as `tak:0` | a project, not an upgrade |

**Never** update from a per-host console. Both console buttons act on one host with no
knowledge of the other two; the TAK deploy button is destructive (see D1, D3, D4, D6).

---

## F. Upstream watch — where re-assertion lives in the code

The failure mode is never a merge conflict; we edit nothing upstream. It is **silent
re-assertion**: infra-TAK writes its own assumptions back over ours and reports no error.
So a release review is targeted at the mechanisms that do the rewriting, not at the diff
as a whole. Read these paths before raising the pin:

| Watch | Because |
|---|---|
| `selfheal_ip.py` | Runs as `ExecStartPre` on every console start. Re-asserts `server_ip`, the console certificate and firewall scoping — D11. |
| `_post_update_auto_deploy` in `app.py` | Every console update. Re-deploys Guard Dog and reconfigures Authentik, which is where the Entra OIDC source goes quiet — D8, S3. |
| The TAK deploy path in `app.py` | Step 7 of 9 runs `rm -rf /opt/tak/certs/files` **unconditionally**, on the native path as well as the container one. It destroys the CA — D6. |
| Authentik `.env` / compose generation | Written wholesale, not patched — S1, S2. |
| `_custom_cert_paths` and the ACME issuer block | Our TLS posture depends on `ssl_mode custom` staying a first-class path. |
| `_AZURE_EXTENSIONS_RECOMMENDED` | Our `azure.extensions` allow-list must still match what SchemaManager drops — P2. |
| The Caddyfile generator and its include folders (`sites.d`, `snippets.d`) | The Cluster operations site and, with a plain console, the cluster's own sites are includes; the console leaves every include out when one breaks its Caddyfile — M1. |
| `_tak_install_method` and `_deploy_takserver_container` | The native-vs-container split is what makes external managed PostgreSQL possible at all — D3. |

**Diffing.** Upstream lives in its own repo now — the `infra-TAK` mirror, with all 289
upstream tags — so the comparison is upstream against itself, by tag:

```bash
git -C <infra-TAK clone> log --oneline v10.3.5-alpha..v10.4.7-alpha
git -C <infra-TAK clone> diff --stat v10.3.5-alpha..v10.4.7-alpha
git -C <infra-TAK clone> diff v10.3.5-alpha..v10.4.7-alpha -- selfheal_ip.py start.sh
```

Diffing this repo against upstream is meaningless: the trees share no paths and no common
ancestor, so git reports every file on both sides as added or deleted.

**The rule: do not raise the pin until the delta has been read against this register** —
and never take an update from the console’s own button on a life-safety system.

**Licensing.** infra-TAK is **AGPL-3.0-or-later**. Running it internally unmodified needs
no CLA and triggers no source-offer obligation; §13 applies if we modify it *and* serve the
modified version over a network. Contributing code upstream needs the CLA (which covers
documentation too); a field report or issue does not.

---

## G. Keeping this document true

This register and `verify.yml`'s `drift` play are two halves of one thing. A deviation
that is added to the design without a line here, or a line here without a check, is how
the two quietly stop matching. The rule: **changing the architecture means changing both.**

*Prepared 2026-11-12. Upstream behaviour read from the infra-TAK v10.3.5-alpha
clone and the takserver-docker-5.6-RELEASE-22 bundle.*

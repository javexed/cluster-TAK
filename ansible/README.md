# infra-TAK deployment automation

Automates stages 1 to 5 of the post-Bicep runbook: verify the overlay, install
infra-TAK, deploy TAK Server in container mode against the managed database, and put
every node on the shared certificate store.

**It does not do the cluster conversion.** Splitting TAK into config / messaging / api /
plugins containers, NATS, Ignite TLS, HAProxy and `tak-coherence` is Phase 1 engineering,
and automating it before Phase 0 tests T2 and T4 have answered would be automating a guess.

```
ansible/
  site.yml                    run this
  ansible.cfg
  requirements.yml
  inventory/
    hosts.yml                 three hosts, primary + secondaries
    group_vars/all.yml        non-secret configuration
    group_vars/all.vault.yml.example   copy, fill, ansible-vault encrypt
  roles/
    preflight/                overlay, data disk, egress - fails loudly
    infratak/                 unattended install, pinned to a tested release
    takserver/                console API: config, provision, test, deploy, verify schema
    certstore/                shared Azure Files certificate store
    guarddog/                 deploy, and disable the monitors that do not apply here
  files/
    takserver-docker-5.6-RELEASE-22.zip   <- put the bundle here
```

## Run

```bash
ansible-galaxy collection install -r requirements.yml
cp inventory/group_vars/all.vault.yml.example inventory/group_vars/all.vault.yml
# fill it in, then:
ansible-vault encrypt inventory/group_vars/all.vault.yml

ansible-playbook site.yml --ask-vault-pass --check    # dry run first
ansible-playbook site.yml --ask-vault-pass
```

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

## Application Insights

Off by default. `enable_appinsights: true` plus `appinsights_connection_string` in
`all.vault.yml` attaches the Java agent to every TAK JVM.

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

**Drift.** infra-TAK owns the container environment and regenerates it. The role is
idempotent and `verify.yml` rechecks it, but assume an infra-TAK update can drop
instrumentation silently.

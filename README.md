# cluster-TAK

Infrastructure and configuration for a TAK estate on Azure or Proxmox, built on
[infra-TAK](https://github.com/takwerx/infra-TAK) (AGPL-3.0-or-later, takwerx).
Formerly `infra-TAK-deploy`: the old links redirect here.

**Two builds.** The single box: one VM, stock infra-TAK, TAK Server 5.8 native against an
external PostgreSQL 18 (Azure Database for PostgreSQL Flexible Server, or a database VM on
Proxmox), Guard Dog on, console update buttons usable. And a **TAK cluster**: several members
behind two load balancers, a management VM with the Cluster operations site, and on
Proxmox a Patroni database and an observability VM. On Proxmox the scripts build the cluster
end to end (`iac/proxmox/README.md`, "Building a cluster"); its parts are lab-tested (design and
results in `docs/cluster-ops-design.md`). It needs infra-TAK with cluster support, which
`configure.sh` asks for: Guard Dog standing down on the managed-externally marker
(`gd_tak_managed_externally`). It offers branch
[`upstream/tak-managed-externally-dev`](https://github.com/javexed/infra-TAK/tree/upstream/tak-managed-externally-dev)
of `javexed/infra-TAK`, that one change on a current infra-TAK, until upstream has it. The Azure cluster (`main.cluster.example.bicepparam`) is written but
has not been built.

## Layout

| Path | What it is |
|---|---|
| `iac/azure/` | Bicep. `main.standalone.example.bicepparam` builds its own VNet and references nothing outside the resource group — use it to prove the build first; `main.basic.example.bicepparam` is the single box into an existing spoke; `main.cluster.example.bicepparam` is the cluster. Copy one to `main.local.bicepparam` (gitignored) or let `configure.sh` write it. |
| `iac/proxmox/` | OpenTofu. Two VMs - the TAK host and its own PostgreSQL server. |
| `ansible/` | Host configuration. `site.yml` builds, `verify.yml` checks for drift. |
| `docs/` | Five live documents - plan, runbook, deviation register, backlog, pin review - indexed in [docs/README.md](docs/README.md). |

## Two repositories

| Repo | What it holds |
|---|---|
| **`cluster-TAK`** (this one) | Everything that builds and configures the estate: `iac/`, `ansible/`, `docs/`. No upstream code. |
| **[`takwerx/infra-TAK`](https://github.com/takwerx/infra-TAK)** | Upstream, on GitHub. What actually installs and runs TAK Server. We mirror it to pin a tag and to hold any patch, but we do not edit it in place. |

They are deliberately separate. This repo deviates from upstream through **configuration**,
never by editing upstream code, so it has no patch set and nothing to rebase. When a patch
does become necessary it lives in `infra-TAK`, not here.

### Branch convention in the mirror

| Branch | What it is |
|---|---|
| `main` | Untouched mirror of upstream. Never commit here, so `git merge --ff-only` always works. |
| `patch/<topic>` | One patch, one branch, cut from the upstream tag. The branch a pull request comes from. Deleted when upstream takes it. |

There is **no standing integration branch**. With no patches there is nothing to
integrate, and a branch created ahead of need is drift waiting to happen — the same
argument that says don't fork before you have a patch. With exactly one patch, deploy from
that `patch/*` branch. If two ever need to be live at once, make the integration branch
*then*, named for the tag it was built on.

Submitting upstream means a pull request against `takwerx/infra-TAK` from a fork of it,
created at pull-request time from the `patch/*` branch. It is not a second thing to
maintain.

### How the two repos are connected

By reference, not by history. `infratak_version` in
`ansible/inventory/group_vars/all/10-defaults.yml` names the upstream tag the host clones at deploy
time, and the `infratak` role refuses to run if the console reports a different version.
Once we deploy patched code that variable points at a branch rather than an upstream tag —
and a branch is a moving target. **Tag the commit you deployed** (`<org>-YYYY.MM.DD`) and pin
to the tag, so "what is on the box" is always an immutable name rather than wherever the
branch has since moved to.

**AGPL obligation.** infra-TAK is AGPL-3.0-or-later. Running a *patched* console that
users reach over the network obliges us (§13) to offer those users the corresponding
source - in practice, keep each deployed `patch/*` branch and its tag published where
they can get it.

Patched builds still report **upstream's** version string, so the role's version check keeps
working — unless a patch edits the version constant. If one ever does, say so in the patch
branch.

**To move to a newer upstream release:** fetch it into the mirror, diff the tags, rebase
any `patch/*` branches onto the new one, bump `infratak_version`, run `verify.yml`. With no
patches the first three steps are just the diff. The failure mode is not a merge conflict,
it is silent re-assertion, which is what `verify.yml` is for.

## Two platforms

Azure and Proxmox build the same thing: an Ubuntu host running infra-TAK with TAK Server
installed natively against an **external** PostgreSQL 18 database. The Proxmox build runs
its own database VM rather than infra-TAK's bundled `takserver_db` container precisely so
that the install path is identical on both — one path to verify, one set of Ansible logic.

The PostgreSQL major follows the TAK package: 18 for 5.8, 15 for 5.7 (`tak_pg_majors` in
`10-defaults.yml`, read from the package's file name). On Azure, set the matching
PostgreSQL version when you build. infra-TAK's 5.8 update does not upgrade an external
database: it refuses to start until the server already reports 18. So moving an existing
install from 5.7 to 5.8 is two steps — upgrade the database server to 18 in place, then
run infra-TAK's update. Re-running `site.yml` with the new package stops rather than
install a second, empty PostgreSQL. (In `two_server` infra-TAK owns Server One and
migrates it itself.)

`ansible/upgrade.yml` does the whole upgrade on a single TAK host (Proxmox): snapshot both
VMs, point the package names in `90-site.yml` at the new release, then run
`ansible-playbook upgrade.yml -e upgrade_confirm=true` and `verify.yml`. It counts TAK's
missions, users, feeds and stored CoT before and after, and fails if any table lost rows.

On Proxmox the TAK host can run **AlmaLinux 9** instead (`tak_os = "almalinux9"`, asked by
`configure.sh`). infra-TAK supports the EL9 family with dnf, firewalld and SELinux
enforcing; TAK Server then installs from the `.rpm`, which goes in `ansible/files/` next to
the `.deb`. The database VM stays on Ubuntu.

The split is by layer, not by cloud. `ansible/` is shared; `platform: azure|proxmox` in
`inventory/group_vars/all/90-site.yml` gates the only two roles that differ (`certstore`, Azure
Files only; `postgres`, Proxmox only).

```bash
./configure.sh            # asks which platform, then hands over to it
./configure.sh azure      # skip the question
```

The top-level script also sets `platform:` in the Ansible variables, so the choice is made
once and the two halves cannot disagree.

Once the infrastructure is up, `provision.sh` runs the Ansible stages one at a time:

```bash
./provision.sh            # regenerate the inventory, then ask which stage - suggesting the next
./provision.sh preflight  # or name it: preflight, infratak, takserver, guarddog, all, secrets
```

It works from Git Bash too. With no `ansible-playbook` on the machine it copies `ansible/` to the
TAK host and runs it there against itself; from WSL, Linux or macOS it runs locally over SSH.

See [`iac/proxmox/README.md`](iac/proxmox/README.md) for that path. The rest of this
document is the Azure build.

## Deploy

The default is to deploy **into an existing spoke** whose network belongs to somebody else:
no VNet, no subnets, no NSGs and no route table are created. `configure.sh` can instead
build a VNet of its own, numbered 192.168.1.0/24 by default.

Names follow `<org>-<env>-<project>-<region code>-<resource type>`, so a deployment looks
like this. Nothing here is a default you can use as-is — `configure.sh` asks for every
part, and the example parameter files carry `ORG` placeholders.

| | |
|---|---|
| Subscription | the one `configure.sh` picked, recorded in `.configure.answers` |
| Resources | `ORG-DEV-TAK-CC-RG` |
| Network | `ORG-DEV-SPOKE-CC-VNET` in `ORG-DEV-SPOKENET-CC-RG` |
| Host subnet | `ORG-DEV-TAK` — holds the host and the private endpoints |
| Database subnet | `ORG-DEV-TAK-DB` — delegated to `Microsoft.DBforPostgreSQL/flexibleServers` |

### Before the first run

1. **Permissions.** The deploying identity needs
   `Microsoft.Network/virtualNetworks/subnets/join/action` on **both** subnets, and
   Contributor on the resource group. Whoever operates the estate needs **Key Vault
   Secrets Officer** on the vault the deployment creates — the template assigns nobody.
2. **The TAK Server bundle.** Not in git. Put `takserver_5.8-RELEASE105_all.deb`, the
   GPG key and `deb_policy.pol` in `ansible/files/`.
3. **DNS.** Private zones are centrally managed and manual, so the deployment creates
   none. `./deploy.sh` prints the endpoint addresses to request at the end.
4. **`dockerPoolBase`** (`10.41.0.0/16`) must be clear in IPAM — everywhere the host
   needs to reach, not just on the spoke. An overlap here fails silently, months later.

### Run it

```bash
git clone <this repository>
cd cluster-TAK/iac/azure

# Optional: build a parameter file by answering questions instead of editing one.
./configure.sh

# Dry run. Needs no password and no write access.
./deploy.sh --what-if

# For real - which runs the what-if again, prints it, and waits for a yes before
# creating anything. It asks for the database password and will not deploy until you
# confirm you have saved it - Azure never shows it back.
./deploy.sh

# Unattended. --yes is the only form that deploys without asking, and the environment
# is the only form of the password that needs no terminal. Never an argument: that
# would be readable in the process list.
TAK_PG_ADMIN_PASSWORD='...' ./deploy.sh --yes
```

`configure.sh` asks what you are building, where it goes, whether to use existing subnets
or create a VNet, who owns DNS, and how devices arrive — then writes
`main.generated.bicepparam` and checks that it compiles. **With the Azure CLI logged in it
also reads the subnets you point it at** and reports the four things that otherwise turn a
deployment into a 20-minute failure: whether the database subnet is delegated to
`flexibleServers` (which decides `pgNetworkMode` for you), whether the host subnet can hold
private endpoints, whether the host address is free, and whether a route table and NSG are
attached. Re-running offers your previous answers as defaults.

The vault is created by this deployment, so it cannot supply the database password on the
first run; `deploy.sh` stores it as `tak-pg-admin` afterwards. Flexible Server wants
8-128 characters, three of four character classes, and not containing the administrator login.

Then the host:

```bash
cd ../../ansible                                 # from iac/azure
ansible-playbook site.yml --ask-vault-pass      # build
ansible-playbook verify.yml --ask-vault-pass    # check, any time after
```

`docs/post-deploy-runbook.md` is the manual procedure the Ansible was built from, and the thing to work from when a stage fails. It was verified against an older pin (infra-TAK v10.3.5-alpha, TAK 5.6 container bundle) - re-check each step against the current pin before relying on it.

On the schema: **v10.4.7 already gates this.** TAK 5.8 against a managed database used to
fail at migration V7 and still print DEPLOYMENT COMPLETE; the pinned release reads
`schema_version` back from the database, refuses to start TAK, and names the
`azure.extensions` allow-list as the likely cause. `verify.yml`'s table count is a second
pair of eyes on that gate, not the only one — worth keeping, but do not describe it as the
only thing standing between you and a schemaless server.

## Switches worth knowing about

- **`clusterMode` (Bicep) / `cluster_mode` (Ansible)** — `false` builds the single box;
  `true` brings back the overlay, the peer list, the per-host Docker ranges and the
  cluster drift register. The two must agree.
- **`pgNetworkMode`** — `vnetInjection` here, because the DB subnet is already
  delegated and injection uses a server-specific DNS zone that Azure populates itself.
  `privateEndpoint` is the alternative for a non-delegated subnet. **Fixed at server
  creation; there is no conversion either way.**
- **`--create-rg` (deploy.sh)** - off unless `configure.sh` recorded a yes or the flag is
  passed. Creating a resource group needs Contributor on the *subscription*; groups are often
  pre-created for you under a platform team’s own naming and policy. `--no-create-rg` forces it off, `--yes` skips the
  confirmation for an unattended run.
- **`enableKeyVault` / `enableBlobEndpoint`** — both **`false`** on the basic build, and
  `configure.sh` asks. Nothing reads either one with a single host: the store Ansible
  reads is `99-vault.yml`, which `./provision.sh secrets` creates where Ansible runs; the blob endpoint is a hook for a
  backup job that does not exist. Each costs a private endpoint and a DNS record. The
  **cluster build needs the vault** — the hosts fetch the cluster SSH key from it, which
  is what stops any one host being special. The `takcerts` file share is created either
  way: Ansible mounts it over `/opt/tak/certs/files` as the off-box copy of the CA.
- **`createPrivateDnsZones`** — `false`. A VNet can be linked to only one zone of a
  given name, so creating duplicates of the central privatelink zones and linking them to
  the spoke fails outright. Set the `*DnsZoneId` params if the platform team hands ids
  across, and the endpoints register themselves.
- **`tak_db_mode` (Ansible)** — `external_db` (default): this repo builds the database
  (Flexible Server, or the Proxmox database VM) and infra-TAK connects to it. `two_server`:
  Proxmox only; infra-TAK installs tak.gov's `takserver-database` package on a bare database
  VM and owns it from then on. See `iac/proxmox/README.md`.
- **`ssl_mode` (Ansible)** — `self-signed` until an enterprise PKI certificate exists, then
  `custom`. An in-place switch. Never `fqdn`: that is the ACME path, and Caddy's ACME
  cannot validate a privately resolving name. **8089 is unaffected either way** — client
  certificate auth uses the TAK CA, not this setting.
- **`cluster_ops_site` (Ansible, cluster builds)** — `true`: the Cluster operations site on the
  management VM (`ansible/roles/cluster_ops_site`), at `https://<console name>/cluster/`. The
  runner's operations, one at a time, Nuthatch's hosts, problems and cluster diagram, and the
  Grafana and Nuthatch links, as a small app of its own behind the console's Caddy (infra-TAK's
  include folders). Sign-in is Authentik's, as the console's, when the deployment has it, and
  otherwise Caddy's basic auth: user `ops`, its password in
  `/etc/cluster-ops-site/ops.password` on the management VM (root, 0600). With a plain
  infra-TAK console it also serves the cluster's name for the members' 8446 and the monitoring
  sites, and sends a renewed web certificate to the members hourly: what the console of the
  infra-TAK cluster build did itself. It needs Caddy on the management VM (`web_cert_mode` not
  `self-signed`); without it there is no page, and operations are started by hand
  (`cluster-ops.yml`'s header). Anyone Authentik lets into the console can run every cluster
  operation: limit who that is in Authentik.
- **`cluster_alert_relay` (Ansible, cluster builds)** — `true` while the members' infra-TAK
  consoles are stopped (`infratak_member_console: false`): Guard Dog's and the cluster guard's
  alerts on each member go to a small forwarder on `127.0.0.1:5011` (systemd drop-ins set
  Guard Dog's `CONSOLE_PORT`; infra-TAK's files are unchanged) and on, with the member's own
  secret, over TLS to a relay on the management VM (port 5012, open to the members only), which
  sends them through the management console's Email Relay and SMS, each subject prefixed with
  the member's name. `guarddog_alert_email` becomes that console's alert recipient when
  it has none; without either, nobody gets the alerts. See
  `docs/cluster-guard.md`, "Alerts".
- **No load balancer, no Private Link Service.** Field devices reach the spoke directly.
  The LB only ever existed because a PLS requires a Standard LB frontend; `enableLoadBalancer`
  and `enablePrivateLink` are both false.

## What this repo deliberately does not contain

- **The TAK Server bundle.** Government-furnished software from tak.gov, not ours to
  redistribute. `.gitignore` keeps it out; fetch it and drop it in `ansible/files/`.
- **Credentials of any kind.** The database admin password is asked for at deploy time, or
  taken from `TAK_PG_ADMIN_PASSWORD`, and recorded in the `ansible-vault` file before the
  deployment runs - plus Key Vault afterwards when there is one. Ansible secrets live in
  that same uncommitted vault file, which on the basic build is the only secret store.
- **A fork of infra-TAK.** There is no patch set and nothing to rebase. What this repo
  carries is configuration and layout upstream does not know about, and the failure mode
  is not a merge conflict — it is silent re-assertion. That is what `verify.yml` exists
  for, and the live deviations are §6 of the deployment plan.

## Site values

Nothing in this repository carries a real address, hostname, subscription id or admin
login. Anything site-specific is either asked for by `configure.sh` or lives in a file
that is gitignored, with a committed `.example` beside it:

| Gitignored | Example to copy |
|---|---|
| `ansible/inventory/group_vars/all/90-site.yml` | `90-site.yml.example` |
| `ansible/inventory/group_vars/all/99-vault.yml` | `99-vault.yml.example` |
| `ansible/inventory/hosts.yml`, `hosts.cluster.yml` | `hosts.yml.example`, `hosts.cluster.yml.example` |
| `iac/azure/main.local.bicepparam` | `main.basic.example.bicepparam` |

`group_vars/all/` loads in name order, so `10-defaults.yml` is this repo's defaults,
`90-site.yml` is yours and wins, and `99-vault.yml` is the `ansible-vault` file. Pull a
newer version of this repo and your site values are untouched.

### The leak gate

`scripts/leak-scan.sh` keeps secrets and private addresses out of the repository: run
`scripts/install-hooks.sh` once in each clone and it checks what is staged before a commit and
what a push adds before it leaves; `ci/check.sh` and the GitHub workflow run it again. Examples
use addresses from RFC 5737 (`192.0.2.0/24`). The only private addresses it lets through are
this repository's own defaults, listed in the script: the Azure templates' VNet plan
(`192.168.1.0/24`, explained in `iac/azure/main.bicep`), the Docker and overlay networks.
A maintainer's own names (hosts, domains) come from a list outside the repository, as the
script explains.

## Licence

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT) at your option.

This repository contains no upstream code. [infra-TAK](https://github.com/takwerx/infra-TAK)
is AGPL-3.0-or-later and stays under its own licence; the host clones it at deploy time
rather than vendoring it here. TAK Server itself is government-furnished software from
tak.gov under its own terms, and is not redistributed here either.

TAK is a trademark of its owners; this project is not affiliated with tak.gov, the TAK
Product Center or takwerx.

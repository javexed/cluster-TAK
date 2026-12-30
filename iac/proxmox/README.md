# Proxmox

Two VMs: the TAK host and a PostgreSQL server. Or a TAK cluster: several TAK hosts, two load
balancers, a management VM and optionally an observability VM, with one database VM or a
Patroni cluster (see [Building a cluster](#building-a-cluster)).

The database is a separate VM rather than infra-TAK's bundled `takserver_db` container,
so this build installs TAK Server **exactly the way the Azure one does** — native `.deb`
against an external database. One install path to verify instead of two, and one set of
Ansible logic for both platforms.

`configure.sh` also offers **two server** (`tak_db_mode: two_server`): the database VM is
left bare apart from SSH, and infra-TAK installs tak.gov's `takserver-database` package on it
itself, the console's "Two server" mode. The console then owns that database: its TLS,
firewall, health agent and the 5.8 PostgreSQL migration. It needs the `takserver-core` and
`takserver-database` `.deb`s in `ansible/files/` instead of the full package, and a single
TAK host. Ansible gives the console SSH to the database VM by adding the console's own key
to the admin account there, and checks the database package's signature, which infra-TAK
does not.

This directory only creates the machines. Everything on them is `ansible/`, which does
not care that they are Proxmox guests.

## What you need first

- A Proxmox node, and an **API token** with `PVEVMAdmin` on `/vms`, and on the storage
  you point this at `Datastore.AllocateSpace`, `Datastore.AllocateTemplate` (image
  download and snippet upload) and `Datastore.Audit`. Add `Sys.Audit` on the node and, on
  PVE 8+, `SDN.Use` on the bridge's zone. Datacenter → Permissions → API Tokens. A token
  without these fails the first `apply` with a 403.
- **An SSH key loaded in `ssh-agent`** that can log in to the node as root. The provider
  uploads the cloud-init snippets over SSH (`versions.tf`), not through the API, and
  without an agent that step fails with an "ssh agent" error.
- A datastore with the **Snippets** content type enabled. The default `local` does not
  have it, and the failure when it is missing is obscure. Datacenter → Storage → edit →
  Content → tick Snippets.
- Addresses for both VMs on a segment the TAK clients can reach.

## Run it

```bash
# From the repository root: asks the questions and writes terraform.tfvars for you.
./configure.sh proxmox

# Or by hand:
cd iac/proxmox
cp terraform.tfvars.example terraform.tfvars   # then edit
export TF_VAR_pve_api_token='takdeploy@pve!tofu=<uuid>'

tofu init
tofu plan
tofu apply
```

`tofu` or `terraform` — the configuration is plain HCL and works with either. OpenTofu is
the default here because it is MPL-2.0; Terraform moved to the BUSL.

Then hand the machines to Ansible:

```bash
cd ../..
./ansible/inventory-from-outputs.sh proxmox   # hosts.yml + 91-infra.yml (pg_host, docker_pool_base)
cd ansible
# set platform: proxmox in inventory/group_vars/all/90-site.yml
ansible-playbook site.yml --ask-vault-pass
```

## What differs from the Azure build

| | Azure | Proxmox |
|---|---|---|
| Database | Flexible Server, VNet-injected | A VM, built by the `postgres` role |
| Database TLS | Microsoft's certificate, `verify-full` possible | Self-signed snakeoil, so `sslmode=require` |
| Certificate store | Azure Files over SMB | Local disk — one host, nothing to share |
| Secrets | Key Vault | `ansible-vault` |
| Monitoring | App Insights available | A cluster: Nuthatch on the management VM, Grafana on its own VM |
| Service DNS | Private DNS zone or central | Whatever your resolvers already do |

The database TLS difference is the one with teeth: the traffic is encrypted but the
server is not authenticated, so a man in the middle on that segment is not detected.
It is fine for a lab. If this ever carries live traffic, put an enterprise PKI certificate on
the database VM and move the client to `verify-full`.

## Building a cluster

From an empty Proxmox, with the TAK Server `.deb` in `ansible/files/`:

```bash
./configure.sh proxmox         # answer "a cluster" at 2b; writes terraform.tfvars and 90-site.yml
cd iac/proxmox && tofu init && tofu plan    # read the plan
tofu apply
cd ../..
./provision.sh secrets         # the vault, every password generated
./provision.sh all             # the inventory from tofu, then site.yml: the whole cluster
```

`configure.sh` asks for the cluster at **2b. TAK** (one TAK host, or a cluster):

- **the name devices use** (`tak_service_fqdn`; also on every member's server certificate);
- **how many TAK hosts** (three is the tested size), each one's address, VM ID and node
  (`tak_secondary_*`);
- **the two load balancers** (`lb_*`) and **the cluster's address** they share
  (`tak_lb_vip`), which devices connect to;
- **where infra-TAK comes from** (`infratak_repo`, `infratak_version`,
  `infratak_version_str`). A cluster needs infra-TAK with cluster support - Guard Dog standing
  down on the managed-externally marker (`gd_tak_managed_externally`), so the cluster guard
  runs each member - which the pinned release does not have yet. It offers branch
  `upstream/tak-managed-externally-dev` of
  [`javexed/infra-TAK`](https://github.com/javexed/infra-TAK/tree/upstream/tak-managed-externally-dev):
  that one change on a current infra-TAK. The answer is checked there and then with a shallow
  clone, and the infra-TAK role refuses a cluster on a clone without it. A single server keeps
  the pinned release.

`site.yml` checks the vault before it touches a VM and names every secret it would need and
cannot find. `provision.sh` can also run a cluster's stages one at a time (`database`,
`preflight`, `infratak`, `takserver`, `lab_dns`, `cluster`, `guarddog`, `monitoring`). After
`all`, `ansible/workstation.yml` puts the cluster's private names and the console's CA on the
computer you browse from (`ansible/README.md`).

## A cluster's management VM and observability VM

For a cluster, `./configure.sh` also asks for:

- **the management VM** (`mgmt_ip`, `<prefix>-mgmt`; always) - the infra-TAK console with its
  Cluster operations page, the runner that carries the operations out, and Nuthatch;
- **an observability VM** (`observability_ip`, `<prefix>-observability`), if "Observability
  (Grafana) on its own VM?" is answered yes - Grafana with VictoriaMetrics, VictoriaLogs and
  Tempo, which every cluster VM's OpenTelemetry Collector sends its metrics, logs and traces to.
  2 vCPU, 4 GB and a 60 GB disk by default (`observability_*`).
- **which CA signs the TAK Server certificates** (`tak_server_cert_signer`): the intermediate,
  infra-TAK's default, or the root. With the root, devices stay connected through an
  intermediate CA rotation and have 30 days to re-enrol. A running cluster changes it with the
  `ca-signer` cluster operation.

Single and two server builds are not asked these, and have no management or observability VM. See
`docs/cluster-ops-design.md`, "The management VM".

## The TAK cluster, and adding or removing a member

With `cluster_mode` on, `site.yml` ends with one running cluster: infra-TAK installs TAK on
every member, then stage 6 (`roles/tak_cluster`, `--tags cluster`) joins them - the VXLAN
overlay between them, one CA with server certificates that name the cluster, a NATS server
and an Ignite server on each member, TAK's cluster settings, Guard Dog's cluster monitors -
and `roles/tak_lb` puts HAProxy and keepalived on the load balancer VMs, with the cluster's
address (`tak_lb_vip`). Running `site.yml` again on a running cluster changes nothing and
restarts nothing.

**Adding a member:** its address in `tak_secondary_ips` (and an ID in `tak_secondary_vm_ids`),
`tofu plan` (only the new VM and its cloud-init file are added), `tofu apply`,
`inventory-from-outputs.sh`, then `site.yml`. The new member is installed, joins while the
others keep serving (they reload their overlay peers and NATS routes; nothing of theirs
restarts), and only then do the load balancers send it clients. The database's access list,
monitoring and the management VM's runner follow the inventory in the same run.

**Removing one** (a secondary; never the primary):

```bash
cd ansible
ansible-playbook cluster-member-remove.yml -e member=<prefix>-host-N --ask-vault-pass
```

The load balancers drop it, it drains (its clients reconnect to the others through the
cluster's address), and the others stop counting it. Then take its address out of
`tak_secondary_ips` (the plan must destroy only that VM and its cloud-init file), apply,
`inventory-from-outputs.sh`, and `site.yml`.

Keep the number of members odd where you can: Guard Dog's quorum and grid checks treat an
exact half as no majority.

## A highly available database (Patroni)

`./configure.sh` asks for one database VM or a Patroni cluster, and for a cluster how
many database VMs. The postgres role then runs PostgreSQL on all of them under Patroni,
with etcd deciding who leads:

- **three database VMs** - each runs PostgreSQL and etcd (`pg_replica_ips`);
- **two database VMs and a witness** - the witness (`pg_witness_ip`) is a small VM that
  runs only etcd, the third vote. It only adds fault tolerance on a machine that fails
  separately from the two database VMs; on the same Proxmox node as one of them, losing
  that node still stops writes.

The role refuses an even number of etcd members. The first VM's existing data is taken
over in place; the others are copied from the leader. Synchronous mode: each commit
waits for one standby, so a failover loses nothing that was acknowledged, and with no
standby left the leader carries on alone.

TAK connects to `pg_address`, a floating address that `vip-manager` (`vip-manager2`
from the PostgreSQL apt repository) keeps on whichever member holds Patroni's leader key
in etcd (`patroni_vip_manager: true`, which configure.sh sets). With something else
routing that address to the leader - HAProxy checking each member's `:8008/primary` -
leave it false. The load balancers (`tak_lb`) are let in to PostgreSQL and Patroni's API
by themselves; anything else routing to the leader goes in `postgres_extra_allowed_hosts`.

Measured in the lab (TAK on three hosts; three database VMs, and two plus a witness): a
planned `patronictl switchover` stops writes for about 2 seconds through vip-manager and
about 5 through HAProxy; a leader that dies without warning, for about 35 (Patroni's
30-second lock, then the election). TAK queues CoT for
the database meanwhile and loses none; mission changes made in the gap fail, and the
client sees the error. A failed standby costs nothing.

With only two Proxmox nodes, one node holds two of the three members. Losing that node
stops writes - the remaining member stays read-only rather than risk two leaders - until
one of the others is back. Production needs a third machine, even a small one, for the
third member.

`upgrade.yml` moves a Patroni cluster to a new PostgreSQL major as part of a TAK
upgrade: Patroni stops (standbys first), `pg_upgrade` copies the leader's data into a
cluster of the new major, Patroni's state in etcd is cleared and Patroni starts the
leader on the new major, and the standbys are copied from it afresh. The old major's data
stays on every member, stopped; on the leader it is the way back.

## Gotchas worth knowing before you hit them

- **The guest agent is required.** `tofu apply` waits for the VM to report an address.
  cloud-init installs `qemu-guest-agent`; if you swap the image for one without it, the
  apply hangs for ten minutes and then fails.
- **The data disks are `scsi1`.** cloud-init finds them by PCI path and falls back to
  `/dev/sdb`. If you add disks in a different order, fix the path in the templates.
- **`ignore_changes = [disk[0].file_id]`** is deliberate. Ubuntu republishes `current`
  constantly, so without it a routine `plan` wants to rebuild both VMs.

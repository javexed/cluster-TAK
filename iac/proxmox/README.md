# Proxmox

Two VMs: the TAK host and a PostgreSQL server.

The database is a separate VM rather than infra-TAK's bundled `takserver_db` container,
so this build installs TAK Server **exactly the way the Azure one does** — native `.deb`
against an external database. One install path to verify instead of two, and one set of
Ansible logic for both platforms.

This directory only creates the machines. Everything on them is `ansible/`, which does
not care that they are Proxmox guests.

## What you need first

- A Proxmox node, and an **API token** with `PVEVMAdmin` on `/vms` and
  `Datastore.AllocateSpace` on the storage you point this at.
  Datacenter → Permissions → API Tokens.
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
tofu output -raw ansible_inventory > ../../ansible/inventory/hosts.yml
cd ../../ansible
# set platform: proxmox and pg_host: <the pg_ip> in inventory/group_vars/all.yml
ansible-playbook site.yml --ask-vault-pass
```

## What differs from the Azure build

| | Azure | Proxmox |
|---|---|---|
| Database | Flexible Server, VNet-injected | A VM, built by the `postgres` role |
| Database TLS | Microsoft's certificate, `verify-full` possible | Self-signed snakeoil, so `sslmode=require` |
| Certificate store | Azure Files over SMB | Local disk — one host, nothing to share |
| Secrets | Key Vault | `ansible-vault` |
| Monitoring | App Insights available | Not wired up |
| Service DNS | Private DNS zone or central | Whatever your resolvers already do |

The database TLS difference is the one with teeth: the traffic is encrypted but the
server is not authenticated, so a man in the middle on that segment is not detected.
It is fine for a lab. If this ever carries live traffic, put an enterprise PKI certificate on
the database VM and move the client to `verify-full`.

## Gotchas worth knowing before you hit them

- **The guest agent is required.** `tofu apply` waits for the VM to report an address.
  cloud-init installs `qemu-guest-agent`; if you swap the image for one without it, the
  apply hangs for ten minutes and then fails.
- **The data disks are `scsi1`.** cloud-init finds them by PCI path and falls back to
  `/dev/sdb`. If you add disks in a different order, fix the path in the templates.
- **`ignore_changes = [disk[0].file_id]`** is deliberate. Ubuntu republishes `current`
  constantly, so without it a routine `plan` wants to rebuild both VMs.

# Infrastructure

Two platforms, same result: an Ubuntu host running infra-TAK and TAK Server against an
external PostgreSQL 18 database.

| Directory | Platform | Tool |
|---|---|---|
| [`azure/`](azure/) | Azure, into an existing spoke or a VNet it creates | Bicep |
| [`proxmox/`](proxmox/) | Proxmox, on-prem | OpenTofu / Terraform |

The split is by **layer, not by cloud**: everything above the machines is `ansible/`,
shared by both. Only one Ansible role differs between them — `certstore`, which mounts
an Azure Files share and does not run on Proxmox — and one extra role exists only for
Proxmox, `postgres`, which builds the database VM that Flexible Server replaces on Azure.

Set `platform: azure` or `platform: proxmox` in
`ansible/inventory/group_vars/all.yml`. It gates those two roles and nothing else — and
the top-level `./configure.sh` sets it for you, so the choice is made once.

## Adding a platform

Platforms are discovered, not hardcoded. The dispatcher globs `iac/*/platform.conf`, so a
new target is a new directory containing:

| File | What it does |
|---|---|
| `platform.conf` | `PLATFORM_ID`, `PLATFORM_LABEL`, `PLATFORM_CONFIGURE`, `PLATFORM_NEXT` |
| `configure.sh` | Asks its own questions and writes its own variables file |

Source `iac/lib/ask.sh` for the prompt helpers rather than reinventing them: they take a
variable *name*, which is what lets a saved answers file be offered as defaults on a
re-run. Nothing in the top-level script changes.

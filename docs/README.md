# Documentation

**Five live documents.** Each has a stable filename and states its own date inside.

| Read | When |
|---|---|
| [deployment-plan.md](deployment-plan.md) | What is being built and why: one VM, stock infra-TAK, TAK Server on the managed Flexible Server. Start here. |
| [post-deploy-runbook.md](post-deploy-runbook.md) | Everything between the deployment finishing and a working TAK Server. The manual procedure the Ansible automates, and what to work from when a stage fails. |
| [deviation-register.md](deviation-register.md) | What we do that upstream does not expect, what puts each one back, and the check behind it. Read before raising the infra-TAK pin or clicking anything in the console. |
| [backlog.md](backlog.md) | Work that is understood and deliberately not done, with what it would cost and what would make it worth doing. |
| [upstream-pin-review.md](upstream-pin-review.md) | Why the pin is `v10.4.7-alpha` and the three automation changes it needed. Replaced in place by the next pin review. |

The platform-specific detail lives next to the code it describes: [`iac/azure/`](../iac/azure/README.md),
[`iac/proxmox/`](../iac/proxmox/README.md), [`ansible/`](../ansible/README.md).

## The naming rule, because this got out of hand once

A living document has a **stable name** and states its own date inside. A record of a
point in time — a review, a delta, a response sent to someone — keeps its date in the
filename, and is removed once it is superseded rather than left beside what replaced it.

What produced the mess: each reissue of the plan and the runbook was written as a new
dated file next to the old one, so the directory grew a copy per revision and nothing said
which was current. Reissuing means editing the stable name; git holds the old text.

## What is not here

Fourteen dated records — the first deployment plan, the cluster-era runbook, the
high-availability design set, an information-security response — were removed when this
repository was prepared for publication. They were deliberately never de-identified, because
an anonymised record of a decision is no longer a record of it. They remain in the
originating repository's history, tagged `archive/docs-2026-11-27`.

The decisions that outlived them are in the live documents above: the high-availability
work is summarised in [backlog.md](backlog.md), and the mechanisms the cluster design
relied on are in [deviation-register.md](deviation-register.md).

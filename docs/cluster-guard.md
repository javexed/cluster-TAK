# The TAK cluster guard

`ansible/roles/tak_cluster_guard`, on every member of a cluster (`cluster_mode`). It keeps a member
running as part of the cluster and tells the load balancers whether to send it clients. Each
member judges and acts on itself only.

## Why it is cluster-TAK's, not infra-TAK's

infra-TAK runs one TAK Server per box, and its Guard Dog watches that one. A cluster member is
different: TAK's components run as their own units in a set order, and a member can be up,
listening and green to every single-server check while it is cut off from the cluster or
delivers nothing. Upstream infra-TAK takes no cluster logic. It offers one generic hook instead:
the marker file `/etc/infratak/tak-managed-externally` (`tasks/infratak_managed_marker.yml`).
While it is there, the console refuses single-host TAK changes and Update Now, and Guard Dog's TAK
checks (process, 8089, OOM, boot recovery) and its `/health` stand down. Everything that knows
about the cluster is here, installed beside a stock infra-TAK. Guard Dog keeps its host checks
(disk, network, certificates and the rest).

The marker is a signal, not a guarantee against the console's own background repairs (the 8446
certificate, the Authentik deploy after an update, the LDAP recycle, the session and CoreConfig
repairs): those act on the one host they run on. So the console is not left running on a member
(`infratak_member_console: false`, `tasks/member_console.yml`). It installs TAK Server and Guard
Dog, then stops, and runs again only for `infratak-upgrade.yml` and `upgrade.yml`'s TAK update.
Its daily restart timer stops with it: it would start a stopped console again.

Building a cluster by hand on plain infra-TAK, without cluster-TAK, is not something this
supports.

## What it installs

| Path | What |
| --- | --- |
| `/opt/tak-cluster-guard/lib.sh` | shared functions: the member's components, ordered start and stop, alerts |
| `/opt/tak-cluster-guard/start.sh` | the ordered start, the drain, `takserver.service`'s skip |
| `/opt/tak-cluster-guard/watch.sh` | the checks, every 20 s |
| `/opt/tak-cluster-guard/canary.py` | the delivery canary |
| `/opt/tak-cluster-guard/health.py` | `/health` and `/cluster` on `tak_cluster_guard_port` (8098) |
| `/etc/tak-cluster-guard/cluster.json` | the member's role, components, Ignite unit, every member's NATS (written by `roles/tak_cluster`) |
| `/etc/tak-cluster-guard/guard.env` | the port, the canary folder, the alert address |
| `/etc/tak-cluster-guard/canary/` | the canary's certificate (`cluster-guarddog-canary.yml`), root only |
| `/var/lib/tak-cluster-guard/` | the watch's state (`cluster-state.json`), counters, the canary's state |
| `/var/log/tak-cluster-guard/restarts.log` | every drain, restart and alert, one line each (also in the journal, tag `tak-cluster-guard`) |

Units: `tak-cluster-guard-start.service` (at boot), `tak-cluster-guard-watch.timer`,
`tak-cluster-guard-canary.service`, `tak-cluster-guard-health.service`; drop-ins
`takserver.service.d/tak-cluster-guard.conf` (`takserver.service` skips itself on a member) and
`session-.scope.d/tak-cluster-guard-drain.conf` (TAK's login sessions stop after the drain at
shutdown).

## What it does

**The start.** `takserver.service` starts config, messaging and API at once, and a config service
on every member, so on a member it skips itself. The guard's start runs this host's Ignite server
first, then config where the member runs it, and the rest once config serves. A member without
config waits for the primary's 8443. At shutdown the start unit stops first: `/health` answers 503
and it waits `drain_seconds` (10) while TAK still serves, so the load balancers move the clients
away.

**The watch** (every 20 s). It writes `cluster-state.json`; `/health` answers from it.

| Check | Signal | On failure |
| --- | --- | --- |
| Components | `takserver-messaging` failed; a component's JVM missing; 8089 not listening; a new heap `OutOfMemoryError` | start again after a failed start (20 min after boot); restart the member after 3 minutes missing (the API alone when only it is missing), 5 minutes without 8089, or at once on a heap OOM |
| Quorum | how many members' NATS servers accept a connection | under half, 2 checks: `/health` 503 (TAK keeps running), alert. Only with 3 or more members; none at all is a NATS outage, never a split |
| NATS link | messaging has an ESTABLISHED connection to a NATS server that accepts a new one | 2 checks: 503; 3 minutes: restart messaging |
| Ignite grid | this server's grid under half the members while this host reaches a majority and another member reports a bigger grid | 503 at once; 2 minutes: stop TAK here, restart the Ignite server, wait for it to join, start TAK |
| Users | the user file's digest against the other members' | alert only, after 3 minutes |
| Subscriptions | a new "Remote exception adding subscription" in messaging's log | 503 for that check |
| Delivery | the canary's CoT through this member's own 8089 | 2 misses: 503; 3 minutes while in the majority: restart the member. Other members' canaries missing for 3 minutes: alert only |

Restarts wait 15 minutes after boot and 10 after TAK started, 15 minutes apart, at most 3 a day,
and never while the member drains or is in the minority. A unit that is stopped (not failed) is a
planned stop, and is left alone. Alerts go through infra-TAK's email relay and SMS (Guard Dog's
senders, addressed by the console), and to the journal.

**`/health`** answers 503 when `takserver-messaging` is not active, 8089 or 8443 is not listening,
the messaging or API JVM is missing, a drain has begun, or the watch reports one of the failures
above or a restart under way. A missing or stale watch state never fails it: a watch that stopped
must not take every member out at once. **`/cluster`** publishes the watch's state without
secrets; the members read each other's (grid size, user-file digest, canary name), and
`verify.cluster.yml` and the monitoring checks read it too.

`tak_cluster_guard: false` stops the watch and the canary. The start and `/health` stay, because
the cluster needs them.

## Where it came from

The checks are the ones measured in the lab and first written as Guard Dog cluster features for
infra-TAK (the cluster mode, the cluster watch, the delivery canary), with the same thresholds.
The component checks replace Guard Dog's process, 8089 and OOM watches on a member. The canary's
CoT remark keeps its old name, so members on either version see each other's canaries during the
move.

## Moving a cluster built before the guard

`infratak-upgrade.yml` does it on a running cluster, a member at a time:

1. The first play installs the guard on every member. While the member's infra-TAK still has
   Guard Dog's cluster features (`scripts/guarddog/tak-cluster-watch.sh` in the console's folder), only the
   guard's `/health` runs (it reads Guard Dog's watch state meanwhile); that Guard Dog keeps
   starting and watching the member.
2. Each member's console moves to the pinned infra-TAK, Guard Dog is deployed from it, the marker
   is written, and the guard takes over: Guard Dog's old cluster units, drop-ins and files go, the
   guard's start (already satisfied by the running member, so nothing restarts) and watch start.
3. At the end the load balancers switch their health check to the guard's port.

`site.yml` does the same over two runs: the load balancers keep checking a member on Guard Dog's
8080 until the guard's health endpoint is there (`tak_cluster_lb_health_port`).

## Lab checks

- Healthy: every member's `/health` 200, `/cluster` `quorum_ok` and `delivery: "ok"`, `canary_seq`
  climbing, `delivery_peers_seen` equal to `delivery_peers`; `verify.cluster.yml` passes.
- One member's Ignite server killed: the grid heals or the rejoin restarts it; nothing lost.
- The primary cut off the overlay: it drains (minority), and after the heal the rejoin brings it
  back into the grid.

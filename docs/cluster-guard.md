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
| `/opt/tak-cluster-guard/alert_forward.py` | the alert forwarder, with `cluster_alert_relay` ([Alerts](#alerts)) |
| `/etc/tak-cluster-guard/alert-relay.{env,secret,crt}` | where `tcg_alert` sends, the member's secret for the relay (root, 0600), the relay's pinned certificate |
| `/etc/tak-cluster-guard/canary/` | the canary's certificate (`cluster-guarddog-canary.yml`), root only |
| `/var/lib/tak-cluster-guard/` | the watch's state (`cluster-state.json`), counters, the canary's state |
| `/run/tak-cluster-guard/` | the drain flag, the restart lock (gone after a reboot) |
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
away. The skip fails closed: on a host with a `cluster.json`, when it cannot tell whether the host
is a member (the guard's `lib.sh` missing, `python3` failing, `cluster.json` or CoreConfig
unreadable), `takserver.service` is skipped too.

**The watch** (every 20 s). It writes `cluster-state.json`; `/health` answers from it.

| Check | Signal | On failure |
| --- | --- | --- |
| Components | `takserver-messaging` failed; a component's JVM missing; 8089 or 8443 not listening; a new heap `OutOfMemoryError` | start again after a failed start (20 min after boot); restart the member after 3 minutes missing (the API alone when only it is missing), 5 minutes without 8089 (the API alone when only 8443 is closed), or at once on a heap OOM |
| Quorum | how many members' NATS servers accept a connection, this member's own included | under half (reachable × 2 < members), 2 checks: `/health` 503 (TAK keeps running), alert. Only with 3 or more members; none at all is a NATS outage, never a split. An even split (2 of 4) is neither half's minority: both keep serving, and neither restarts (a restart needs a majority) |
| NATS link | messaging has an ESTABLISHED connection to a NATS server that accepts a new one | 2 checks: 503; 3 minutes: restart messaging. No NATS server at all: alert, never a restart; the count starts again once NATS answers |
| Ignite grid | this server's grid under half the members while this host reaches a majority and another member reports a bigger grid | 503 at once; 2 minutes: stop TAK here, restart the Ignite server, wait for it to join, start TAK |
| Users | the user file's digest against the other members' | alert only, after 3 minutes |
| Subscriptions | new "Remote exception adding subscription" lines in messaging's log | in this check and the one before: 503 for that check (one check's lines alone are not enough). On most members at once: cluster-wide (below) |
| Delivery | the canary's CoT through this member's own 8089 | 2 misses: 503; 3 minutes (the canary's monotonic clock) while in the majority: restart the member. On most members at once: cluster-wide (below). Other members' canaries missing for 3 minutes: alert only |

**Cluster-wide faults.** Some causes are every member's at once: the canary's group taken from the
canary user (TAK copies users to every member), or an error of the whole Ignite grid. Judged on
each member alone they fail Subscriptions or Delivery everywhere, every member answers 503 (the
load balancers have nothing left), and three minutes later all restart, which mends nothing. So
the members publish what they see (`canary_misses`, `subscriptions_failing`) apart from their
verdict, and when most of the other members whose `/cluster` is fresh report the same failure (for
Delivery, two misses in a row there too; a member draining or restarting does not count), a member
does not fail `/health` for it and does not restart for it: it sets `delivery_cluster_wide` /
`subscriptions_cluster_wide` and alerts. That holds for 3 minutes after the others last reported
it, so a check in which their pages time out, or one message happens to get through, does not turn
it back into this member's own failure. When most of the others have missed one message, a second
may be about to follow: the member waits for it, at most 3 checks. The alert comes again only after
30 minutes without the fault. A single broken member, whose peers deliver, is drained and restarted
as before (up to 3 minutes later when a cluster-wide fault has just passed).

Restarts wait 15 minutes after boot and 10 after TAK started, 15 minutes apart, at most 3 a day,
and never while the member drains or is in the minority. One member at a time: while another
member's `/cluster` reports `restarting` or `draining`, a member waits and looks again at the next
check (logged once; an alert after 10 minutes of waiting). A drain older than an hour
(`draining_for`) was forgotten: the others no longer wait for it, and the drained member alerts that
it was never put back. Two members due at the same moment do not both go: each publishes that it is
about to restart (`claiming`), looks at the others again 6 seconds later (longer than a page may
take), and gives way to one already restarting, or to one also about to that `cluster.json` lists
before it. `/health` does not fail for a member that is only about to.

A restart counts as under way until 8089 and 8443 listen again, 10 minutes at most: messaging and
the API call every other TAK process while they start, and one stopped at that moment makes the
start fail (`Application run failed`, a JVM without its port). The guard makes such a start once
more, which can add to the 10 minutes. A member somebody else started (a reboot, an operation) reads as `restarting` too until it
serves, for 10 minutes at most. When the member is stopped or drained during the wait, the guard
leaves it alone; the planned stops (`start.sh stop-components`) end a restart of the guard's own
first. The alert comes from a check after the restart and says how it ended; it is tried
every 5 minutes for a day, until it gets out.

A heap OOM whose restart had to wait is remembered for 90 minutes; one of a JVM that somebody
restarted since is over. A unit that is stopped (not failed) is a planned stop, and is left alone,
except after a restart of the guard's own that was cut short between the stop and the start: the
next check starts the rest.

The restart bookkeeping fails safe. The lock is in `/run`, so a hard reset in the middle of a
restart does not leave it behind, and one older than the longest a restart may run (30 minutes)
is ignored and logged. The cooldown and the day's window run on seconds since boot (the wall
clock only across a reboot), so a clock step neither blocks restarts for good nor lets one
through early; a time "in the future" starts the cooldown or the window again from now. A counter
that cannot be read (a write that failed on a full disk truncates it) counts as a restart just
made, never as none; the day's count is then written anew with one restart left. While it cannot be
written, or a restart cannot be recorded, none is made: the guard alerts that it needs a person
instead of restarting every check. Alerts go through infra-TAK's email relay and SMS (Guard Dog's
senders, addressed by the console), and to the journal; on a cluster, through the management VM's
console (below).

## Alerts

Guard Dog's senders (`send-alert-email.sh`, `sms_send.py`) and the guard's `tcg_alert` POST to the
infra-TAK console on the host's loopback (`127.0.0.1:${CONSOLE_PORT:-5001}`), and the console sends
the alert through its Email Relay or SMS to its own recipient. A member's console is stopped
(`infratak_member_console: false`), so without more every member alert would be lost. With
`cluster_alert_relay` (on by default in a cluster whose member consoles are stopped and that has
the management console, `cluster_ops_console`) they go through the management VM instead
(`cluster-alert-relay.yml`, run by `site.yml`):

```
Guard Dog unit / tcg_alert ──POST 127.0.0.1:5011──▶ tak-cluster-alert-forward (member)
   ──TLS :5012, member name + secret──▶ cluster-alert-relay (management VM)
   ──POST 127.0.0.1:5001, as Guard Dog would there──▶ the management console ──▶ Email Relay / SMS
```

- **On each member**: `tak-cluster-alert-forward.service` (`/opt/tak-cluster-guard/alert_forward.py`,
  a dynamic user, plain HTTP on `127.0.0.1:cluster_alert_forward_port`, 5011) takes Guard Dog's two
  POSTs (`/api/guarddog/send-alert-email`, `/api/guarddog/send-sms`) from the loopback only, never
  through a proxy, and sends them on. Guard Dog's alert units get a drop-in,
  `<unit>.d/50-cluster-alert-relay.conf`, with `Environment=CONSOLE_PORT=5011` (the units are
  listed in `tak_cluster_guard_alert_units`); infra-TAK's files are not changed. A quiet window open
  on the member (`gd-quiet.sh`, which every planned restart, patch and upgrade here opens) holds its
  alerts in the forwarder, answered "held" as the console would: the management console knows only
  its own window. There is no closing check of what was held as the console makes for its own. The guard, and
  Guard Dog's watchers that keep an episode open until its alert got out, raise theirs again if the
  fault is still there (the guard every 5 minutes, also when the relay does not answer). Its senders try
  HTTPS first: the forwarder closes a TLS hello at once, so they fall back to HTTP straight away.
  `/etc/tak-cluster-guard/alert-relay.env` points `tcg_alert` there too, for the email and the text.
- **The member's secret**: `/etc/tak-cluster-guard/alert-relay.secret` (root, 0600), made once on
  the member and handed to the forwarder as a systemd credential. Only its SHA-256 leaves the
  member, into `/etc/cluster-ops-site/alert-relay-members.json` on the management VM (root:takopsweb,
  0640) with the address the member's connections to that VM come from (`cluster_alert_relay_source`
  in its inventory entry overrides it, for a member behind NAT). The tasks that touch either are `no_log`.
- **On the management VM**: `cluster-alert-relay.service`, part of the Cluster operations site
  (`roles/cluster_ops_site/files/site/alert_relay.py`, its user `takopsweb`), on its own TLS port,
  `cluster_alert_relay_port` (5012). Not behind the console's Caddy: Caddy runs only with a web
  domain (`web_cert_mode` not `self-signed`), and the members need the relay in every build. ufw
  opens the port to the members' addresses only (comment `cluster alert relay`; rules for another
  port or a member that left go, also in `cluster-member-remove.yml`); the members reach
  this VM at its inventory address, as the monitoring agents do (it is not on the members' TAK
  overlay). Its certificate is its own (`/etc/cluster-ops-site/alert-relay.crt`, for that address,
  ten years), not the console's, which the console renews or replaces: each member pins it and
  checks the address against it.
- **What the relay checks**: the member's name is in the members file, the request comes from that
  member's address, and the secret's hash matches; then that the body is Guard Dog's JSON (only
  `subject`, `body` and, for email, `to`, all strings, a subject; the `to` goes no further). Each
  member has its own rate limit (20 at once, then one every 30 s: `cluster_alert_relay_burst`,
  `cluster_alert_relay_refill`). At most 32 connections at once, none longer than 25 s. The subject gets the member's name first, from the
  members file (`[tak-2] ...`), inside the console's own limits.
- **What comes back**: the management console's answer as it came (success, suppressed, held by a
  quiet window, an error), so the member's senders log the outcome and write their delivery record
  (`/var/lib/takguard/alert_delivery`) as they do with a local console. A refusal by the relay (the
  secret, the rate limit), a management console that does not answer and a relay that does not are
  each a 502 with the reason: logged as "NOT SENT" and recorded as a failure (a 4xx would tell Guard
  Dog's text sender that SMS is not set up, and it records nothing). The waits nest inside Guard
  Dog's own (an email: 12 s for the console, 14 s for the relay, 15 s; a text: 7, 9, 10), and an
  alert the other end may already have is never sent again. When the relay comes up late in that wait
  and the console is slow, an alert can be recorded as not sent although it went; a watcher that
  retries then sends it twice.

The management console's recipient, Email Relay, SMS settings, pause and quiet windows decide for
every member's alerts. While that console has no recipient, `cluster-alert-relay.yml` saves
`guarddog_alert_email` there; one set in the console stays. With neither, nobody gets them, and the
playbook and `verify.cluster.yml` say so. Guard Dog's own SMS from a member is
sent only when that member has Guard Dog's `sms_send.sh` (the member console writes it when SMS is
saved there); the guard's texts go through the relay whenever the management console has SMS.
When a member's console is started for an infra-TAK step, its alerts still go through the relay.
`cluster-alert-relay.yml` ends by sending an alert with no subject through each member's forwarder:
the relay checks the member and refuses it ("no subject") before anything is sent, which proves the
way to the relay without mailing anyone; `verify.cluster.yml` does the same. A real alert's delivery
is the management console's test email. `cluster_alert_relay: false` removes the forwarders, drop-ins, secrets and
the relay again.

**`/health`** answers 503 when `takserver-messaging` is not active, 8089 or 8443 is not listening,
the messaging or API JVM is missing, a drain has begun, or the watch reports one of the failures
above or a restart under way. A missing or stale watch state never fails it: a watch that stopped
must not take every member out at once. **`/cluster`** publishes the watch's state without
secrets, with its `age` by this host's clock; the members read each other's (grid size,
user-file digest, canary name, what fails, a restart or a drain), and `verify.cluster.yml` and the
monitoring checks read it too. A state older than a minute is not published: the page says
`"stale": true` and only whether a restart is under way or a drain has begun (and when), and the other
members use nothing else from it.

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

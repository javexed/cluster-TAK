# Backlog

Work that is understood but deliberately not done. An entry here is a decision to defer,
not a reminder to tidy up: it says what the thing is, what it would cost, and what would
make it worth doing.

Entries leave when they are built or when they stop being plausible. Nothing here is
scheduled.

---

## Optional public IP for the standalone build

**Status:** deferred, 2026-11-27. Not needed for either current deployment.

**What it is.** A `enableHostPublicIp` parameter on the Azure template that attaches a
public IP to the TAK host's NIC, with the hosts NSG narrowed to a single administrative
source address.

**Why it would exist.** The standalone parameter set builds its own VNet — `192.168.1.0/24`,
no inbound path of any kind. The host comes up and Ansible cannot reach it, so the
configuration half of the build has nowhere to run. Today that is solved outside the
template; this would make the standalone build self-sufficient for someone starting from
nothing.

**Cost.** A static Standard public IP is roughly $4/month. The address is the cheap part.

**Why it is not the default, and should be hard to turn on by accident.** A TAK server
with a public address is a real exposure: 8089 is the client-certificate port, 8446 the
enrolment endpoint, and 5001 the console. Even with the NSG narrowed to one source, the
blast radius of a mistyped prefix is the whole estate. If this is built:

- it must be **impossible to set when deploying into existing subnets** — a public IP on a
  platform-owned spoke is somebody else's incident, not ours;
- the NSG rule must take an explicit single address, never a default and never a prefix
  wider than /32;
- the template should emit the address in its outputs so there is no doubt it exists.

**What would make it worth doing.** Somebody standing this up from scratch with no other
inbound path, or a throwaway lab. Neither is true for the estate this was written for.

---

## Multi-host testing

**Status:** deferred with the high-availability work, 2026-11-25.

**What it is.** A two-VM lab that answers one question: does an Apache Ignite grid form
and stay formed between TAK Server instances on separate hosts, across an overlay network?
Two throwaway VMs, a test pack, and a result.

**Why it would exist.** Every multi-host design rests on that one premise. If the grid does
not form reliably across the overlay, the active-active work is not a hard problem — it is
the wrong problem, and the single box plus a short restart window is the honest answer. The
lab is cheap compared with discovering it at the end.

**Cost.** Two VMs for a day or two, and the test pack to drive them. No change to anything
deployed: nothing in the live estate depends on the result either way.

**What would make it worth doing.** A restart window that stops being acceptable — the
single-box build costs a 2-4 minute outage every time TAK Server restarts, and that is
fine at twenty devices and arguable at two hundred. Run the lab *before* committing to a
multi-host design, not after.

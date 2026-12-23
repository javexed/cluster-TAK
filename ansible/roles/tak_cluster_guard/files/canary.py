#!/usr/bin/env python3
"""The TAK cluster guard's delivery canary on a cluster member (tak-cluster-guard-canary.service).
Managed by cluster-TAK (roles/tak_cluster_guard).

Does a CoT message sent to this member reach a client of this member? Every other cluster check
tests something next to delivery (processes, ports, NATS, the Ignite topology, log lines). A
member can pass all of them and deliver nothing, not even between two clients on itself.
Measured: one member's Ignite server halted itself (segmentation) and systemd restarted it; from then on
the clients of two members received nothing, while /health, quorum, NATS and the grid stayed
green and the load balancers kept sending them new clients.

So this keeps two mutual-TLS connections, A and B, open to this member's own 8089, with a
certificate that the deployment issues (cluster-guarddog-canary.yml; in TCG_CANARY_DIR,
/etc/tak-cluster-guard/canary: client.pem, client.key, ca.pem).
Its TAK group should be its own, so no real user ever sees these messages. Without those three
files it does nothing.

Every --interval seconds (20) A sends a position report: a fixed uid per connection, a 30 s
stale time (TAK keeps one entry per uid, so nothing piles up), and in the remarks this run and a
sequence number. B must receive it within --deadline seconds (5). The verdict, the misses in
a row and since when they have lasted go to /var/lib/tak-cluster-guard/canary-state.json, which
watch.sh reads and acts on. How long they have lasted ("missed_for") is measured on the monotonic
clock, so a step of the wall clock neither starts nor holds back a restart.

It also records the other members' canaries it receives (their certificate's name, from the uid)
in the last 60 s: delivery between members. A connection that cannot be made is "unconnected",
not a miss: the watch's component checks already own a member that does not answer.

One thread: each TLS connection is read and written by the same thread, never by two at once
(OpenSSL corrupts the records: "bad record mac").

Standard library only.
"""
import argparse
import json
import os
import re
import select
import socket
import ssl
import sys
import time
import uuid

CERT_DIR = os.environ.get('TCG_CANARY_DIR', '/etc/tak-cluster-guard/canary')
STATE = os.path.join(os.environ.get('TCG_STATE', '/var/lib/tak-cluster-guard'), 'canary-state.json')
EVENT_END = b'</event>'
# The remark keeps the name it had in Guard Dog's canary, so members on either version see each
# other's canaries while a cluster moves from one to the other.
REMARK_RE = re.compile(rb'takguard-canary run=([0-9a-f]+) seq=(\d+)')
UID_RE = re.compile(rb'<event\b[^>]*\buid="([A-Za-z0-9._-]+)-([ab])"')
NAME_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')


def iso(t):
    return time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(t)) + 'Z'


def cot(uid, run, seq, stale):
    t = time.time()
    return (f'<event version="2.0" uid="{uid}" type="a-f-G-U-C" how="m-g" '
            f'time="{iso(t)}" start="{iso(t)}" stale="{iso(t + stale)}">'
            f'<point lat="0.000000" lon="0.000000" hae="0" ce="9999999" le="9999999"/>'
            f'<detail><contact callsign="{uid}"/>'
            f'<remarks>takguard-canary run={run} seq={seq}</remarks></detail></event>').encode()


def cert_name(path):
    """The client certificate's CN: the canary's name, which every member sees in its uid."""
    try:
        subject = ssl._ssl._test_decode_cert(path).get('subject', ())   # stdlib, no parser of our own
    except Exception:   # noqa: BLE001
        return ''
    for rdn in subject:
        for key, value in rdn:
            if key == 'commonName' and NAME_RE.match(value):
                return value
    return ''


class Conn:
    """One TLS connection, read and written by the canary's one thread."""

    def __init__(self, label, host, port, ctx):
        self.label, self.host, self.port, self.ctx = label, host, port, ctx
        self.sock, self.buf, self.retry_at, self.introduced = None, b'', 0.0, False

    def ensure(self, now):
        if self.sock is not None or now < self.retry_at:
            return self.sock is not None
        try:
            raw = socket.create_connection((self.host, self.port), timeout=5)
            s = self.ctx.wrap_socket(raw)
            s.settimeout(0)
            self.sock, self.buf, self.introduced = s, b'', False
        except (OSError, ssl.SSLError):
            self.retry_at = now + 5
        return self.sock is not None

    def drop(self):
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
        self.sock, self.retry_at = None, time.time() + 5

    def send(self, data):
        try:
            self.sock.settimeout(5)
            self.sock.sendall(data)
            self.sock.settimeout(0)
            return True
        except (OSError, ssl.SSLError):
            self.drop()
            return False

    def read(self):
        """Every complete event waiting on this connection."""
        events = []
        while self.sock is not None:
            try:
                data = self.sock.recv(65536)
            except (ssl.SSLWantReadError, BlockingIOError, socket.timeout):
                break
            except (OSError, ssl.SSLError):
                self.drop()
                break
            if not data:
                self.drop()
                break
            self.buf += data
        while True:
            i = self.buf.find(EVENT_END)
            if i < 0:
                break
            events.append(self.buf[:i + len(EVENT_END)])
            self.buf = self.buf[i + len(EVENT_END):]
        if len(self.buf) > 1 << 20:
            self.buf = b''          # no event end in a megabyte: not CoT, start again
        return events


class Canary:
    def __init__(self, args, ctx, name):
        self.args, self.name = args, name
        self.run = uuid.uuid4().hex[:12]
        self.a = Conn('a', args.host, args.port, ctx)
        self.b = Conn('b', args.host, args.port, ctx)
        self.seq = 0
        self.pending = None           # (seq, sent at) waiting for B
        self.misses = 0               # local checks missed in a row
        self.missed_since = None      # when the first of them was sent (wall clock, for people)
        self.missed_mono = None       # the same on the monotonic clock (for the watch)
        self.last = 'starting'        # ok | missed | unconnected | starting
        self.last_at = None
        self.peers = {}               # other members' canaries -> last seen
        self.checks = 0
        self.last_send = None

    def handle(self, conn, event):
        m = UID_RE.search(event)
        r = REMARK_RE.search(event)
        if not m or not r:
            return
        who = m.group(1).decode()
        if who != self.name:
            self.peers[who] = time.monotonic()
            return
        if (conn is self.b and self.pending is not None and r.group(1).decode() == self.run
                and int(r.group(2)) == self.pending[0]):
            self.verdict('ok')

    def verdict(self, what):
        self.last, self.last_at, self.pending = what, time.time(), None
        self.checks += 1
        if what == 'missed':
            self.misses += 1
            if self.missed_since is None:
                self.missed_since = self.last_at - self.args.deadline
                self.missed_mono = time.monotonic() - self.args.deadline
        elif what == 'ok':
            self.misses, self.missed_since, self.missed_mono = 0, None, None
        # unconnected: neither a miss nor a success; the run of misses is left as it was
        self.write_state()

    def write_state(self):
        now, mono = time.time(), time.monotonic()
        window = self.args.peer_window
        state = {
            'at': int(now), 'name': self.name, 'run': self.run, 'seq': self.seq,
            'connected': self.a.sock is not None and self.b.sock is not None,
            'last': self.last, 'last_at': int(self.last_at) if self.last_at else None,
            'misses_in_row': self.misses,
            'missed_since': int(self.missed_since) if self.missed_since else None,
            'missed_for': int(mono - self.missed_mono) if self.missed_mono is not None else None,
            'interval': self.args.interval,
            'peers_seen': sorted(p for p, t in self.peers.items() if mono - t <= window),
        }
        tmp = self.args.state + '.tmp'
        try:
            with open(tmp, 'w') as f:
                json.dump(state, f)
            os.replace(tmp, self.args.state)
        except OSError as e:
            print(f'cannot write {self.args.state}: {e}', file=sys.stderr)

    def step(self, now):
        """Send when due, judge the message in flight, read both connections."""
        if self.pending is not None and now - self.pending[1] >= self.args.deadline:
            self.verdict('missed')
        if self.pending is None and (self.last_send is None or now - self.last_send >= self.args.interval):
            self.last_send = now
            if self.a.ensure(now) and self.b.ensure(now):
                self.seq += 1
                if self.a.send(cot(f'{self.name}-a', self.run, self.seq, self.args.stale)):
                    self.pending = (self.seq, now)
                else:
                    self.verdict('unconnected')
            else:
                self.verdict('unconnected')
        # B introduces itself once per connection, so that TAK has seen it send in the group.
        if self.b.sock is not None and not self.b.introduced:
            self.b.introduced = self.b.send(cot(f'{self.name}-b', self.run, 0, self.args.stale))
        for conn in (self.a, self.b):
            for event in conn.read():
                self.handle(conn, event)

    def wait(self):
        socks = [c.sock for c in (self.a, self.b) if c.sock is not None]
        if any(s.pending() for s in socks):
            return
        if socks:
            select.select(socks, [], [], 0.2)
        else:
            time.sleep(0.2)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--host', default='127.0.0.1')
    ap.add_argument('--port', type=int, default=8089)
    ap.add_argument('--dir', default=CERT_DIR, help='client.pem, client.key, ca.pem')
    ap.add_argument('--state', default=STATE)
    ap.add_argument('--interval', type=float, default=20.0)
    ap.add_argument('--deadline', type=float, default=5.0)
    ap.add_argument('--stale', type=int, default=30)
    ap.add_argument('--peer-window', type=float, default=60.0)
    ap.add_argument('--checks', type=int, default=0, help='stop after this many verdicts (tests)')
    args = ap.parse_args(argv)
    files = [os.path.join(args.dir, f) for f in ('client.pem', 'client.key', 'ca.pem')]
    if not all(os.path.isfile(f) for f in files):
        print('no canary certificate in %s: nothing to do' % args.dir)
        return 0
    name = cert_name(files[0])
    if not name:
        print('the canary certificate has no usable CN', file=sys.stderr)
        return 0
    ctx = ssl.create_default_context(ssl.Purpose.SERVER_AUTH, cafile=files[2])
    # This member's own 8089 over loopback: the chain is checked, the name cannot be (the
    # server certificate names the host, not 127.0.0.1).
    ctx.check_hostname = False
    ctx.verify_flags &= ~getattr(ssl, 'VERIFY_X509_STRICT', 0)
    ctx.load_cert_chain(files[0], files[1])
    c = Canary(args, ctx, name)
    c.write_state()
    while not args.checks or c.checks < args.checks:
        c.step(time.time())
        c.wait()
    c.write_state()
    return 0


if __name__ == '__main__':
    sys.exit(main())

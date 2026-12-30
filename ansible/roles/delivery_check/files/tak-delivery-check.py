#!/usr/bin/env python3
"""tak-delivery-check: does a CoT message sent to the cluster reach the other clients?

Each --client NAME@HOST[:PORT] opens a mutual-TLS streaming connection to HOST (port 8089 unless
given), all with the one certificate (--cert, --key), and sends a position report every 1/RATE
seconds carrying the run, its name and a sequence number. Every client records the reports it
receives from the others. At the end, for every sender -> receiver pair: received, lost,
duplicated, and the delay p50 / max; then the pairs that lost messages, with the sequence
numbers missing.

It passes (exit 0) when every client connected and every pair received every message. Exit 1
otherwise, exit 2 on bad arguments. A member that is up, listening and green, but delivers
nothing (to its own clients or the others'), fails here: its pairs lose everything.

    tak-delivery-check --cert c.pem --key c.key --ca ca.pem \\
        --client m1@192.0.2.11 --client m2@192.0.2.12 --client vip1@192.0.2.10

Each client's uid is tak-delivery-check-NAME, the same every run, and its reports go stale
after --stale seconds: TAK keeps one entry per client, not one per run. Its certificate's TAK
group should be its own, so that nobody else sees the reports. Standard library only.
"""
import argparse
import re
import select
import socket
import ssl
import sys
import threading
import time
import uuid

EVENT_END = b"</event>"
REMARK_RE = re.compile(rb"delivery-check run=(\S+) from=(\S+) seq=(\d+) t=(\d+)")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$")


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + "Z"


def cot(name, run, seq, stale, lat):
    t = time.time()
    uid = f"tak-delivery-check-{name}"
    return (
        f'<event version="2.0" uid="{uid}" type="a-f-G-U-C" how="m-g" '
        f'time="{iso(t)}" start="{iso(t)}" stale="{iso(t + stale)}">'
        f'<point lat="{lat:.6f}" lon="0.000000" hae="0" ce="9999999" le="9999999"/>'
        f'<detail><contact callsign="{uid}"/>'
        f"<remarks>delivery-check run={run} from={name} seq={seq} t={time.time_ns()}</remarks>"
        f"</detail></event>"
    ).encode()


def parse_client(spec, default_port):
    """NAME@HOST[:PORT] -> (name, host, port)."""
    name, sep, where = spec.partition("@")
    if not sep or not NAME_RE.match(name) or not where:
        raise ValueError(f"not NAME@HOST[:PORT]: {spec!r}")
    host, port = where, default_port
    if where.count(":") == 1:
        host, p = where.split(":")
        if not p.isdigit():
            raise ValueError(f"not a port: {spec!r}")
        port = int(p)
    return name, host, port


class Client:
    def __init__(self, name, host, port, ctx, run, log):
        self.name, self.host, self.port, self.ctx, self.run, self.log = name, host, port, ctx, run, log
        self.sock = None
        self.lock = threading.Lock()   # self.sock
        # One TLS connection is not safe to read and write from two threads at once (OpenSSL:
        # corrupt records, "bad record mac"): the reader and the sender take turns.
        self.io = threading.Lock()
        self.received = {}          # sender -> list of (seq, delay_ms)
        self.events = []            # (time, text): connects and drops
        self.send_fail = 0
        self.ever_connected = False
        self.stop = threading.Event()
        self.connected = threading.Event()

    @property
    def label(self):
        return f"{self.name}@{self.host}"

    def note(self, text):
        self.events.append((time.time(), text))
        self.log(f"{self.label}: {text}")

    def connect_loop(self):
        while not self.stop.is_set():
            try:
                raw = socket.create_connection((self.host, self.port), timeout=10)
                s = self.ctx.wrap_socket(raw, server_hostname=self.host)
                s.settimeout(0.2)
                with self.lock:
                    self.sock = s
                self.ever_connected = True
                self.connected.set()
                self.note("connected")
                self.read_loop(s)
            except Exception as e:  # noqa: BLE001 - any failure: note it, reconnect
                if self.connected.is_set():
                    self.note(f"disconnected ({type(e).__name__}: {e})")
                elif not self.events or self.events[-1][1] != f"cannot connect ({type(e).__name__})":
                    self.note(f"cannot connect ({type(e).__name__})")
                self.connected.clear()
                with self.lock:
                    self.sock = None
                self.stop.wait(1.0)

    def read_loop(self, s):
        buf = b""
        while not self.stop.is_set():
            if not s.pending() and not select.select([s], [], [], 0.2)[0]:
                continue
            try:
                with self.io:
                    data = s.recv(65536)
            except (socket.timeout, TimeoutError, ssl.SSLWantReadError):
                continue
            if not data:
                raise ConnectionError("closed by the server")
            buf += data
            while True:
                i = buf.find(EVENT_END)
                if i < 0:
                    break
                ev, buf = buf[: i + len(EVENT_END)], buf[i + len(EVENT_END):]
                m = REMARK_RE.search(ev)
                if not m or m.group(1).decode() != self.run:
                    continue
                sender = m.group(2).decode()
                if sender == self.name:
                    continue
                delay = (time.time_ns() - int(m.group(4))) / 1e6
                self.received.setdefault(sender, []).append((int(m.group(3)), delay))

    def send(self, msg):
        with self.lock:
            s = self.sock
        if s is None:
            self.send_fail += 1
            return
        try:
            with self.io:
                s.sendall(msg)
        except Exception as e:  # noqa: BLE001
            self.send_fail += 1
            self.note(f"send failed ({type(e).__name__})")

    def close(self):
        self.stop.set()
        with self.lock:
            s, self.sock = self.sock, None
        if s is not None:
            try:
                s.close()
            except OSError:
                pass


def ranges(nums):
    """[3, 4, 5, 9] -> '3-5,9'"""
    out, start, prev = [], None, None
    for n in nums:
        if start is not None and n == prev + 1:
            prev = n
            continue
        if start is not None:
            out.append(f"{start}-{prev}" if prev != start else f"{start}")
        start = prev = n
    if start is not None:
        out.append(f"{start}-{prev}" if prev != start else f"{start}")
    return ",".join(out)


def pct(values, p):
    if not values:
        return None
    values = sorted(values)
    return values[min(len(values) - 1, int(round(p / 100 * (len(values) - 1))))]


def report(clients, total):
    """The pairs: list of dicts, one per sender -> receiver, both connected."""
    pairs = []
    for snd in clients:
        for rcv in clients:
            if snd is rcv or not (snd.ever_connected and rcv.ever_connected):
                continue
            got = rcv.received.get(snd.name, [])
            seqs = {s for s, _ in got}
            delays = [d for _, d in got]
            pairs.append({
                "from": snd.label, "to": rcv.label, "received": len(seqs),
                "lost": total - len(seqs & set(range(1, total + 1))), "dups": len(got) - len(seqs),
                "p50_ms": pct(delays, 50), "max_ms": max(delays) if delays else None,
                "missing": ranges(sorted(set(range(1, total + 1)) - seqs)),
            })
    return pairs


def ms(v):
    return "-" if v is None else f"{v:.0f}"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--client", action="append", required=True, help="NAME@HOST[:PORT], two or more")
    ap.add_argument("--cert", required=True, help="the client certificate (PEM)")
    ap.add_argument("--key", required=True, help="its key (PEM, unencrypted)")
    ap.add_argument("--ca", required=True, help="the CA certificates the servers' certificates chain to")
    ap.add_argument("--port", type=int, default=8089)
    ap.add_argument("--duration", type=float, default=20, help="seconds of sending")
    ap.add_argument("--rate", type=float, default=1.0, help="messages per second per client")
    ap.add_argument("--connect-wait", type=float, default=30, help="seconds to wait for every client to connect")
    ap.add_argument("--settle", type=float, default=3, help="seconds after connecting before sending")
    ap.add_argument("--drain", type=float, default=5, help="seconds to keep reading after sending")
    ap.add_argument("--stale", type=int, default=60, help="seconds until a report goes stale")
    ap.add_argument("--quiet", action="store_true", help="no progress lines, only the report")
    args = ap.parse_args(argv)

    try:
        specs = [parse_client(c, args.port) for c in args.client]
    except ValueError as e:
        ap.error(str(e))
    if len(specs) < 2 or len({n for n, _, _ in specs}) != len(specs):
        ap.error("give two or more clients, each with its own name")
    if args.rate <= 0 or args.duration <= 0:
        ap.error("--rate and --duration must be positive")

    run = uuid.uuid4().hex[:12]
    t0 = time.time()

    def log(text):
        if not args.quiet:
            print(f"[{time.time() - t0:6.1f}s] {text}", flush=True)

    ctx = ssl.create_default_context(ssl.Purpose.SERVER_AUTH, cafile=args.ca)
    # Python 3.13 and later add OpenSSL's strict profile (key identifiers, a CA's key usage). A
    # TAK CA made by makeCert.sh need not meet it, and TAK's clients do not ask it to: the chain
    # and the server's name are still checked.
    ctx.verify_flags &= ~getattr(ssl, "VERIFY_X509_STRICT", 0)
    try:
        ctx.load_cert_chain(args.cert, args.key)
    except (OSError, ssl.SSLError) as e:
        print(f"cannot load the client certificate: {e}", file=sys.stderr)
        return 2

    clients = [Client(n, h, p, ctx, run, log) for n, h, p in specs]
    for c in clients:
        threading.Thread(target=c.connect_loop, daemon=True).start()
    deadline = time.time() + args.connect_wait
    for c in clients:
        c.connected.wait(max(0.0, deadline - time.time()))
    up = [c for c in clients if c.ever_connected]
    if len(up) >= 2:
        time.sleep(args.settle)
        log(f"sending: run {run}, {args.rate}/s for {args.duration:.0f}s, {len(up)} clients")
        interval, seq, start = 1.0 / args.rate, 0, time.time()
        while time.time() - start < args.duration:
            seq += 1
            for c in up:
                c.send(cot(c.name, run, seq, args.stale, (hash(c.name) % 1000) / 10000))
            time.sleep(max(0.0, start + seq * interval - time.time()))
        total = seq
        log(f"sent {total} each; reading for {args.drain:.0f}s more")
        time.sleep(args.drain)
    else:
        total = 0
    for c in clients:
        c.close()

    pairs = report(clients, total)
    never = [c.label for c in clients if not c.ever_connected]
    losing = [p for p in pairs if p["lost"]]
    print(f"\nrun {run}: {total} messages from each client at {args.rate}/s")
    w = max([len(c.label) for c in clients] + [4])
    print(f"{'from':>{w}} -> {'to':<{w}} {'recv':>5} {'lost':>5} {'dup':>4} {'p50ms':>6} {'maxms':>6}")
    for p in pairs:
        print(f"{p['from']:>{w}} -> {p['to']:<{w}} {p['received']:>5} {p['lost']:>5} {p['dups']:>4} "
              f"{ms(p['p50_ms']):>6} {ms(p['max_ms']):>6}")
    for c in clients:
        drops = [f"{t - t0:.0f}s {e}" for t, e in c.events if e != "connected"]
        if drops:
            print(f"  {c.label}: " + "; ".join(drops))
    if never:
        print(f"FAIL: never connected: {', '.join(never)}")
    if losing:
        print(f"FAIL: {len(losing)} of {len(pairs)} pairs lost messages:")
        for p in losing:
            print(f"  {p['from']} -> {p['to']}: lost {p['lost']} of {total} (seq {p['missing']})")
    if never or losing or total == 0:
        return 1
    print(f"PASS: {len(clients)} clients, {len(pairs)} pairs, every message delivered")
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""Tests for roles/delivery_check/files/tak-delivery-check.py: CoT sent by one client reaches
every other client, member by member, or the check fails and names the pairs.

The members here are fake TAK servers on 127.0.0.1: mutual TLS with a CA made for the test, and
every event a client sends passed to the other clients, of this server and (through a shared hub)
of the other servers. A server can be told to deliver nothing, or nothing across the hub, as a
member that is up and listening but cut off. Needs the openssl command.

    python3 -m unittest discover -s tests
"""
import contextlib
import importlib.util
import io
import os
import select
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'delivery_check', 'files',
                      'tak-delivery-check.py')
spec = importlib.util.spec_from_file_location('tak_delivery_check', SCRIPT)
dc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dc)

FAST = ['--duration', '2', '--rate', '5', '--settle', '0.3', '--drain', '0.7', '--connect-wait', '5']


def openssl(*args, cwd):
    subprocess.run(['openssl', *args], cwd=cwd, check=True, capture_output=True)


def make_pki(d, prefix='', client=True):
    """A CA, a server certificate for 127.0.0.1 and a client certificate, signed by it."""
    ca, srv, cli = f'{prefix}ca', f'{prefix}server', f'{prefix}client'
    openssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', f'/CN={ca}',
            '-keyout', f'{ca}.key', '-out', f'{ca}.pem', cwd=d)
    names = [(srv, 'subjectAltName=IP:127.0.0.1')] + ([(cli, 'extendedKeyUsage=clientAuth')] if client else [])
    for name, ext in names:
        openssl('req', '-newkey', 'rsa:2048', '-nodes', '-subj', f'/CN={name}',
                '-keyout', f'{name}.key', '-out', f'{name}.csr', cwd=d)
        with open(os.path.join(d, f'{name}.ext'), 'w') as f:
            f.write(ext + '\n')
        openssl('x509', '-req', '-in', f'{name}.csr', '-CA', f'{ca}.pem', '-CAkey', f'{ca}.key',
                '-CAcreateserial', '-days', '2', '-extfile', f'{name}.ext', '-out', f'{name}.pem', cwd=d)


class Hub:
    """The cluster: what one member takes in reaches the clients of the others."""

    def __init__(self):
        self.servers = []

    def publish(self, origin, event):
        for s in self.servers:
            if s is not origin:
                s.deliver(event, None)


class FakeTak:
    """A member's 8089. deliver=False: takes everything, delivers nothing (the silent member).
    forward=False: delivers to its own clients only (cut off from the others)."""

    def __init__(self, hub, d, deliver=True, forward=True):
        self.hub, self.deliver_on, self.forward = hub, deliver, forward
        self.ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH, cafile=os.path.join(d, 'ca.pem'))
        self.ctx.load_cert_chain(os.path.join(d, 'server.pem'), os.path.join(d, 'server.key'))
        self.ctx.verify_mode = ssl.CERT_REQUIRED
        self.ctx.verify_flags &= ~getattr(ssl, 'VERIFY_X509_STRICT', 0)   # the test CA is a plain one
        self.lsock = socket.create_server(('127.0.0.1', 0))
        self.port = self.lsock.getsockname()[1]
        self.conns, self.lock, self.stopped, self.replay = [], threading.Lock(), False, []
        self.io = {}   # per connection: one TLS connection, one thread in it at a time
        hub.servers.append(self)
        threading.Thread(target=self.accept_loop, daemon=True).start()

    def accept_loop(self):
        while not self.stopped:
            try:
                raw, _ = self.lsock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(raw,), daemon=True).start()

    def serve(self, raw):
        try:
            conn = self.ctx.wrap_socket(raw, server_side=True)
        except (ssl.SSLError, OSError):
            raw.close()
            return
        with self.lock:
            self.conns.append(conn)
            self.io[conn] = threading.Lock()
        conn.settimeout(0.2)
        buf = b''
        try:
            with self.io[conn]:
                for event in self.replay:
                    conn.sendall(event)
            while not self.stopped:
                if not conn.pending() and not select.select([conn], [], [], 0.2)[0]:
                    continue
                try:
                    with self.io[conn]:
                        data = conn.recv(65536)
                except (socket.timeout, ssl.SSLWantReadError):
                    continue
                if not data:
                    break
                buf += data
                while b'</event>' in buf:
                    i = buf.index(b'</event>') + len(b'</event>')
                    event, buf = buf[:i], buf[i:]
                    self.deliver(event, conn)
                    if self.forward and self.deliver_on:
                        self.hub.publish(self, event)
        except OSError:
            pass
        finally:
            with self.lock:
                if conn in self.conns:
                    self.conns.remove(conn)
            conn.close()

    def deliver(self, event, sender):
        if not self.deliver_on:
            return
        with self.lock:
            targets = [c for c in self.conns if c is not sender]
        for c in targets:
            with contextlib.suppress(OSError, KeyError), self.io[c]:
                c.sendall(event)

    def close(self):
        self.stopped = True
        self.lsock.close()
        with self.lock:
            for c in self.conns:
                with contextlib.suppress(OSError):
                    c.close()


@unittest.skipUnless(shutil.which('openssl'), 'needs the openssl command')
class DeliveryCheck(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.d = cls.tmp.name
        make_pki(cls.d)
        make_pki(cls.d, prefix='other-', client=False)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def setUp(self):
        self.hub = Hub()
        self.servers = []

    def tearDown(self):
        for s in self.servers:
            s.close()

    def member(self, **kw):
        s = FakeTak(self.hub, self.d, **kw)
        self.servers.append(s)
        return s

    def check(self, clients, ca='ca.pem'):
        argv = ['--cert', os.path.join(self.d, 'client.pem'), '--key', os.path.join(self.d, 'client.key'),
                '--ca', os.path.join(self.d, ca), '--quiet'] + FAST
        for c in clients:
            argv += ['--client', c]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = dc.main(argv)
        return rc, out.getvalue()

    def test_every_pair_delivers(self):
        a, b, c = self.member(), self.member(), self.member()
        rc, out = self.check([f'm1@127.0.0.1:{a.port}', f'm2@127.0.0.1:{b.port}',
                              f'm3@127.0.0.1:{c.port}', f'vip1@127.0.0.1:{a.port}'])
        self.assertEqual(rc, 0, out)
        self.assertIn('PASS: 4 clients, 12 pairs, every message delivered', out)
        self.assertNotIn('FAIL', out)

    def test_silent_member_fails_on_every_pair_through_it(self):
        # Up, listening, the TLS handshake works: nothing it takes in goes anywhere, and
        # nothing reaches its own clients, even from a client on the same member.
        a, b = self.member(), self.member(deliver=False)
        rc, out = self.check([f'm1@127.0.0.1:{a.port}', f'm2@127.0.0.1:{b.port}',
                              f'vip1@127.0.0.1:{a.port}', f'vip2@127.0.0.1:{b.port}'])
        self.assertEqual(rc, 1, out)
        self.assertIn('FAIL: 10 of 12 pairs lost messages:', out)
        for pair in ('m2@127.0.0.1 -> vip2@127.0.0.1', 'm1@127.0.0.1 -> m2@127.0.0.1',
                     'vip2@127.0.0.1 -> m1@127.0.0.1'):
            self.assertIn(f'  {pair}: lost ', out)
        self.assertNotIn('  m1@127.0.0.1 -> vip1@127.0.0.1: lost', out)

    def test_member_cut_off_delivers_locally_only(self):
        a, b = self.member(), self.member(forward=False)
        rc, out = self.check([f'm1@127.0.0.1:{a.port}', f'm2@127.0.0.1:{b.port}', f'm2b@127.0.0.1:{b.port}'])
        self.assertEqual(rc, 1, out)
        # m2 and m2b share a member and still see each other; m1 sees neither, they see m1.
        self.assertRegex(out, r'  m2@127.0.0.1 -> m1@127.0.0.1: lost (\d+) of \1 \(seq 1-\1\)')
        self.assertNotIn('m2@127.0.0.1 -> m2b@127.0.0.1: lost', out)
        self.assertNotIn('m1@127.0.0.1 -> m2@127.0.0.1: lost', out)

    def test_member_not_listening(self):
        a = self.member()
        with socket.create_server(('127.0.0.1', 0)) as s:
            closed = s.getsockname()[1]
        rc, out = self.check([f'm1@127.0.0.1:{a.port}', f'vip1@127.0.0.1:{a.port}', f'm2@127.0.0.1:{closed}'])
        self.assertEqual(rc, 1, out)
        self.assertIn('FAIL: never connected: m2@127.0.0.1', out)
        self.assertNotIn('pairs lost', out)

    def test_untrusted_server_certificate(self):
        a = self.member()
        rc, out = self.check([f'm1@127.0.0.1:{a.port}', f'm2@127.0.0.1:{a.port}'], ca='other-ca.pem')
        self.assertEqual(rc, 1, out)
        self.assertIn('FAIL: never connected: m1@127.0.0.1, m2@127.0.0.1', out)

    def test_previous_runs_reports_are_not_counted(self):
        # TAK hands a new client the last report of every other client: an old run's, here.
        a = self.member()
        a.replay = [dc.cot('m1', 'oldrun', seq, 60, 0.0) for seq in range(1, 50)]
        rc, out = self.check([f'm1@127.0.0.1:{a.port}', f'm2@127.0.0.1:{a.port}'])
        self.assertEqual(rc, 0, out)
        self.assertNotRegex(out, r' 49 ')


class Arguments(unittest.TestCase):
    def test_parse_client(self):
        self.assertEqual(dc.parse_client('m1@192.0.2.11', 8089), ('m1', '192.0.2.11', 8089))
        self.assertEqual(dc.parse_client('vip-1@192.0.2.10:9089', 8089), ('vip-1', '192.0.2.10', 9089))
        for bad in ('192.0.2.11', '@192.0.2.11', 'm1@', 'm 1@192.0.2.11', 'm1@192.0.2.11:x'):
            with self.assertRaises(ValueError, msg=bad):
                dc.parse_client(bad, 8089)

    def test_needs_two_named_clients(self):
        base = ['--cert', 'c', '--key', 'k', '--ca', 'a']
        for clients in (['m1@192.0.2.11'], ['m1@192.0.2.11', 'm1@192.0.2.12']):
            with self.assertRaises(SystemExit) as e, contextlib.redirect_stderr(io.StringIO()):
                dc.main(base + [x for c in clients for x in ('--client', c)])
            self.assertEqual(e.exception.code, 2)

    def test_ranges(self):
        self.assertEqual(dc.ranges([1, 2, 3, 7, 9, 10]), '1-3,7,9-10')
        self.assertEqual(dc.ranges([]), '')

    def test_report_counts_duplicates_and_losses(self):
        class C:
            def __init__(self, name, received):
                self.name, self.label, self.ever_connected, self.received = name, name, True, received
        a = C('a', {'b': [(1, 5.0), (1, 6.0), (3, 7.0)]})
        b = C('b', {'a': [(s, 1.0) for s in (1, 2, 3)]})
        pairs = {(p['from'], p['to']): p for p in dc.report([a, b], 3)}
        self.assertEqual(pairs[('b', 'a')]['lost'], 1)
        self.assertEqual(pairs[('b', 'a')]['dups'], 1)
        self.assertEqual(pairs[('b', 'a')]['missing'], '2')
        self.assertEqual(pairs[('a', 'b')]['lost'], 0)


if __name__ == '__main__':
    unittest.main()

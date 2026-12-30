"""Tests for the cluster alert relay: the relay on the management VM
(roles/cluster_ops_site/files/site/alert_relay.py), each member's forwarder
(roles/tak_cluster_guard/files/alert_forward.py) and the cluster guard's tcg_alert (lib.sh).

    python3 -m unittest discover -s tests

The standard library, and PyYAML and ansible-playbook for the playbooks' own tasks (skipped
without them). The whole way (forwarder -> relay over TLS, its certificate pinned ->
a console on HTTPS) runs on the loopback with certificates made by openssl; those tests are
skipped without it.
"""
import hashlib
import json
import logging
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import yaml
except ImportError:
    yaml = None

sys.dont_write_bytecode = True

HERE = os.path.dirname(__file__)
SITE = os.path.join(HERE, '..', 'ansible', 'roles', 'cluster_ops_site', 'files', 'site')
GUARD = os.path.join(HERE, '..', 'ansible', 'roles', 'tak_cluster_guard', 'files')
sys.path.insert(0, SITE)
sys.path.insert(0, GUARD)
import alert_forward  # noqa: E402
import alert_relay  # noqa: E402

for _name in ('cluster-alert-relay', 'cluster-alert-forward'):
    logging.getLogger(_name).addHandler(logging.NullHandler())
    logging.getLogger(_name).propagate = False

SECRET = 'a' * 64
EMAIL = '/api/guarddog/send-alert-email'
SMS = '/api/guarddog/send-sms'


def sha(s):
    return hashlib.sha256(s.encode()).hexdigest()


class Clock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


def members_file(d, members):
    p = os.path.join(d, 'members.json')
    with open(p, 'w') as f:
        json.dump(members, f)
    return p


class RelayTest(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)
        self.sent = []
        self.answer = (200, b'{"success": true, "suppressed": false}')
        self.clock = Clock()
        self.relay = alert_relay.Relay(
            members_file(self.d, {'tak-1': {'sha256': sha(SECRET), 'addr': '192.0.2.21'},
                                  'tak-2': {'sha256': sha('b' * 64)}}),
            console_port=5001, burst=3, refill=30, clock=self.clock, forward_fn=self.forward)

    def forward(self, port, path, payload):
        self.sent.append((port, path, payload))
        return self.answer

    def post(self, body, path=EMAIL, member='tak-1', secret=SECRET, remote='192.0.2.21', raw=None):
        headers = {'X-Cluster-Member': member, 'Authorization': 'Bearer ' + secret}
        if raw is None:
            raw = json.dumps(body).encode()
        return self.relay.handle(path, headers, raw, remote)


class TestRelayAuth(RelayTest):
    def test_a_member_with_its_secret(self):
        status, body = self.post({'subject': 'disk full', 'body': 'x', 'to': ''})
        self.assertEqual(status, 200)
        self.assertEqual(body, self.answer[1])
        self.assertEqual(len(self.sent), 1)

    def test_the_wrong_secret_an_unknown_member_or_another_address(self):
        for kw in ({'secret': 'b' * 64}, {'member': 'tak-9'}, {'remote': '192.0.2.99'},
                   {'secret': ''}, {'member': '../etc'}, {'member': ''}):
            status, body = self.post({'subject': 's'}, **kw)
            self.assertEqual(status, 403, kw)
        self.assertEqual(self.sent, [])

    def test_a_member_without_an_address_in_the_file_from_anywhere(self):
        status, _ = self.post({'subject': 's'}, member='tak-2', secret='b' * 64, remote='192.0.2.50')
        self.assertEqual(status, 200)

    def test_not_bearer(self):
        status, _ = self.relay.handle(EMAIL, {'X-Cluster-Member': 'tak-1', 'Authorization': 'Basic ' + SECRET},
                                      b'{"subject": "s"}', '192.0.2.21')
        self.assertEqual(status, 403)

    def test_a_member_added_needs_no_restart(self):
        members_file(self.d, {'tak-3': {'sha256': sha('d' * 64)}})
        time.sleep(0.01)
        os.utime(os.path.join(self.d, 'members.json'), ns=(time.time_ns(), time.time_ns() + 10**9))
        self.assertEqual(self.post({'subject': 's'}, member='tak-3', secret='d' * 64)[0], 200)
        self.assertEqual(self.post({'subject': 's'})[0], 403)   # tak-1 is gone

    def test_no_members_file_nobody(self):
        os.unlink(os.path.join(self.d, 'members.json'))
        self.assertEqual(self.post({'subject': 's'})[0], 403)


class TestRelayInput(RelayTest):
    def test_bad_input_is_refused_before_anything_is_sent(self):
        cases = [(None, b'not json'), (None, b'[1, 2]'), (None, b'\xff\xfe'),
                 ({'subject': 5}, None), ({'subject': 's', 'body': ['x']}, None),
                 ({'subject': 's', 'extra': 'x'}, None), ({'body': 'no subject'}, None),
                 ({'subject': '  \n '}, None)]
        for body, raw in cases:
            status, out = self.post(body, raw=raw)
            self.assertEqual(status, 400, (body, raw))
            self.assertIn('error', out)
        # An SMS has no "to".
        self.assertEqual(self.post({'subject': 's', 'to': 'x'}, path=SMS)[0], 400)
        self.assertEqual(self.sent, [])

    def test_only_guard_dogs_two_paths(self):
        self.assertEqual(self.post({'subject': 's'}, path='/api/guarddog/cloudtak-repair')[0], 404)
        self.assertEqual(self.post({'subject': 's'}, path='/')[0], 404)

    def test_bad_input_costs_no_rate_limit(self):
        for _ in range(10):
            self.post({'subject': 5})
        self.assertEqual(self.post({'subject': 's'})[0], 200)


class TestRelayForwarding(RelayTest):
    def test_the_console_gets_guard_dogs_request_with_the_members_name(self):
        self.post({'subject': 'Disk\r\nBcc: x', 'body': 'line 1\nline 2', 'to': 'ops@example.com'})
        port, path, payload = self.sent[0]
        self.assertEqual((port, path), (5001, EMAIL))
        # Not its "to": this console's own recipient gets it, and nobody a member names.
        self.assertEqual(payload, {'subject': '[tak-1] Disk Bcc: x', 'body': 'line 1\nline 2'})

    def test_missing_fields_are_empty(self):
        self.post({'subject': 's'})
        self.assertEqual(self.sent[0][2], {'subject': '[tak-1] s', 'body': ''})

    def test_an_sms(self):
        self.post({'subject': 'x' * 300, 'body': 'y' * 5000}, path=SMS)
        _, path, payload = self.sent[0]
        self.assertEqual(path, SMS)
        self.assertEqual(set(payload), {'subject', 'body'})
        self.assertTrue(payload['subject'].startswith('[tak-1] '))
        self.assertEqual(len(payload['subject']), 100)
        self.assertEqual(len(payload['body']), 1600)

    def test_the_name_is_never_cut(self):
        self.post({'subject': 'z' * 500})
        self.assertEqual(len(self.sent[0][2]['subject']), 200)
        self.assertTrue(self.sent[0][2]['subject'].startswith('[tak-1] zzz'))

    def test_the_consoles_answer_goes_back_as_it_came(self):
        self.answer = (200, b'{"success": true, "suppressed": true, "held": true, "reason": "quiet window"}')
        self.assertEqual(self.post({'subject': 's'}), self.answer)
        self.answer = (500, b'{"error": "relay down"}')
        self.assertEqual(self.post({'subject': 's'}), self.answer)

    def test_no_console_is_a_502(self):
        self.answer = (None, b'')
        status, body = self.post({'subject': 's'})
        self.assertEqual(status, 502)
        self.assertIn('did not answer', body['error'])


class TestRelayRateLimit(RelayTest):
    def test_per_member(self):
        codes = [self.post({'subject': str(i)})[0] for i in range(5)]
        self.assertEqual(codes, [200, 200, 200, 429, 429])
        self.assertEqual(len(self.sent), 3)
        # The other member has its own.
        self.assertEqual(self.post({'subject': 's'}, member='tak-2', secret='b' * 64, remote='x')[0], 200)
        # One more every 30 s.
        self.clock.t += 31
        self.assertEqual(self.post({'subject': 's'})[0], 200)
        self.assertEqual(self.post({'subject': 's'})[0], 429)
        status, body = self.post({'subject': 's'})
        self.assertIn('rate limit for tak-1', body['error'])


class TestForwarder(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)
        self.secret = os.path.join(self.d, 'secret')
        with open(self.secret, 'w') as f:
            f.write(SECRET + '\n')
        self.sent = []
        self.quiet = os.path.join(self.d, 'quiet_window')
        self.fwd = alert_forward.Forwarder('https://192.0.2.10:5012', 'tak-1', self.secret, None,
                                           send=self.send, quiet_file=self.quiet)

    def send(self, relay, path, raw, member, secret, ctx):
        self.sent.append((relay, path, raw, member, secret))
        return 200, b'{"success": true}'

    def test_guard_dogs_post_goes_to_the_relay_as_it_came(self):
        raw = b'{"subject": "s", "body": "b", "to": ""}'
        self.assertEqual(self.fwd.handle('POST', EMAIL, {}, raw, '127.0.0.1'), (200, b'{"success": true}'))
        self.assertEqual(self.sent, [('https://192.0.2.10:5012', EMAIL, raw, 'tak-1', SECRET)])
        self.fwd.handle('POST', SMS, {}, b'{}', '::1')
        self.assertEqual(self.sent[1][1], SMS)

    def test_the_loopback_only_and_never_through_a_proxy(self):
        self.assertEqual(self.fwd.handle('POST', EMAIL, {}, b'{}', '192.0.2.5')[0], 403)
        self.assertEqual(self.fwd.handle('POST', EMAIL, {'X-Forwarded-For': '192.0.2.5'}, b'{}', '127.0.0.1')[0], 403)
        self.assertEqual(self.sent, [])

    def test_anything_else_is_not_found(self):
        self.assertEqual(self.fwd.handle('GET', '/login', {}, b'', '127.0.0.1')[0], 404)
        self.assertEqual(self.fwd.handle('POST', '/api/guarddog/cloudtak-repair', {}, b'', '127.0.0.1')[0], 404)
        self.assertEqual(self.sent, [])

    def test_no_secret_is_a_502(self):
        os.unlink(self.secret)
        status, body = self.fwd.handle('POST', EMAIL, {}, b'{}', '127.0.0.1')
        self.assertEqual(status, 502)
        self.assertIn(b'no secret', body)

    def test_a_quiet_window_on_the_member_holds_its_alerts(self):
        now = int(time.time())
        for text, held in (('%d %d member restart\n' % (now - 60, now + 600), True),
                           ('%d %d\n' % (now - 60, now + 600), True),
                           ('%d %d expired\n' % (now - 1200, now - 1), False),
                           ('%d %d over-long\n' % (now - 60, now + 5 * 3600), False),
                           ('%d %d not yet\n' % (now + 600, now + 1200), False),
                           ('garbage', False), ('', False)):
            with self.subTest(text=text):
                self.sent.clear()
                with open(self.quiet, 'w') as f:
                    f.write(text)
                status, body = self.fwd.handle('POST', EMAIL, {}, b'{"subject": "s"}', '127.0.0.1')
                self.assertEqual(status, 200)
                self.assertEqual(len(self.sent), 0 if held else 1)
                # As send-alert-email.sh looks for it (it then keeps the episode open).
                self.assertEqual(b'"held": true' in body, held)
        with open(self.quiet, 'w') as f:
            f.write('%d %d x\n' % (now - 60, now + 600))
        self.sent.clear()
        self.fwd.handle('POST', EMAIL, {}, b'{}', '127.0.0.1')       # the playbook's check passes
        self.assertEqual(len(self.sent), 1)

    def test_the_waits_nest(self):
        # Guard Dog's senders: curl --max-time 15 (send-alert-email.sh), timeout=10 (sms_send.py).
        for path, sender in ((EMAIL, 15), (SMS, 10)):
            self.assertLess(alert_forward.PATHS[path], sender)
            self.assertLess(alert_relay.PATHS[path][2] + 1, alert_forward.PATHS[path])
        self.assertLess(10 + max(p[2] for p in alert_relay.PATHS.values()), alert_relay.CONNECTION_SECS)

    def test_no_answer_from_the_relay_is_tried_again_then_a_502(self):
        clock = Clock()
        sleeps = []

        def sleep(s):
            sleeps.append(s)
            clock.t += s

        # Nothing listens on this port.
        s = socket.socket()
        s.bind(('127.0.0.1', 0))
        port = s.getsockname()[1]
        s.close()
        status, body = alert_forward.send_to_relay('https://127.0.0.1:%d' % port, EMAIL, b'{}', 'tak-1',
                                                   SECRET, ssl.create_default_context(), deadline=13,
                                                   clock=clock, sleep=sleep)
        self.assertEqual(status, 502)
        self.assertIn('did not answer', json.loads(body)['error'])
        self.assertEqual(sleeps, [2] * 5)


class Listener:
    """Takes connections, reads the request, then does what it is told: hang up or say nothing."""

    def __init__(self, hang_up):
        self.got = []
        self.srv = socket.create_server(('127.0.0.1', 0))
        self.port = self.srv.getsockname()[1]
        self.open = []

        def loop():
            while True:
                try:
                    c, _ = self.srv.accept()
                except OSError:
                    return
                self.got.append(c.recv(65536))
                c.close() if hang_up else self.open.append(c)
        threading.Thread(target=loop, daemon=True).start()

    def close(self):
        self.srv.close()
        for c in self.open:
            c.close()


class TestNeverSentTwice(unittest.TestCase):
    """Once the other end may have the alert, a missing answer is not a reason to send it again."""

    def test_the_forwarder_and_a_relay_that_hangs_up_after_the_request(self):
        far = Listener(hang_up=True)
        self.addCleanup(far.close)
        status, _ = alert_forward.send_to_relay('http://127.0.0.1:%d' % far.port, EMAIL, b'{}', 'tak-1',
                                                SECRET, None, sleep=lambda s: None)
        self.assertEqual(status, 502)
        self.assertEqual(len(far.got), 1)

    def test_the_relay_and_a_console_that_hangs_up_or_never_answers(self):
        for hang_up in (True, False):
            far = Listener(hang_up)
            self.addCleanup(far.close)
            start = time.monotonic()
            status, _ = alert_relay.forward(far.port, EMAIL, {'subject': 's'}, timeout=3)
            self.assertIsNone(status)
            self.assertLess(time.monotonic() - start, 4)      # HTTPS and HTTP together
            # The TLS hello, then at most one request.
            self.assertLessEqual(sum(b'POST' in g for g in far.got), 1)


def free_port():
    s = socket.socket()
    s.bind(('127.0.0.1', 0))
    port = s.getsockname()[1]
    s.close()
    return port


@unittest.skipIf(shutil.which('openssl') is None, 'needs the openssl command')
class TestTheWholeWay(unittest.TestCase):
    """Forwarder (HTTP, loopback) -> relay (TLS, pinned) -> a console (HTTPS), all on 127.0.0.1."""

    @classmethod
    def setUpClass(cls):
        cls.d = d = tempfile.mkdtemp()
        for name in ('relay', 'other', 'console'):
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                            '-nodes', '-days', '2', '-subj', '/CN=%s' % name,
                            '-addext', 'subjectAltName=IP:127.0.0.1',
                            '-keyout', os.path.join(d, name + '.key'), '-out', os.path.join(d, name + '.crt')],
                           check=True, capture_output=True)

        cls.console_got = []

        class Console(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                raw = self.rfile.read(int(self.headers['Content-Length']))
                cls.console_got.append((self.path, json.loads(raw), self.client_address[0],
                                        self.headers.get('X-Forwarded-For')))
                body = b'{"success": true, "suppressed": false}'
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        cls.console = ThreadingHTTPServer(('127.0.0.1', 0), Console)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(os.path.join(d, 'console.crt'), os.path.join(d, 'console.key'))
        cls.console.socket = ctx.wrap_socket(cls.console.socket, server_side=True)
        threading.Thread(target=cls.console.serve_forever, daemon=True).start()

        members = members_file(d, {'tak-1': {'sha256': sha(SECRET), 'addr': '127.0.0.1'}})
        relay = alert_relay.Relay(members, console_port=cls.console.server_address[1], burst=20, refill=30)
        cls.relay = alert_relay.TLSServer(('127.0.0.1', 0), alert_relay.make_handler(relay),
                                          alert_relay.server_context(os.path.join(d, 'relay.crt'),
                                                                     os.path.join(d, 'relay.key')))
        threading.Thread(target=cls.relay.serve_forever, daemon=True).start()
        cls.relay_url = 'https://127.0.0.1:%d' % cls.relay.server_address[1]

        with open(os.path.join(d, 'secret'), 'w') as f:
            f.write(SECRET)
        cls.fwd = cls.forwarder(os.path.join(d, 'relay.crt'), os.path.join(d, 'secret'))

    @classmethod
    def forwarder(cls, ca, secret):
        f = alert_forward.Forwarder(cls.relay_url, 'tak-1', secret, ca)
        srv = alert_forward.Server(('127.0.0.1', 0), alert_forward.make_handler(f))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        return srv

    @classmethod
    def tearDownClass(cls):
        for s in (cls.console, cls.relay, cls.fwd):
            s.shutdown()
            s.server_close()
        shutil.rmtree(cls.d)

    def setUp(self):
        self.console_got.clear()

    def post(self, port, path, body):
        req = urllib.request.Request('http://127.0.0.1:%d%s' % (port, path), data=json.dumps(body).encode(),
                                     headers={'Content-Type': 'application/json'}, method='POST')
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            with e:
                return e.code, json.loads(e.read())

    def test_an_alert_reaches_the_console_as_guard_dog_would_send_it_there(self):
        status, body = self.post(self.fwd.server_address[1], EMAIL, {'subject': 'Disk', 'body': 'b', 'to': ''})
        self.assertEqual((status, body), (200, {'success': True, 'suppressed': False}))
        self.assertEqual(self.console_got, [(EMAIL, {'subject': '[tak-1] Disk', 'body': 'b'},
                                             '127.0.0.1', None)])

    def test_the_relay_checks_the_secret_before_the_input(self):
        # What the playbook's check sends: no subject. Nothing reaches the console.
        # A refusal of the relay's own is a 502 to the sender: Guard Dog's text sender takes a 4xx
        # for "SMS is not set up" and records nothing.
        self.assertEqual(self.post(self.fwd.server_address[1], EMAIL, {}), (502, {'error': 'no subject'}))
        self.assertEqual(self.console_got, [])

    def test_the_wrong_secret_is_refused(self):
        p = os.path.join(self.d, 'wrong')
        with open(p, 'w') as f:
            f.write('e' * 64)
        srv = self.forwarder(os.path.join(self.d, 'relay.crt'), p)
        try:
            self.assertEqual(self.post(srv.server_address[1], SMS, {'subject': 's'}), (502, {'error': 'Forbidden'}))
        finally:
            srv.shutdown()
            srv.server_close()
        self.assertEqual(self.console_got, [])

    def test_a_relay_with_another_certificate_is_not_trusted(self):
        srv = self.forwarder(os.path.join(self.d, 'other.crt'), os.path.join(self.d, 'secret'))
        try:
            status, body = self.post(srv.server_address[1], EMAIL, {'subject': 's'})
        finally:
            srv.shutdown()
            srv.server_close()
        self.assertEqual(status, 502)
        self.assertIn('CERTIFICATE_VERIFY_FAILED', body['error'])
        self.assertEqual(self.console_got, [])

    def test_https_first_is_refused_at_once_as_guard_dogs_senders_expect(self):
        # send-alert-email.sh and sms_send.py try HTTPS first and fall back to HTTP only when it
        # got no answer at all: the TLS hello must fail fast, not after their 5-10 s timeout.
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        start = time.monotonic()
        with self.assertRaises((ssl.SSLError, OSError)):
            with socket.create_connection(('127.0.0.1', self.fwd.server_address[1]), timeout=5) as s:
                with ctx.wrap_socket(s) as t:
                    t.sendall(b'GET / HTTP/1.0\r\n\r\n')
                    t.recv(10)
        self.assertLess(time.monotonic() - start, 2)
        # And the HTTP POST right after it works.
        self.assertEqual(self.post(self.fwd.server_address[1], EMAIL, {'subject': 's'})[0], 200)

    @unittest.skipIf(shutil.which('curl') is None, 'needs curl')
    def test_curl_as_send_alert_email_sh_runs_it(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d)
        body = os.path.join(d, 'body.json')
        with open(body, 'w') as f:
            json.dump({'subject': 'from curl', 'body': 'x', 'to': ''}, f)
        port = self.fwd.server_address[1]

        def curl(scheme):
            r = subprocess.run(['curl', '-s', '-k', '-X', 'POST', '%s://127.0.0.1:%d%s' % (scheme, port, EMAIL),
                                '-H', 'Content-Type: application/json', '-d', '@' + body,
                                '-o', os.path.join(d, 'out'), '-w', '%{http_code}',
                                '--connect-timeout', '5', '--max-time', '15'],
                               capture_output=True, text=True)
            return r.stdout

        start = time.monotonic()
        self.assertEqual(curl('https'), '000')       # "no HTTP response at all": falls back
        self.assertLess(time.monotonic() - start, 3)
        self.assertEqual(curl('http'), '200')
        with open(os.path.join(d, 'out')) as f:
            self.assertIn('"success": true', f.read())
        self.assertEqual(self.console_got[0][1]['subject'], '[tak-1] from curl')

    def test_slow_clients_cannot_hold_it(self):
        relay = alert_relay.Relay(members_file(tempfile.mkdtemp(dir=self.d), {}))
        srv = alert_relay.TLSServer(('127.0.0.1', 0), alert_relay.make_handler(relay),
                                    alert_relay.server_context(os.path.join(self.d, 'relay.crt'),
                                                               os.path.join(self.d, 'relay.key')),
                                    max_connections=2, connection_secs=2)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        ctx = ssl.create_default_context(cafile=os.path.join(self.d, 'relay.crt'))
        port = srv.server_address[1]

        def tls():
            return ctx.wrap_socket(socket.create_connection(('127.0.0.1', port), timeout=6), server_hostname='127.0.0.1')

        slow = [tls(), socket.create_connection(('127.0.0.1', port), timeout=6)]     # one says no hello
        for s in slow:
            self.addCleanup(s.close)
        time.sleep(0.3)
        with self.assertRaises(OSError):
            tls()                               # a third: closed at once
        start = time.monotonic()
        with self.assertRaises(OSError):        # a byte now and then: cut off all the same
            while time.monotonic() - start < 6:
                slow[0].sendall(b'P')
                time.sleep(0.2)
        self.assertLess(time.monotonic() - start, 4)
        time.sleep(0.5)
        with tls() as s:
            s.sendall(b'GET / HTTP/1.0\r\n\r\n')
            self.assertIn(b' 404 ', s.recv(100))

    def test_the_relay_only_speaks_tls(self):
        with self.assertRaises((urllib.error.URLError, OSError, ConnectionError)):
            urllib.request.urlopen('http://127.0.0.1:%d%s' % (self.relay.server_address[1], EMAIL),
                                   data=b'{}', timeout=5).read()


def ansible_task(role, tasks, name):
    with open(os.path.join(HERE, '..', 'ansible', 'roles', role, 'tasks', tasks)) as f:
        found = []

        def walk(items):
            for t in items:
                if t.get('name') == name:
                    found.append(t)
                walk(t.get('block', []))
        walk(yaml.safe_load(f))
    assert len(found) == 1, (tasks, name, len(found))
    return found[0]


@unittest.skipIf(yaml is None or not all(map(shutil.which, ('ansible-playbook', 'openssl', 'ip'))),
                 'needs PyYAML, ansible-playbook, openssl and ip')
class TestThePlaybooks(unittest.TestCase):
    """The playbooks' own tasks, run: the secret as a member's play makes it, its hash as the
    management VM's play records it, and the relay taking what the forwarder sends."""

    def play(self, d, tasks, **variables):
        for t in tasks:
            t.pop('no_log', None)
            t.pop('when', None)
        with open(os.path.join(d, 'inv.yml'), 'w') as f:
            yaml.safe_dump({'all': {'vars': {'ansible_connection': 'local', 'ansible_python_interpreter': sys.executable},
                                    'hosts': {h: {'ansible_host': h + '.example.com'} for h in ('mgmt', 'tak-1', 'tak-2', 'tak-3')}}}, f)
        with open(os.path.join(d, 'p.yml'), 'w') as f:
            yaml.safe_dump([{'hosts': 'mgmt', 'gather_facts': False, 'vars': variables, 'tasks': tasks}], f)
        r = subprocess.run(['ansible-playbook', '-i', 'inv.yml', 'p.yml'], cwd=d, capture_output=True, text=True,
                           timeout=120, env=dict(os.environ, ANSIBLE_LOCAL_TEMP=d, ANSIBLE_REMOTE_TEMP=d, HOME=d))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)

    def test_the_relay_takes_the_secret_the_playbooks_made(self):
        p = lambda n: os.path.join(self.d, n)  # noqa: E731
        with open(p('members.json'), 'w') as f:
            json.dump({'tak-2': {'sha256': 'f' * 64, 'addr': '192.0.2.22'}, 'gone': {'sha256': 'e' * 64, 'addr': '192.0.2.99'}}, f)
        relay = ('cluster_ops_site', 'alert_relay.yml')
        hashes = ansible_task(*relay, "Each member's secret, as its hash, and its address towards this VM")
        # tak-2 has no secret now (as when it cannot be reached), tak-3 never had one.
        hashes['ansible.builtin.shell'] = hashes['ansible.builtin.shell'].replace(
            '{{ car_secret_file | quote }}', "{{ (car_secret_file if item == 'tak-1' else '/nowhere') | quote }}")
        members = ansible_task(*relay, 'The members file')
        for k in ('owner', 'group'):
            del members['ansible.builtin.copy'][k]
        self.play(self.d, [ansible_task('tak_cluster_guard', 'alert_secret.yml', 'The secret, made once'),
                           hashes, ansible_task(*relay, 'The members file as it was'),
                           ansible_task(*relay, "Each member's entry"), members],
                  caf_secret_file=p('secret'), car_secret_file=p('secret'), car_members_file=p('members.json'),
                  car_members=['tak-1', 'tak-2', 'tak-3'], car_address='127.0.0.1')
        with open(p('members.json')) as f:
            made = json.load(f)
        self.assertEqual(set(made), {'tak-1', 'tak-2'})
        self.assertEqual(made['tak-2'], {'sha256': 'f' * 64, 'addr': '192.0.2.22'})
        # Its address as the connection has it, not its ansible_host (a name here).
        self.assertEqual(made['tak-1']['addr'], '127.0.0.1')
        secret = alert_forward.read_secret(p('secret'))
        self.assertEqual(len(secret), 64)
        self.assertEqual(alert_relay.authenticate(made, 'tak-1', 'Bearer ' + secret, '127.0.0.1'), 'tak-1')
        self.assertIsNone(alert_relay.authenticate(made, 'tak-1', 'Bearer ' + secret, '192.0.2.5'))

    def test_the_rules_of_another_port_or_a_member_gone_go(self):
        task = ansible_task('cluster_ops_site', 'alert_relay_firewall.yml', 'Rules for another port or a member that left go')
        out = os.path.join(self.d, 'out.json')
        added = ("Added user rules (see 'ufw status' for running firewall):\n"
                 "ufw allow 22/tcp\n"
                 "ufw allow from 192.0.2.21 to any port 5012 proto tcp comment 'cluster alert relay'\n"
                 "ufw allow from 192.0.2.22 to any port 5012 proto tcp comment 'cluster alert relay'\n"
                 "ufw allow from 192.0.2.21 to any port 5999 proto tcp comment 'cluster alert relay'\n"
                 "ufw allow from 192.0.2.23 to any port 389 proto tcp comment 'TAK cluster sign-in (Ansible)'\n")
        for wanted, gone in ((['192.0.2.21'], [['192.0.2.22', '5012'], ['192.0.2.21', '5999']]),
                             ([], [['192.0.2.21', '5012'], ['192.0.2.22', '5012'], ['192.0.2.21', '5999']])):
            self.play(self.d, [{'ansible.builtin.copy': {'dest': out, 'content': task['loop'].replace('| list }}', '| list | to_json }}')},
                                'vars': dict(task['vars'], car_ufw={'stdout': added})}], car_wanted=wanted, car_port=5012)
            with open(out) as f:
                self.assertEqual(json.load(f), gone)


class TestGuardAlert(unittest.TestCase):
    """tcg_alert in lib.sh: through the forwarder when alert-relay.env says so."""

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)
        p = lambda *a: os.path.join(self.d, *a)  # noqa: E731
        for sub in ('etc', 'gd', 'bin', 'opt'):
            os.makedirs(p(sub))
        self.calls = p('calls')
        with open(p('gd', 'send-alert-email.sh'), 'w') as f:
            f.write('#!/bin/sh\necho "email port=${CONSOLE_PORT:-unset} $1" >> "$CALLS"\ncat > /dev/null\n')
        with open(p('gd', 'sms_send.sh'), 'w') as f:
            f.write('#!/bin/sh\necho "gd-sms $1" >> "$CALLS"\n')
        with open(p('opt', 'alert_forward.py'), 'w') as f:
            f.write('import os, sys\nopen(os.environ["CALLS"], "a").write('
                    '"fwd-sms port=%s %s %s\\n" % (os.environ.get("ALERT_FORWARD_PORT"), sys.argv[1], sys.argv[2]))\n')
        for s in ('gd/send-alert-email.sh', 'gd/sms_send.sh'):
            os.chmod(p(s), 0o755)
        with open(p('bin', 'logger'), 'w') as f:
            f.write('#!/bin/sh\n')
        os.chmod(p('bin', 'logger'), 0o755)
        self.p = p

    def alert(self):
        env = {'PATH': '%s:/usr/bin:/bin:%s' % (self.p('bin'), os.path.dirname(sys.executable)),
               'CALLS': self.calls, 'TCG_ETC': self.p('etc'), 'TCG_DIR': self.p('opt'), 'GD_DIR': self.p('gd'),
               'TCG_STATE': self.p('state'), 'TCG_LOGDIR': self.p('log'), 'TCG_RUN': self.p('run'),
               'TCG_SERVER': 'tak-1'}
        subprocess.run(['bash', '-c', '. "$1"; tcg_alert "Cluster down" "the body"', '_',
                        os.path.join(GUARD, 'lib.sh')], env=env, check=True, timeout=30)
        return open(self.calls).read().splitlines()

    def test_without_the_relay_as_before(self):
        self.assertEqual(self.alert(), ['email port=unset Cluster down', 'gd-sms Cluster down'])

    def test_with_the_relay_both_go_to_the_forwarder(self):
        with open(self.p('etc', 'alert-relay.env'), 'w') as f:
            f.write('# managed\nTCG_ALERT_PORT=5011\n')
        calls = self.alert()
        self.assertEqual(calls[0], 'email port=5011 Cluster down')
        self.assertTrue(calls[1].startswith('fwd-sms port=5011 send-sms Cluster down'), calls)
        self.assertEqual(len(calls), 2)

    def test_a_port_that_is_not_a_number_is_ignored(self):
        with open(self.p('etc', 'alert-relay.env'), 'w') as f:
            f.write('TCG_ALERT_PORT=5011; rm -rf /\n')
        self.assertEqual(self.alert(), ['email port=unset Cluster down', 'gd-sms Cluster down'])


if __name__ == '__main__':
    unittest.main()

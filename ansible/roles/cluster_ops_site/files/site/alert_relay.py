#!/usr/bin/env python3
# cluster-TAK: the members' alert relay on the management VM (roles/cluster_ops_site,
# tasks/alert_relay.yml; docs/cluster-guard.md, "Alerts").
"""The cluster members' Guard Dog and cluster guard alerts, sent on through this VM's infra-TAK
console.

A member's infra-TAK console is stopped (tasks/member_console.yml), and Guard Dog sends its
alerts by POSTing to that console on the member's loopback. On each member a small forwarder
(roles/tak_cluster_guard/files/alert_forward.py) takes those POSTs instead and sends them here,
over TLS, with the member's name and its own secret. This relay checks them and POSTs them to
this VM's console on its loopback, exactly as Guard Dog would on this VM, so the alert goes out
through the console's Email Relay (or SMS) to the console's own recipient.

    POST /api/guarddog/send-alert-email   {"subject", "body", "to"}   (Guard Dog's email; its "to"
                                          is dropped: this console's own recipient gets it)
    POST /api/guarddog/send-sms           {"subject", "body"}         (Guard Dog's text)
    X-Cluster-Member: <member name>
    Authorization: Bearer <the member's secret>

Every request must name a member in the members file, from that member's address when the file
lists one, with the secret whose SHA-256 the file holds. The subject is prefixed with the
member's name (from the file, never from the request). Each member has its own rate limit. The
console's answer goes back as it came (its status and JSON body: success, suppressed, held), so
Guard Dog's scripts on the member log and record the outcome as they would locally; no answer
from the console is a 502. An answer of the relay's own (a refusal, no console) carries
X-Cluster-Relay: refused, so the forwarder can tell it from the console's.

Settings come from the environment (the systemd unit):
  ALERT_RELAY_BIND, ALERT_RELAY_PORT        where it listens (TLS)
  ALERT_RELAY_CERT, ALERT_RELAY_KEY         its certificate, which the members pin
  ALERT_RELAY_MEMBERS                       {"<member>": {"sha256": "<hex>", "addr": "<ip>"}}
  ALERT_RELAY_CONSOLE_PORT                  this VM's console (5001)
  ALERT_RELAY_BURST, ALERT_RELAY_REFILL     the rate limit: BURST alerts at once, then one
                                            more every REFILL seconds
"""
import hashlib
import hmac
import http.client
import json
import logging
import os
import re
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PATHS = {
    # path: (subject limit, body limit, seconds for the console). The limits as the console cuts
    # them. The seconds nest: Guard Dog's sender waits 15 s for an email and 10 s for a text, the
    # member's forwarder 14 and 9, so the console's answer still gets back.
    '/api/guarddog/send-alert-email': (200, 50000, 12),
    '/api/guarddog/send-sms': (100, 1600, 7),
}
MAX_BODY = 64 * 1024
MAX_CONNECTIONS = 32
CONNECTION_SECS = 25          # a connection's longest: its request (10 s), then the console
REFUSED = 'X-Cluster-Relay'
NAME_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')

log = logging.getLogger('cluster-alert-relay')


def _clean(text):
    """One line: no control characters (a subject becomes an email header)."""
    return ' '.join(re.sub(r'[\x00-\x1f\x7f]', ' ', text).split())


class Members:
    """The members file, read again when it changes (a member added needs no restart)."""

    def __init__(self, path):
        self.path = path
        self._stamp = None
        self._members = {}
        self._lock = threading.Lock()

    def get(self):
        try:
            st = os.stat(self.path)
            stamp = (st.st_mtime_ns, st.st_size)
        except OSError:
            return {}
        with self._lock:
            if stamp != self._stamp:
                try:
                    with open(self.path, encoding='utf-8') as f:
                        data = json.load(f)
                    self._members = {k: v for k, v in data.items()
                                     if NAME_RE.match(k) and isinstance(v, dict)
                                     and re.fullmatch(r'[0-9a-f]{64}', str(v.get('sha256', '')))}
                except (OSError, ValueError, AttributeError):
                    self._members = {}
                self._stamp = stamp
            return self._members


class RateLimit:
    """A token bucket per key: burst at once, then one every refill seconds."""

    def __init__(self, burst, refill, clock=time.monotonic):
        self.burst, self.refill, self.clock = float(burst), float(refill), clock
        self._buckets = {}
        self._lock = threading.Lock()

    def allow(self, key):
        now = self.clock()
        with self._lock:
            tokens, last = self._buckets.get(key, (self.burst, now))
            tokens = min(self.burst, tokens + (now - last) / self.refill)
            ok = tokens >= 1
            self._buckets[key] = (tokens - 1 if ok else tokens, now)
            return ok


def authenticate(members, name, auth_header, remote):
    """-> the member's name when the request is that member's, else None."""
    if not NAME_RE.match(name or ''):
        return None
    m = members.get(name)
    if not m:
        return None
    if m.get('addr') and m['addr'] != remote:
        return None
    scheme, _, secret = (auth_header or '').partition(' ')
    if scheme != 'Bearer' or not secret:
        return None
    got = hashlib.sha256(secret.strip().encode()).hexdigest()
    return name if hmac.compare_digest(got, m['sha256']) else None


def validate(path, raw):
    """-> (payload for the console, error). Guard Dog's JSON: strings only, nothing else."""
    try:
        data = json.loads(raw.decode('utf-8'))
    except (UnicodeDecodeError, ValueError):
        return None, 'the body is not JSON'
    if not isinstance(data, dict):
        return None, 'the body is not a JSON object'
    allowed = {'subject', 'body'} | ({'to'} if path.endswith('send-alert-email') else set())
    if set(data) - allowed:
        return None, 'unexpected fields: ' + ', '.join(sorted(set(data) - allowed))[:100]
    for k, v in data.items():
        if not isinstance(v, str):
            return None, '%s is not a string' % k
    subject = _clean(data.get('subject', ''))
    if not subject:
        return None, 'no subject'
    return {'subject': subject, 'body': data.get('body', '')}, None


def prefixed(member, subject, limit):
    """The member's name first, inside the console's limit (the name is never cut)."""
    head = '[%s] ' % member
    return head + subject[:max(0, limit - len(head))]


def forward(console_port, path, payload, timeout=None):
    """POST to this VM's console as Guard Dog does: HTTPS first (its self-signed certificate,
    loopback), HTTP only when HTTPS never took the request. -> (status, body bytes); status None
    when the console did not answer. timeout (PATHS) is for both together."""
    data = json.dumps(payload).encode()
    end = time.monotonic() + (timeout or PATHS[path][2])
    for scheme in ('https', 'http'):
        req = urllib.request.Request('%s://127.0.0.1:%d%s' % (scheme, console_port, path), data=data,
                                     headers={'Content-Type': 'application/json'}, method='POST')
        ctx = None
        if scheme == 'https':
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        try:
            with urllib.request.urlopen(req, timeout=max(0.1, end - time.monotonic()), context=ctx) as resp:
                return resp.status, resp.read(65536)
        except urllib.error.HTTPError as e:
            with e:
                return e.code, e.read(65536) if e.fp else b''
        except urllib.error.URLError:
            if end - time.monotonic() < 1:
                break
            continue        # the connection or the sending failed: it has no alert
        except (OSError, http.client.HTTPException, ValueError):
            break           # sent, no whole answer: it may have the alert, never sent twice
    return None, b''


class Relay:
    def __init__(self, members_path, console_port=5001, burst=20, refill=30, clock=time.monotonic,
                 forward_fn=forward):
        self.members = Members(members_path)
        self.console_port = console_port
        self.limit = RateLimit(burst, refill, clock)
        self.forward = forward_fn

    def handle(self, path, headers, raw, remote):
        """-> (status, JSON-able dict or raw bytes)."""
        if path not in PATHS:
            return 404, {'error': 'not found'}
        name = authenticate(self.members.get(), headers.get('X-Cluster-Member', ''),
                            headers.get('Authorization', ''), remote)
        if name is None:
            log.warning('refused an alert from %s: not a member, or the wrong secret', remote)
            return 403, {'error': 'Forbidden'}
        payload, err = validate(path, raw)
        if err:
            log.warning('refused an alert from %s: %s', name, err)
            return 400, {'error': err}
        if not self.limit.allow(name):
            log.warning('rate limit: alert from %s not sent: %s', name, payload['subject'][:120])
            return 429, {'error': 'rate limit for %s: alert not sent' % name}
        subj_limit, body_limit, _ = PATHS[path]
        payload['subject'] = prefixed(name, payload['subject'], subj_limit)
        payload['body'] = payload['body'][:body_limit]
        status, body = self.forward(self.console_port, path, payload)
        if status is None:
            log.warning('alert from %s not sent: this VM\'s console did not answer on :%d: %s',
                        name, self.console_port, payload['subject'][:120])
            return 502, {'error': 'the management console did not answer on :%d' % self.console_port}
        log.info('alert from %s: console answered HTTP %d: %s', name, status, payload['subject'][:120])
        return status, body


def make_handler(relay):
    class Handler(BaseHTTPRequestHandler):
        server_version = 'cluster-alert-relay'
        sys_version = ''
        protocol_version = 'HTTP/1.0'
        timeout = 10                        # for the request; the console's answer is forward()'s

        def log_message(self, fmt, *args):  # requests are logged by Relay, without headers
            pass

        def _send(self, status, body):
            refused = not isinstance(body, (bytes, bytearray))      # else the console's own answer
            if refused:
                body = json.dumps(body).encode()
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            if refused:
                self.send_header(REFUSED, 'refused')
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            try:
                length = int(self.headers.get('Content-Length', ''))
            except ValueError:
                return self._send(411, {'error': 'Content-Length required'})
            if length < 0 or length > MAX_BODY:
                return self._send(413, {'error': 'too large'})
            raw = self.rfile.read(length)
            status, body = relay.handle(self.path, self.headers, raw,
                                        self.client_address[0].removeprefix('::ffff:'))    # bound to ::
            self._send(status, body)

        def do_GET(self):
            self._send(404, {'error': 'not found'})

    return Handler


class TLSServer(ThreadingHTTPServer):
    """The TLS handshake in each request's own thread, so a slow client holds up nobody; at most
    MAX_CONNECTIONS at once, none longer than CONNECTION_SECS (a client sending a byte now and
    then never runs into the socket's own timeout)."""
    daemon_threads = True

    def __init__(self, addr, handler, ctx, max_connections=MAX_CONNECTIONS, connection_secs=CONNECTION_SECS):
        self.ctx = ctx
        self.connection_secs = connection_secs
        self.slots = threading.BoundedSemaphore(max_connections)
        super().__init__(addr, handler)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            log.warning('refused a connection from %s: too many open', client_address[0])
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def finish_request(self, request, client_address):
        # A second handle on the socket: wrap_socket takes the first one's.
        raw = socket.socket(fileno=os.dup(request.fileno()))
        deadline = threading.Timer(self.connection_secs, self._cut, [raw])
        deadline.daemon = True
        deadline.start()
        try:
            request.settimeout(10)
            with self.ctx.wrap_socket(request, server_side=True) as tls:
                self.RequestHandlerClass(tls, client_address, self)
        except OSError:             # no TLS, gone, or cut off
            pass
        finally:
            deadline.cancel()
            raw.close()

    @staticmethod
    def _cut(sock):
        try:
            sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def server_context(cert, key):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(cert, key)
    return ctx


def main():
    logging.basicConfig(level=logging.INFO, format='%(message)s', stream=sys.stdout)
    env = os.environ.get
    relay = Relay(env('ALERT_RELAY_MEMBERS', '/etc/cluster-ops-site/alert-relay-members.json'),
                  int(env('ALERT_RELAY_CONSOLE_PORT', '5001')),
                  int(env('ALERT_RELAY_BURST', '20')), float(env('ALERT_RELAY_REFILL', '30')))
    ctx = server_context(env('ALERT_RELAY_CERT', '/etc/cluster-ops-site/alert-relay.crt'),
                         env('ALERT_RELAY_KEY', '/etc/cluster-ops-site/alert-relay.key'))
    bind = env('ALERT_RELAY_BIND', '0.0.0.0')
    if ':' in bind:
        TLSServer.address_family = socket.AF_INET6
    srv = TLSServer((bind, int(env('ALERT_RELAY_PORT', '5012'))), make_handler(relay), ctx)
    log.info('cluster alert relay on %s:%s, to the console on :%s', bind, env('ALERT_RELAY_PORT', '5012'),
             relay.console_port)
    srv.serve_forever()


if __name__ == '__main__':
    main()

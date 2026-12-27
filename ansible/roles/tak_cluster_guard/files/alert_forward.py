#!/usr/bin/env python3
# cluster-TAK: a cluster member's alert forwarder (roles/tak_cluster_guard, tasks/alert_forward.yml;
# docs/cluster-guard.md, "Alerts").
"""Guard Dog's alerts from this member, to the cluster's alert relay on the management VM.

This member's infra-TAK console is stopped (tasks/member_console.yml), and Guard Dog's senders
(send-alert-email.sh, sms_send.py) POST to that console on 127.0.0.1:$CONSOLE_PORT. Their units
get CONSOLE_PORT pointed here instead (systemd drop-ins), and the cluster guard's tcg_alert does
the same, so this takes the same two POSTs on the loopback:

    POST /api/guarddog/send-alert-email   {"subject", "body", "to"}
    POST /api/guarddog/send-sms           {"subject", "body"}

and sends them to the relay (roles/cluster_ops_site/files/site/alert_relay.py) over TLS, the
relay's certificate pinned, with this member's name and secret. The relay's answer comes back
as it came (the management console's: success, suppressed, held, an error), so Guard Dog's
scripts log it and write their delivery record as they would with a local console. No answer
from the relay is a 502 with the reason, and so is a refusal by the relay itself (the wrong
secret, the rate limit): Guard Dog's text sender takes a 4xx for "SMS is not set up" and records
nothing.

A quiet window open on this member (gd-quiet.sh: the cluster operations open one around a planned
stop) holds its alerts here, answered as the console answers: the management console knows only
its own window.

Plain HTTP on the loopback only. Guard Dog's senders try HTTPS first: a TLS hello is closed at
once, so they fall back to HTTP without waiting out their timeout. Like the console, a request
from anywhere but the loopback, or through a proxy (X-Forwarded-For), is refused.

Settings come from the environment (the systemd unit):
  ALERT_FORWARD_PORT            where it listens on 127.0.0.1 (5011)
  ALERT_FORWARD_RELAY           the relay, https://<management address>:<port>
  ALERT_FORWARD_MEMBER          this member's name
  ALERT_FORWARD_CA              the relay's certificate (pinned)
  ALERT_FORWARD_SECRET_FILE     this member's secret; by default the unit's credential
                                ($CREDENTIALS_DIRECTORY/secret)

    alert_forward.py send-sms <subject> <body file>    the cluster guard's text, through the
                                                       running forwarder
"""
import http.client
import json
import logging
import os
import socket
import ssl
import sys
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# path: seconds for the relay's answer, inside Guard Dog's own (15 s for an email, 10 s for a text)
# and past the relay's for the console (12 and 7).
PATHS = {'/api/guarddog/send-alert-email': 14.0, '/api/guarddog/send-sms': 9.0}
# As infra-TAK reads it (app.py _gd_quiet_state): "<start> <end> <reason>", at most 4 hours.
QUIET_WINDOW = '/var/lib/takguard/quiet_window'
QUIET_MAX_S = 4 * 3600
MAX_BODY = 64 * 1024
TLS_HANDSHAKE = 0x16

log = logging.getLogger('cluster-alert-forward')


def read_secret(path):
    with open(path, encoding='utf-8') as f:
        return f.read(512).strip()


def relay_context(cafile):
    """Only the relay's own certificate, its address checked against it."""
    ctx = ssl.create_default_context(cafile=cafile)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    return ctx


def quiet(path=QUIET_WINDOW, now=None):
    """The reason of this member's open quiet window, or None. Anything unreadable, expired or
    over-long is no window: the failure direction is an alert too many."""
    now = time.time() if now is None else now
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            parts = f.read(512).split(None, 2)
        start, end = int(parts[0]), int(parts[1])
    except (OSError, ValueError, IndexError):
        return None
    if start <= now + 60 and now < end and 0 < end - start <= QUIET_MAX_S:
        return ' '.join(''.join(parts[2:]).split())[:120] or 'planned work'
    return None


def send_to_relay(relay, path, raw, member, secret, ctx, deadline=None, clock=time.monotonic,
                  sleep=time.sleep):
    """-> (status, body bytes). Tried again only while no connection to the relay comes about (a
    member booting before its network is up): once the relay may have the alert it is never sent
    twice."""
    end = clock() + (deadline or PATHS[path])
    err = 'not tried'
    while True:
        left = end - clock()
        if left <= 1:
            break
        req = urllib.request.Request(relay.rstrip('/') + path, data=raw, method='POST', headers={
            'Content-Type': 'application/json', 'X-Cluster-Member': member,
            'Authorization': 'Bearer ' + secret})
        try:
            with urllib.request.urlopen(req, timeout=left, context=ctx) as resp:
                return resp.status, resp.read(65536)
        except urllib.error.HTTPError as e:
            with e:
                body = e.read(65536) if e.fp else b''
                return 502 if e.headers.get('X-Cluster-Relay') == 'refused' else e.code, body
        except urllib.error.URLError as e:
            err = '%s: %s' % (type(e.reason).__name__, e.reason)
            # A certificate that is not the relay's will not be by trying again.
            if not isinstance(e.reason, ssl.SSLError) and end - clock() > 3:
                sleep(2)
                continue
            break
        except (OSError, http.client.HTTPException, ValueError) as e:
            err = '%s: %s' % (type(e).__name__, e)      # sent, no whole answer: it may have it
            break
    body = json.dumps({'error': 'the cluster alert relay did not answer (%s)' % err[:160]}).encode()
    return 502, body


class Forwarder:
    def __init__(self, relay, member, secret_file, cafile, send=send_to_relay, quiet_file=QUIET_WINDOW):
        self.quiet_file = quiet_file
        self.relay, self.member, self.secret_file = relay, member, secret_file
        self.ctx = relay_context(cafile) if cafile else None
        self.send = send

    def handle(self, method, path, headers, raw, remote):
        if remote not in ('127.0.0.1', '::1') or headers.get('X-Forwarded-For'):
            return 403, b'{"error": "Forbidden"}'
        if method != 'POST' or path not in PATHS:
            return 404, b'{"error": "not found: this is the cluster alert forwarder, not the console"}'
        reason = quiet(self.quiet_file) if raw.strip() != b'{}' else None      # {}: the playbook's check
        if reason:
            log.info('%s held: quiet window (%s)', path.rsplit('/', 1)[-1], reason)
            return 200, json.dumps({'success': True, 'suppressed': True, 'held': True,
                                    'reason': 'quiet window on this member: ' + reason}).encode()
        try:
            secret = read_secret(self.secret_file)
        except OSError:
            secret = ''
        if not secret:
            log.warning('alert not sent: no secret in %s', self.secret_file)
            return 502, b'{"error": "the alert forwarder has no secret for the relay"}'
        status, body = self.send(self.relay, path, raw, self.member, secret, self.ctx)
        log.info('%s -> relay HTTP %d', path.rsplit('/', 1)[-1], status)
        return status, body


def make_handler(fwd):
    class Handler(BaseHTTPRequestHandler):
        server_version = 'cluster-alert-forward'
        sys_version = ''
        protocol_version = 'HTTP/1.0'

        def log_message(self, fmt, *args):
            pass

        def handle(self):
            # A TLS hello (Guard Dog tries HTTPS first): close now, so it falls back to HTTP
            # at once instead of waiting for a request line that never comes.
            try:
                self.connection.settimeout(10)
                first = self.connection.recv(1, socket.MSG_PEEK)
            except OSError:
                return
            if not first or first[0] == TLS_HANDSHAKE:
                return
            super().handle()

        def _reply(self, status, body):
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _do(self):
            raw = b''
            if self.command == 'POST':
                try:
                    length = int(self.headers.get('Content-Length', ''))
                except ValueError:
                    return self._reply(411, b'{"error": "Content-Length required"}')
                if length < 0 or length > MAX_BODY:
                    return self._reply(413, b'{"error": "too large"}')
                raw = self.rfile.read(length)
            status, body = fwd.handle(self.command, self.path, self.headers, raw, self.client_address[0])
            self._reply(status, body)

        do_POST = do_GET = do_HEAD = _do

    return Handler


class Server(ThreadingHTTPServer):
    daemon_threads = True


def send_sms_cli(subject, body_file, port):
    """The cluster guard's text, through the running forwarder (exit 0 sent, 3 not or held)."""
    try:
        with open(body_file, encoding='utf-8', errors='replace') as f:
            body = f.read()
    except OSError:
        body = subject
    data = json.dumps({'subject': subject, 'body': body}).encode()
    req = urllib.request.Request('http://127.0.0.1:%d/api/guarddog/send-sms' % port, data=data,
                                 headers={'Content-Type': 'application/json'}, method='POST')
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            held = json.loads(resp.read(65536) or b'{}').get('held')
            return 0 if resp.status == 200 and not held else 3
    except (OSError, http.client.HTTPException, ValueError, AttributeError):
        return 3


def main(argv):
    env = os.environ.get
    port = int(env('ALERT_FORWARD_PORT', '5011'))
    if len(argv) >= 4 and argv[1] == 'send-sms':
        return send_sms_cli(argv[2], argv[3], port)
    logging.basicConfig(level=logging.INFO, format='%(message)s', stream=sys.stdout)
    secret_file = env('ALERT_FORWARD_SECRET_FILE') or os.path.join(env('CREDENTIALS_DIRECTORY', ''), 'secret')
    fwd = Forwarder(env('ALERT_FORWARD_RELAY', ''), env('ALERT_FORWARD_MEMBER', ''), secret_file,
                    env('ALERT_FORWARD_CA', '/etc/tak-cluster-guard/alert-relay.crt'))
    srv = Server(('127.0.0.1', port), make_handler(fwd))
    log.info('cluster alert forwarder on 127.0.0.1:%d, to %s as %s', port, fwd.relay, fwd.member)
    srv.serve_forever()
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))

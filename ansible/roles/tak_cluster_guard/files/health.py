#!/usr/bin/env python3
"""The TAK cluster guard's health endpoint (tak-cluster-guard-health.service). Managed by
cluster-TAK (roles/tak_cluster_guard).

    GET /health   200 when this member should take clients, 503 when not (JSON: every check)
    GET /cluster  the watch's findings on this member, no secrets, for the other members (the
                  grid size, the user-file digest, the canary, whether it restarts or drains)
                  and for people and monitoring. "age" is how old the findings are by this
                  host's clock. Findings older than STATE_MAX_AGE_S are not published:
                  the page then says "stale": true and only whether a restart is under way or
                  a drain has begun, so no member acts on what another found minutes ago.

The load balancers go by /health. It answers 503 when:
- takserver-messaging is not active, 8089 or 8443 is not listening, or the messaging or API
  JVM is missing (messaging opens 8089 well before the API listens on 8443);
- a planned stop has begun (start.sh drain);
- the watch (watch.sh, every 20 s) says: in the minority, messaging off NATS, the Ignite
  server left out of the grid, new clients without subscriptions, CoT not delivered, or the
  watch is restarting part of the member. (A failure the watch finds on most members at once is
  cluster-wide: it reports it, and does not fail /health for it.)
A missing or stale watch state never fails it: a watch that stopped running must not take
every member out of the load balancers at once.

Standard library only. Each connection has its own thread and a deadline; the answer is kept
for a few seconds, so a busy load balancer does not run the checks for every request.
"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import socket
import subprocess
import threading
import time

STATE_DIR = os.environ.get('TCG_STATE', '/var/lib/tak-cluster-guard')
CLUSTER_STATE = os.path.join(STATE_DIR, 'cluster-state.json')
# While a member still runs infra-TAK's Guard Dog with the cluster features (before infra-TAK is
# moved to a release without them), its watch writes here and the guard's own watch waits.
FORK_STATE = '/var/lib/takguard/cluster-state.json'
DRAIN_FLAG = os.path.join(os.environ.get('TCG_RUN', '/run/tak-cluster-guard'), 'drain')
PORT = int(os.environ.get('TCG_HEALTH_PORT', '8098'))

STATE_MAX_AGE_S = 60          # the watch runs every 20 s; older is not an answer
RESTART_MAX_AGE_S = 1800      # a restart run's longest (the watch service's TimeoutStartSec)
CHECK_TIMEOUT_S = 5
CACHE_TTL_S = 3
REQUEST_TIMEOUT_S = 5
REQUEST_DEADLINE_S = 10
MAX_CONNECTIONS = 64

PUBLIC = ('at', 'role', 'components', 'members', 'reachable', 'quorum_enforced', 'quorum_ok',
          'nats_link', 'nats_link_ok', 'grid_servers', 'grid_ok', 'users', 'users_ok', 'userfile',
          'userfile_peers', 'userfile_agree', 'subscription_failures', 'subscriptions_ok',
          'subscriptions_failing', 'subscriptions_cluster_wide',
          'delivery', 'delivery_ok', 'delivery_cluster_wide', 'canary_name', 'canary_seq',
          'canary_misses', 'delivery_peers', 'delivery_peers_seen', 'missing', 'draining',
          'restarting', 'claiming')


def _run(cmd):
    """One check command; None when it did not finish in time or could not start."""
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=CHECK_TIMEOUT_S)
    except (subprocess.TimeoutExpired, OSError):
        return None


def _ok(cmd):
    r = _run(cmd)
    return bool(r) and r.returncode == 0


def _listening(port):
    r = _run(['ss', '-ltnH', 'sport = :%d' % port])
    return bool(r) and 'LISTEN' in (r.stdout or '')


def read_state():
    """The watch's state, or None when there is none or it is not JSON."""
    path = CLUSTER_STATE if os.path.exists(CLUSTER_STATE) or not os.path.exists(FORK_STATE) else FORK_STATE
    try:
        with open(path) as f:
            state = json.load(f)
        return state if isinstance(state, dict) else None
    except (OSError, ValueError):
        return None


def watch_checks(now=None):
    """The watch's verdicts, or {} when there is none fresh enough to trust."""
    state = read_state()
    if state is None:
        return {}
    age = _age(state, now)
    if age is None:
        return {}
    # One only about to (claiming) still serves, and may give way to another: all of them at 503 for
    # those seconds would leave the load balancers nothing.
    if (state.get('restarting') is True and state.get('claiming') is not True
            and -STATE_MAX_AGE_S <= age <= RESTART_MAX_AGE_S):
        return {'not_restarting': False}
    if abs(age) > STATE_MAX_AGE_S:          # stale, or from ahead of a clock stepped back
        return {}
    return {'quorum': state.get('quorum_ok') is not False,
            'nats_link': state.get('nats_link_ok') is not False,
            'grid': state.get('grid_ok') is not False,
            'subscriptions': state.get('subscriptions_ok') is not False,
            'delivery': state.get('delivery_ok') is not False}


def run_checks():
    checks = {
        'takserver_messaging': _ok(['systemctl', 'is-active', '--quiet', 'takserver-messaging']),
        'port_8089': _listening(8089),
        'port_8443': _listening(8443),
        'messaging': _ok(['pgrep', '-f', 'spring.profiles.active=messaging']),
        'api': _ok(['pgrep', '-f', 'spring.profiles.active=api']),
        'in_service': not os.path.exists(DRAIN_FLAG),
    }
    checks.update(watch_checks())
    checks['healthy'] = all(checks.values())
    return checks


def _age(state, now=None):
    """Seconds since the watch wrote the state, or None when it has no usable time."""
    try:
        return (now or time.time()) - float(state['at'])
    except (KeyError, TypeError, ValueError):
        return None


def _drain(now=None):
    """What /cluster says of a drain: how long it has lasted, so the others stop waiting for one
    somebody forgot."""
    try:
        since = os.stat(DRAIN_FLAG).st_mtime
    except OSError:
        return {}
    return {'draining': True, 'draining_for': max(0, int((now or time.time()) - since))}


def public_state(now=None):
    """The watch's state for /cluster: whole while fresh; when stale only what a peer must still
    respect (a restart under way, a drain)."""
    state = read_state()
    age = None if state is None else _age(state, now)
    if age is None or abs(age) > STATE_MAX_AGE_S:
        page = {'stale': True}
        if age is not None:
            page['at'], page['age'] = state['at'], int(age)
            if state.get('restarting') is True and -STATE_MAX_AGE_S <= age <= RESTART_MAX_AGE_S:
                page['restarting'] = True
                if state.get('claiming') is True:
                    page['claiming'] = True
        return page | _drain(now)
    page = {k: state[k] for k in PUBLIC if k in state}
    page['age'], page['stale'] = max(0, int(age)), False
    return page | _drain(now)


_cache_lock = threading.Lock()
_cache = {'at': None, 'checks': None}


def cached_checks():
    """At most CACHE_TTL_S old. One caller at a time runs them; the others get the last answer."""
    answer, at = _cache['checks'], _cache['at']
    if answer is not None and time.monotonic() - at < CACHE_TTL_S:
        return dict(answer)
    if not _cache_lock.acquire(blocking=answer is None):
        return dict(answer)
    try:
        if _cache['at'] is None or time.monotonic() - _cache['at'] >= CACHE_TTL_S:
            _cache['checks'], _cache['at'] = run_checks(), time.monotonic()
        return dict(_cache['checks'])
    finally:
        _cache_lock.release()


class Handler(BaseHTTPRequestHandler):
    timeout = REQUEST_TIMEOUT_S

    def setup(self):
        super().setup()
        self._deadline = threading.Timer(REQUEST_DEADLINE_S, self._too_slow)
        self._deadline.daemon = True
        self._deadline.start()

    def _too_slow(self):
        try:
            self.connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def finish(self):
        self._deadline.cancel()
        try:
            super().finish()
        except OSError:
            pass

    def log_message(self, format, *args):  # noqa: A002
        pass

    def _answer(self, body):
        if self.path == '/health':
            checks = cached_checks()
            return 200 if checks['healthy'] else 503, checks
        if self.path == '/cluster':
            return 200, public_state()
        return 404, {'error': 'not found'}

    def _send(self, with_body):
        code, data = self._answer(with_body)
        payload = json.dumps(data).encode() + b'\n'
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        if with_body:
            self.wfile.write(payload)

    def do_GET(self):  # noqa: N802
        self._send(True)

    def do_HEAD(self):  # noqa: N802
        self._send(False)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64
    _busy = 0
    _busy_lock = threading.Lock()

    def process_request(self, request, client_address):
        with self._busy_lock:
            if self._busy >= MAX_CONNECTIONS:
                self.shutdown_request(request)
                return
            self._busy += 1
        try:
            super().process_request(request, client_address)
        except Exception:
            with self._busy_lock:
                self._busy -= 1
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            with self._busy_lock:
                self._busy -= 1

    def handle_error(self, request, client_address):
        pass


if __name__ == '__main__':
    Server(('0.0.0.0', PORT), Handler).serve_forever()

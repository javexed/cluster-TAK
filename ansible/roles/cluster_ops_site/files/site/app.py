# cluster-TAK: Cluster operations site (roles/cluster_ops_site).
"""The cluster's operations and monitoring tools, on the management VM, behind the infra-TAK
console's Caddy.

Caddy signs the user in first (Authentik's check when the console has it, otherwise basic
auth), then hands this app the user's name in X-Cluster-Ops-User and a secret only the two
hold in X-Cluster-Ops-Proxy-Auth. This app listens on 127.0.0.1 only, and answers nothing
without both: a request that did not come through Caddy's sign-in gets 403.

What it does is what the cluster console pages of the infra-TAK cluster build did:
  - Cluster operations: the runner's list (/etc/infratak/cluster-ops.json), one run at a time,
    its journal, and the file a run makes;
  - each monitoring tool's page (Nuthatch: its hosts, problems and TAK cluster diagram through
    its read-only token; Grafana: whether it answers), with a link to the tool.

Settings come from the environment (the systemd unit): CLUSTER_OPS_SITE_PREFIX (the path under
the console's name, /cluster), CLUSTER_OPS_SITE_PORT, CLUSTER_OPS_SITE_PROXY_SECRET_FILE.
"""
import hmac
import logging
import os
import re
import subprocess
import time

from flask import (Blueprint, Flask, abort, jsonify, render_template, request,
                   send_from_directory)

import cluster_ops

PREFIX = '/' + os.environ.get('CLUSTER_OPS_SITE_PREFIX', '/cluster').strip('/')
PORT = int(os.environ.get('CLUSTER_OPS_SITE_PORT', '5081'))
SECRET_FILE = os.environ.get('CLUSTER_OPS_SITE_PROXY_SECRET_FILE', '/etc/cluster-ops-site/proxy-secret')
USER_HEADER = 'X-Cluster-Ops-User'
SECRET_HEADER = 'X-Cluster-Ops-Proxy-Auth'
# A POST must carry this header: a browser sends it cross-site only after a CORS preflight,
# which this app never answers, so another site cannot start an operation in the user's name.
CSRF_HEADER = 'X-Cluster-Ops'

log = logging.getLogger('cluster-ops-site')

ABOUT = {
    'nuthatch': 'Is every VM and service of the cluster up: the TAK members, the database cluster, '
                'the load balancers and the cluster\'s own VMs, checked every minute from this host.',
    'grafana': 'Observability: every cluster VM\'s metrics and logs, and TAK\'s and PostgreSQL\'s, '
               'kept for weeks, with dashboards, through OpenTelemetry.',
}


def _secret():
    try:
        with open(SECRET_FILE, encoding='utf-8') as f:
            return f.read(256).strip()
    except OSError:
        return ''


bp = Blueprint('ops', __name__)


@bp.before_request
def signed_in_through_caddy():
    """Only what Caddy passed after its sign-in, from this host."""
    if request.remote_addr not in ('127.0.0.1', '::1'):
        abort(403)
    want = _secret()
    got = request.headers.get(SECRET_HEADER, '')
    if not want or not hmac.compare_digest(want.encode(), got.encode()):
        abort(403)
    if not request.headers.get(USER_HEADER, '').strip():
        abort(403)
    if request.method not in ('GET', 'HEAD'):
        if request.headers.get(CSRF_HEADER) != '1':
            abort(403)
        origin = request.headers.get('Origin')
        if origin and re.sub(r'^https?://', '', origin).rstrip('/') != request.host:
            abort(403)


def _user():
    return request.headers.get(USER_HEADER, '').strip()[:100]


def _conf_or_404():
    conf = cluster_ops.load()
    if conf is None:
        return None, (jsonify({'error': 'No cluster operations on this host.'}), 404)
    return conf, None


def _running():
    """-> the run id of the operation running now, or ''."""
    r = subprocess.run(['systemctl', 'list-units', '--plain', '--no-legend', '--all',
                        '--state=active,activating,deactivating', cluster_ops.UNIT_GLOB],
                       capture_output=True, text=True, timeout=15)
    m = re.search(r'infratak-cluster-op@([0-9a-f]{16})\.service', r.stdout or '')
    return m.group(1) if m else ''


def _status(run_id, started=None, lines=3000):
    """-> {"state": running|ok|failed, "result", "log"} of one run."""
    unit = cluster_ops.UNIT.format(run_id)
    active = subprocess.run(['systemctl', 'show', '-p', 'ActiveState', '--value', unit],
                            capture_output=True, text=True, timeout=15).stdout.strip()
    j = subprocess.run(['journalctl', '-u', unit, '--no-pager', '-o', 'short-iso', '-n', str(lines)],
                       capture_output=True, text=True, timeout=30)
    text = j.stdout if j.returncode == 0 else ''
    state, line = cluster_ops.result(text)
    if state is None:
        # No result line: running, just started, or stopped from outside (a timeout, a kill).
        just_started = started is not None and time.time() - started < 30
        if active in ('active', 'activating', 'deactivating') or just_started:
            state = 'running'
        else:
            state, line = 'failed', 'the run ended without a result: see the log'
    return {'state': state, 'result': line, 'log': text}


def _start(op, values, user):
    """Start one run of a checked operation -> (run id, the run already running, error)."""
    try:
        with cluster_ops.start_lock():
            running = _running()
            if running:
                return '', running, ''
            run_id = cluster_ops.new_run_id()
            cluster_ops.write_request(run_id, op['id'], values)
            r = subprocess.run(['systemctl', 'start', '--no-block', cluster_ops.UNIT.format(run_id)],
                               capture_output=True, text=True, timeout=30)
            if r.returncode != 0:
                return run_id, '', (r.stderr or r.stdout or 'systemctl start failed').strip()[-500:]
            log.warning('%s started %s %s, run %s', user, op['id'],
                        ' '.join(f'{k}={v}' for k, v in values.items()), run_id)
            # Started with --no-block: hold the lock until systemd lists the run, so the next
            # request sees it.
            for _ in range(40):
                if _running():
                    break
                time.sleep(0.25)
    except OSError as e:
        return '', '', f'Cannot write the request: {e}'
    return run_id, '', ''


# --- pages -----------------------------------------------------------------------------------

@bp.route('/')
def ops_page():
    conf = cluster_ops.load()
    if conf is None:
        abort(404)
    nh = cluster_ops.monitoring_tool(conf, 'nuthatch')
    return render_template('ops.html', base=PREFIX, cluster=conf['cluster'], user=_user(),
                           tools=conf['monitoring'], nuthatch_health=bool(nh and nh.get('api')))


@bp.route('/monitoring/<tool_id>')
def monitoring_page(tool_id):
    conf = cluster_ops.load()
    tool = cluster_ops.monitoring_tool(conf, tool_id) if conf else None
    if tool is None:
        abort(404)
    return render_template('monitoring.html', base=PREFIX, cluster=conf['cluster'], user=_user(),
                           tools=conf['monitoring'], tool=tool,
                           # A tool the list names that this site has no words for.
                           about=ABOUT.get(tool['id'], f"{tool.get('label') or tool['id']}, a monitoring tool of the cluster."))


# --- API -------------------------------------------------------------------------------------

@bp.route('/api/ops')
def ops_list():
    conf, err = _conf_or_404()
    if err:
        return err
    return jsonify({'cluster': conf['cluster'], 'operations': conf['operations'],
                    'running': _running(), 'runs': cluster_ops.runs()})


@bp.route('/api/ops/<op_id>/run', methods=['POST'])
def ops_run(op_id):
    conf, err = _conf_or_404()
    if err:
        return err
    data = request.get_json(silent=True) or {}
    try:
        op = cluster_ops.operation(conf, op_id)
        values = cluster_ops.check_vars(op, data.get('vars') or {})
    except cluster_ops.Refused as e:
        return jsonify({'success': False, 'error': str(e)}), 400
    run_id, running, error = _start(op, values, _user())
    if running:
        return jsonify({'success': False, 'running': running,
                        'error': 'Another cluster operation is running; wait for it to end.'}), 409
    if error:
        return jsonify({'success': False, 'run': run_id, 'error': error}), 500
    return jsonify({'success': True, 'run': run_id})


@bp.route('/api/runs/<run_id>')
def run_status(run_id):
    conf, err = _conf_or_404()
    if err:
        return err
    req = cluster_ops.read_request(run_id)
    if req is None:
        return jsonify({'error': 'No such run.'}), 404
    status = _status(run_id, cluster_ops.started(run_id))
    try:
        op = cluster_ops.operation(conf, req.get('op'))
        path = cluster_ops.artifact_path(op, req.get('vars') or {}, run_id)
    except cluster_ops.Refused:
        path = None
    status.update(run=run_id, op=req.get('op'), vars=req.get('vars') or {},
                  artifact=bool(path and os.path.isfile(path)))
    return jsonify(status)


@bp.route('/api/runs/<run_id>/artifact')
def run_artifact(run_id):
    conf, err = _conf_or_404()
    if err:
        return err
    req = cluster_ops.read_request(run_id) or {}
    try:
        op = cluster_ops.operation(conf, req.get('op'))
    except cluster_ops.Refused:
        return jsonify({'error': 'No such run.'}), 404
    path = cluster_ops.artifact_path(op, req.get('vars') or {}, run_id)
    if not path or not os.path.isfile(path):
        return jsonify({'error': 'This run made no file.'}), 404
    return send_from_directory(os.path.dirname(path), os.path.basename(path), as_attachment=True)


@bp.route('/api/monitoring/<tool_id>')
def monitoring_status(tool_id):
    conf, err = _conf_or_404()
    if err:
        return err
    tool = cluster_ops.monitoring_tool(conf, tool_id)
    if tool is None:
        return jsonify({'error': 'No such monitoring tool on this host.'}), 404
    return jsonify(cluster_ops.monitoring_status(tool))


@bp.route('/api/monitoring/nuthatch/health')
def nuthatch_health():
    """Every host's state and the services not OK, from Nuthatch's API with the site's read-only
    token. Asked from here: the browser never sees the token."""
    conf, err = _conf_or_404()
    if err:
        return err
    tool = cluster_ops.monitoring_tool(conf, 'nuthatch')
    if tool is None:
        return jsonify({'error': 'No such monitoring tool on this host.'}), 404
    return jsonify(cluster_ops.cached(('nuthatch-health', tool['url']), 15,
                                      lambda: cluster_ops.nuthatch_health(tool)))


@bp.route('/api/monitoring/nuthatch/diagram')
def nuthatch_diagram():
    """The TAK cluster diagram, drawn by Nuthatch in the states of what it shows. The page shows
    the SVG in a sandboxed frame only."""
    conf, err = _conf_or_404()
    if err:
        return err
    tool = cluster_ops.monitoring_tool(conf, 'nuthatch')
    if tool is None:
        return jsonify({'error': 'No such monitoring tool on this host.'}), 404
    return jsonify(cluster_ops.cached(('nuthatch-diagram', tool['url']), 15,
                                      lambda: cluster_ops.nuthatch_diagram(tool)))


def create_app():
    app = Flask(__name__)
    app.register_blueprint(bp, url_prefix=PREFIX)

    @app.after_request
    def headers(resp):
        resp.headers['Cache-Control'] = 'no-store'
        resp.headers['X-Content-Type-Options'] = 'nosniff'
        resp.headers['X-Frame-Options'] = 'DENY'
        resp.headers['Referrer-Policy'] = 'same-origin'
        # The pages' own script and style only; the Nuthatch diagram is a sandboxed srcdoc frame.
        resp.headers['Content-Security-Policy'] = (
            "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; "
            "img-src 'self' data:; frame-src 'self' about:; frame-ancestors 'none'; base-uri 'none'; "
            "form-action 'self'")
        return resp
    return app


app = create_app()


if __name__ == '__main__':
    logging.basicConfig(level=logging.INFO, format='%(message)s')
    from waitress import serve
    serve(app, host='127.0.0.1', port=PORT, threads=8, ident='cluster-ops-site')

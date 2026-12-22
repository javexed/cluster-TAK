# cluster-TAK: Cluster operations site (roles/cluster_ops_site). Run as root, hourly
# (cluster-web-cert-follow.timer), only where the console is a plain infra-TAK one.
"""Send a new web certificate to the members' 8446.

Once the members serve the console's certificate for the cluster's name (the web-cert
operation recorded "install" in /var/lib/infratak-ops/web-cert.json), and the console now holds
another one for that name (Caddy renewed it, or one was uploaded), start the web-cert operation:
the connector is already set, so the members restart one at a time. The first install restarts
the whole cluster, so the deployment or the operator starts that one, never this.

The console of the infra-TAK cluster build did this itself every hour; a plain console does not.

  python3 web_cert_follow.py <the console's directory>
"""
import hashlib
import json
import os
import re
import ssl
import subprocess
import sys
import tempfile
import time

import cluster_ops

RETRY_S = 24 * 3600                      # a run that failed is tried again a day later
MEMORY = '/var/lib/cluster-ops-site/web-cert-follow.json'
CADDY_CERTS = '/var/lib/caddy/.local/share/caddy/certificates'


def leaf_sha256(pem):
    """The SHA-256 of a PEM file's first certificate (the leaf), hex, or ''."""
    m = re.search(r'-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----', pem or '', re.S)
    if not m:
        return ''
    try:
        return hashlib.sha256(ssl.PEM_cert_to_DER_cert(m.group(0))).hexdigest()
    except ValueError:
        return ''


def cert_names(pem):
    """The DNS names and the CN of a PEM file's first certificate."""
    m = re.search(r'-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----', pem or '', re.S)
    if not m:
        return []
    with tempfile.NamedTemporaryFile('w', suffix='.pem') as f:
        f.write(m.group(0))
        f.flush()
        try:
            info = ssl._ssl._test_decode_cert(f.name)  # pylint: disable=protected-access
        except Exception:
            return []
    names = [v for k, v in info.get('subjectAltName', ()) if k == 'DNS']
    names += [v for rdn in info.get('subject', ()) for k, v in rdn if k == 'commonName']
    return names


def name_matches(pattern, name):
    pattern, name = pattern.lower(), name.lower()
    if pattern.startswith('*.'):
        return '.' in name and name.split('.', 1)[1] == pattern[2:]
    return pattern == name


def source(console_dir, name):
    """-> (the PEM the console holds for name, why there is none)."""
    try:
        with open(os.path.join(console_dir, '.config', 'settings.json'), encoding='utf-8') as f:
            mode = json.load(f).get('ssl_mode') or 'self-signed'
    except (OSError, ValueError):
        return '', "the console's settings cannot be read"
    if mode == 'custom':
        path = os.path.join(console_dir, '.config', 'ssl', 'custom-fullchain.pem')
    elif mode == 'fqdn':
        found = []
        try:
            for issuer in os.listdir(CADDY_CERTS):
                p = os.path.join(CADDY_CERTS, issuer, name, f'{name}.crt')
                if os.path.isfile(p):
                    found.append((os.path.getmtime(p), p))
        except OSError:
            pass
        if not found:
            return '', f'no certificate for {name} yet'
        path = max(found)[1]
    else:
        return '', f"the console's certificates are {mode}: 8446 keeps TAK Server's own"
    try:
        with open(path, encoding='utf-8') as f:
            pem = f.read()
    except OSError:
        pem = ''
    if not leaf_sha256(pem):
        return '', f'no certificate for {name} yet'
    return pem, ''


def running():
    r = subprocess.run(['systemctl', 'list-units', '--plain', '--no-legend', '--all',
                        '--state=active,activating,deactivating', cluster_ops.UNIT_GLOB],
                       capture_output=True, text=True, timeout=15)
    m = re.search(r'infratak-cluster-op@([0-9a-f]{16})\.service', r.stdout or '')
    return m.group(1) if m else ''


def follow(console_dir):
    """-> what happened, one line for the journal ('' when there is no cluster web certificate)."""
    conf = cluster_ops.load()
    wc = conf['web_cert'] if conf else None
    if not wc:
        return ''
    done = cluster_ops.web_cert_installed()
    if not done or done['action'] != 'install':
        return (f"The members' 8446 keeps TAK Server's own certificate until it is installed there: "
                f"Cluster operations, {wc['operation']}, install (the whole cluster restarts once).")
    pem, why = source(console_dir, wc['name'])
    if not pem:
        return f'Not sent to the members: {why}.'
    sha = leaf_sha256(pem)
    if sha == done['sha256']:
        return "Every member's 8446 already serves this certificate."
    if not any(name_matches(n, wc['name']) for n in cert_names(pem)):
        return f"Not sent to the members: it does not name {wc['name']}, the name devices connect to."
    try:
        with open(MEMORY, encoding='utf-8') as f:
            memory = json.load(f)
    except (OSError, ValueError):
        memory = {}
    if time.time() - float(memory.get(sha, 0)) < RETRY_S:
        return 'Already sent to the members: see Cluster operations.'
    op = cluster_ops.operation(conf, wc['operation'])
    values = cluster_ops.check_vars(op, {'web_cert_action': 'install'})
    with cluster_ops.start_lock():
        if running():
            return 'Another cluster operation is running: the members get it when that ends (checked hourly).'
        run_id = cluster_ops.new_run_id()
        cluster_ops.write_request(run_id, op['id'], values)
        r = subprocess.run(['systemctl', 'start', '--no-block', cluster_ops.UNIT.format(run_id)],
                           capture_output=True, text=True, timeout=30)
        if r.returncode != 0:
            return f'Could not send it to the members: {(r.stderr or r.stdout).strip()[-300:]}'
    memory = {k: v for k, v in memory.items() if time.time() - float(v) < RETRY_S}
    memory[sha] = time.time()
    os.makedirs(os.path.dirname(MEMORY), mode=0o700, exist_ok=True)
    with open(MEMORY, 'w', encoding='utf-8') as f:
        json.dump(memory, f)
    return (f"A new certificate for {wc['name']}: sent to every member's 8446, Cluster operations "
            f"run {run_id} (the members restart one at a time).")


if __name__ == '__main__':
    print(follow(sys.argv[1] if len(sys.argv) > 1 else '/opt/infratak') or 'No cluster web certificate here.')

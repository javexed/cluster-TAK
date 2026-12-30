"""Tests for roles/cluster_ops_site: the Cluster operations site, its Caddyfile reader, its
Caddy includes and the web-cert follower.

    python3 -m unittest discover -s tests

The app's own tests need Flask (python3-flask); without it they are skipped.
"""
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True

ROLE = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'cluster_ops_site')
SITE = os.path.join(ROLE, 'files', 'site')
READER = os.path.join(ROLE, 'files', 'caddy-console-site')
sys.path.insert(0, SITE)
import cluster_ops  # noqa: E402
import web_cert_follow  # noqa: E402

try:
    import flask  # noqa: F401
    HAVE_FLASK = True
except ImportError:
    HAVE_FLASK = False

OPS = {
    'version': 1, 'cluster': 'tak',
    'operations': [
        {'id': 'restart', 'label': 'Ordered restart', 'confirm': 'Restarts.'},
        {'id': 'heap', 'label': 'Heap', 'vars': {'heap_gb': {'type': 'int', 'min': 2, 'max': 64}}},
        {'id': 'client-cert', 'label': 'Cert', 'artifact': '{cert_name}.p12',
         'vars': {'cert_name': {'type': 'string', 'pattern': '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'}}},
        {'id': 'web-cert', 'label': 'Web cert',
         'vars': {'web_cert_action': {'type': 'enum', 'values': ['install', 'revert']}}},
    ],
    'monitoring': [
        {'id': 'nuthatch', 'label': 'Nuthatch', 'url': 'https://nuthatch.example.com/',
         'status': 'http://127.0.0.1:6559/metrics',
         'site': {'name': 'nuthatch.example.com', 'upstream': 'http://127.0.0.1:7780',
                  'allowed_from': ['192.0.2.0/24'], 'authentik': {'secret_header': 'X-Nuthatch-Proxy-Auth'}}},
        {'id': 'grafana', 'label': 'Grafana', 'url': 'https://grafana.example.com/',
         'status': 'http://192.0.2.6:3000/api/health',
         'site': {'name': 'grafana.example.com', 'upstream': 'http://192.0.2.6:3000', 'allowed_from': []}},
    ],
    'web_cert': {'name': 'tak.example.com', 'upstream': '192.0.2.20:8446', 'operation': 'web-cert'},
}

CADDYFILE = """# infra-TAK - Auto-generated Caddyfile
{
    local_certs
}
import /etc/caddy/snippets.d/*.caddy

infratak.example.com {
    import /etc/caddy/sites.d/infratak.example.com/*.caddy
    route /health* {
        reverse_proxy 127.0.0.1:8080
    }
    route {
        reverse_proxy /outpost.goauthentik.io/* 127.0.0.1:9090
        route @needs_sso {
            forward_auth 127.0.0.1:9090 {
                uri /outpost.goauthentik.io/auth/caddy
            }
            @ak_other_app not header X-Authentik-Meta-App infratak
        }
        reverse_proxy 127.0.0.1:5001 {
            transport http {
                tls
            }
        }
    }
}

grafana.example.com {
    reverse_proxy http://192.0.2.6:3000
}
"""


class Library(unittest.TestCase):
    """cluster_ops.py as the site uses it (ported from the console's; the runner is the authority)."""

    def test_values_are_checked_as_the_runner_checks_them(self):
        conf = {'operations': [dict(o, vars=o.get('vars', {}), artifact=o.get('artifact', ''))
                               for o in OPS['operations']], 'monitoring': [], 'web_cert': None}
        heap = cluster_ops.operation(conf, 'heap')
        self.assertEqual(cluster_ops.check_vars(heap, {'heap_gb': '8'}), {'heap_gb': 8})
        for bad in ({'heap_gb': 1}, {'heap_gb': 'x'}, {}, {'heap_gb': 8, 'other': 1}):
            with self.assertRaises(cluster_ops.Refused):
                cluster_ops.check_vars(heap, bad)
        cert = cluster_ops.operation(conf, 'client-cert')
        with self.assertRaises(cluster_ops.Refused):
            cluster_ops.check_vars(cert, {'cert_name': '../x'})
        with self.assertRaises(cluster_ops.Refused):
            cluster_ops.operation(conf, 'nope')

    def test_a_result_line_ends_a_run(self):
        self.assertEqual(cluster_ops.result('a\n2026-01-01T00:00:00 host x[1]: RESULT ok\n'),
                         ('ok', 'RESULT ok'))
        self.assertEqual(cluster_ops.result('RESULT failed at step 3')[0], 'failed')
        self.assertEqual(cluster_ops.result('still going'), (None, ''))

    def test_requests_and_runs(self):
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(os.path.join(d, 'requests'))
            run = cluster_ops.new_run_id()
            cluster_ops.write_request(run, 'heap', {'heap_gb': 8}, state=d)
            self.assertEqual(cluster_ops.read_request(run, state=d), {'op': 'heap', 'vars': {'heap_gb': 8}})
            self.assertEqual([r['id'] for r in cluster_ops.runs(state=d)], [run])
            with self.assertRaises(FileExistsError):
                cluster_ops.write_request(run, 'heap', {}, state=d)
            with cluster_ops.start_lock(state=d):
                pass
            self.assertIsNone(cluster_ops.read_request('../etc', state=d))

    def test_an_artifact_stays_in_its_run(self):
        op = {'artifact': '{cert_name}.p12'}
        self.assertTrue(cluster_ops.artifact_path(op, {'cert_name': 'a1'}, 'ab' * 8, state='/s')
                        .endswith('/s/out/' + 'ab' * 8 + '/a1.p12'))
        self.assertIsNone(cluster_ops.artifact_path(op, {'cert_name': '../x'}, 'ab' * 8))
        self.assertIsNone(cluster_ops.artifact_path(op, {'cert_name': 'a'}, 'nothex'))

    def test_only_a_root_owned_list_is_trusted(self):
        with tempfile.NamedTemporaryFile('w', suffix='.json', delete=False) as f:
            json.dump(OPS, f)
        try:
            # Owned by the test's user, not root: no operations.
            if os.getuid() != 0:
                self.assertIsNone(cluster_ops.load(f.name))
            real = os.lstat

            def as_root(path, *a, **k):
                st = real(path, *a, **k)
                return os.stat_result((0o100640, *st[1:4], 0, *st[5:]))
            with mock.patch('os.lstat', as_root):
                conf = cluster_ops.load(f.name)
            self.assertEqual([o['id'] for o in conf['operations']], ['restart', 'heap', 'client-cert', 'web-cert'])
            self.assertEqual(conf['web_cert']['name'], 'tak.example.com')
            self.assertEqual(conf['monitoring'][0]['site']['authentik'], {'secret_header': 'X-Nuthatch-Proxy-Auth'})
        finally:
            os.unlink(f.name)


class Reader(unittest.TestCase):
    """files/caddy-console-site: the console's site, its sign-in, and the cluster's sites to write."""

    def read(self, caddyfile, ops=None, secrets=()):
        with tempfile.TemporaryDirectory() as d:
            cf, oj = os.path.join(d, 'Caddyfile'), os.path.join(d, 'ops.json')
            with open(cf, 'w') as f:
                f.write(caddyfile)
            with open(oj, 'w') as f:
                json.dump(ops if ops is not None else OPS, f)
            for s in secrets:
                open(os.path.join(d, f'infratak-proxy-auth-{s}'), 'w').close()
            out = subprocess.run([sys.executable, READER, '5001', cf, oj, d], capture_output=True,
                                 text=True, check=True).stdout
        return json.loads(out)

    def test_the_console_site_and_its_authentik_check(self):
        r = self.read(CADDYFILE)
        self.assertEqual(r['host'], 'infratak.example.com')
        self.assertEqual(r['authentik'], '127.0.0.1:9090')
        self.assertEqual(r['app'], 'infratak')
        self.assertEqual(r['sites'], ['infratak.example.com', 'grafana.example.com'])

    def test_without_authentik(self):
        r = self.read('infratak.example.com {\n    reverse_proxy 127.0.0.1:5001\n}\n')
        self.assertEqual((r['host'], r['authentik'], r['app']), ('infratak.example.com', '', ''))

    def test_the_cluster_sites_the_caddyfile_lacks(self):
        r = self.read(CADDYFILE)
        names = [(s['kind'], s['name']) for s in r['cluster_sites']]
        # grafana.example.com is in the Caddyfile already: not written twice.
        self.assertEqual(names, [('tak', 'tak.example.com'), ('tool', 'nuthatch.example.com')])
        nh = r['cluster_sites'][1]
        # Authentik's check only once Caddy has the tool's secret.
        self.assertIsNone(nh['sso'])
        nh = self.read(CADDYFILE, secrets=['nuthatch'])['cluster_sites'][1]
        self.assertEqual(nh['sso'], {'secret_header': 'X-Nuthatch-Proxy-Auth'})
        self.assertEqual(nh['allowed_from'], ['192.0.2.0/24'])

    def test_no_list_no_sites(self):
        self.assertEqual(self.read(CADDYFILE, ops={})['cluster_sites'], [])


class Templates(unittest.TestCase):
    """The Caddy includes, rendered as Ansible renders them."""

    def render(self, name, **values):
        try:
            import jinja2
        except ImportError:
            self.skipTest('no jinja2')
        env = jinja2.Environment(loader=jinja2.FileSystemLoader(os.path.join(ROLE, 'templates')),
                                 trim_blocks=True, keep_trailing_newline=True)
        base = {'cluster_ops_site_prefix': '/cluster', 'cluster_ops_site_port': 5081,
                'cluster_ops_site_basic_user': 'ops', 'cops_caddy_home': '/var/lib/caddy'}
        return env.get_template(name).render(**base, **values)

    def test_the_console_route_signs_in_first(self):
        ak = self.render('caddy-console.caddy.j2', cops_caddy={'authentik': '127.0.0.1:9090', 'app': 'infratak'})
        self.assertIn('@cluster_ops_site path /cluster /cluster/*', ak)
        self.assertLess(ak.index('request_header -X-Cluster-Ops-User'), ak.index('forward_auth'))
        self.assertLess(ak.index('forward_auth'), ak.index('reverse_proxy 127.0.0.1:5081'))
        self.assertIn('not header X-Authentik-Meta-App infratak', ak)
        self.assertNotIn('basic_auth', ak)
        basic = self.render('caddy-console.caddy.j2', cops_caddy={'authentik': '', 'app': ''},
                            cops_basic_hash='$2a$14$abc')
        self.assertIn('basic_auth {\n        ops $2a$14$abc\n    }', basic)
        self.assertIn('X-Cluster-Ops-User {http.auth.user.id}', basic)
        self.assertNotIn('forward_auth', basic)

    def test_the_cluster_sites(self):
        sites = [{'kind': 'tak', 'name': 'tak.example.com', 'upstream': '192.0.2.20:8446'},
                 {'kind': 'tool', 'id': 'nuthatch', 'label': 'Nuthatch', 'name': 'nuthatch.example.com',
                  'upstream': 'http://127.0.0.1:7780', 'allowed_from': ['192.0.2.0/24'],
                  'sso': {'secret_header': 'X-Nuthatch-Proxy-Auth'}},
                 {'kind': 'tool', 'id': 'grafana', 'label': 'Grafana', 'name': 'grafana.example.com',
                  'upstream': 'http://192.0.2.6:3000', 'allowed_from': ['192.0.2.0/24'], 'sso': None}]
        out = self.render('caddy-sites.caddy.j2', cops_sites=sites, cops_caddy={'authentik': '127.0.0.1:9090'})
        self.assertIn('tak.example.com {', out)
        self.assertIn("# Nuthatch, the cluster's monitoring\nnuthatch.example.com {", out)
        nh = out[out.index('nuthatch.example.com {'):out.index('# Grafana')]
        # With the sign-in, the outside address is refused first, inside the route (Caddy runs a
        # route before a respond outside it).
        self.assertLess(nh.index('route {'), nh.index('respond @outside 403'))
        self.assertLess(nh.index('respond @outside 403'), nh.index('forward_auth'))
        self.assertIn('{file./var/lib/caddy/infratak-proxy-auth-nuthatch}', nh)
        gf = out[out.index('grafana.example.com {'):]
        self.assertIn('    respond @outside 403', gf)
        self.assertNotIn('forward_auth', gf)


class Follower(unittest.TestCase):
    def test_names(self):
        self.assertTrue(web_cert_follow.name_matches('*.example.com', 'tak.example.com'))
        self.assertFalse(web_cert_follow.name_matches('*.example.com', 'a.tak.example.com'))
        self.assertTrue(web_cert_follow.name_matches('TAK.example.com', 'tak.example.com'))
        self.assertEqual(web_cert_follow.leaf_sha256('no pem'), '')

    def test_nothing_without_a_web_certificate(self):
        with mock.patch.object(cluster_ops, 'load', return_value=None):
            self.assertEqual(web_cert_follow.follow('/nowhere'), '')

    def test_the_first_install_is_never_its(self):
        conf = {'web_cert': {'name': 'tak.example.com', 'upstream': '192.0.2.20:8446', 'operation': 'web-cert'}}
        with mock.patch.object(cluster_ops, 'load', return_value=conf), \
                mock.patch.object(cluster_ops, 'web_cert_installed', return_value=None):
            self.assertIn('until it is installed there', web_cert_follow.follow('/nowhere'))


@unittest.skipUnless(HAVE_FLASK, 'no Flask')
class App(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.secret = os.path.join(self.d.name, 'proxy-secret')
        with open(self.secret, 'w') as f:
            f.write('s3cret\n')
        os.environ['CLUSTER_OPS_SITE_PROXY_SECRET_FILE'] = self.secret
        sys.modules.pop('app', None)
        import app as app_module
        self.m = app_module
        self.c = app_module.app.test_client()
        self.ok = {'X-Cluster-Ops-User': 'alice', 'X-Cluster-Ops-Proxy-Auth': 's3cret'}

    def tearDown(self):
        self.d.cleanup()

    def conf(self):
        return {'cluster': 'tak', 'operations': [{'id': 'heap', 'label': 'Heap', 'confirm': '', 'artifact': '',
                                                  'vars': {'heap_gb': {'type': 'int', 'min': 2, 'max': 64}}}],
                'monitoring': [], 'web_cert': None}

    def test_nothing_without_caddys_sign_in(self):
        for headers in ({}, {'X-Cluster-Ops-User': 'alice'}, {'X-Cluster-Ops-Proxy-Auth': 's3cret'},
                        {'X-Cluster-Ops-User': 'alice', 'X-Cluster-Ops-Proxy-Auth': 'wrong'}):
            self.assertEqual(self.c.get('/cluster/', headers=headers).status_code, 403)
        self.assertEqual(self.c.get('/cluster/', headers=self.ok, environ_base={'REMOTE_ADDR': '192.0.2.9'}).status_code, 403)

    def test_a_post_needs_its_header(self):
        with mock.patch.object(cluster_ops, 'load', return_value=self.conf()):
            r = self.c.post('/cluster/api/ops/heap/run', json={'vars': {'heap_gb': 8}}, headers=self.ok)
            self.assertEqual(r.status_code, 403)
            r = self.c.post('/cluster/api/ops/heap/run', json={'vars': {'heap_gb': 8}},
                            headers=dict(self.ok, **{'X-Cluster-Ops': '1', 'Origin': 'https://evil.example.com'}))
            self.assertEqual(r.status_code, 403)

    def test_the_page_and_a_run(self):
        with mock.patch.object(cluster_ops, 'load', return_value=self.conf()):
            page = self.c.get('/cluster/', headers=self.ok)
            self.assertEqual(page.status_code, 200)
            self.assertIn(b'Signed in as alice', page.data)
            bad = self.c.post('/cluster/api/ops/heap/run', json={'vars': {'heap_gb': 1}},
                              headers=dict(self.ok, **{'X-Cluster-Ops': '1'}))
            self.assertEqual(bad.status_code, 400)
            with mock.patch.object(self.m, '_start', return_value=('ab' * 8, '', '')) as start:
                r = self.c.post('/cluster/api/ops/heap/run', json={'vars': {'heap_gb': 8}},
                                headers=dict(self.ok, **{'X-Cluster-Ops': '1'}))
            self.assertEqual(r.get_json(), {'success': True, 'run': 'ab' * 8})
            self.assertEqual(start.call_args[0][1:], ({'heap_gb': 8}, 'alice'))
            with mock.patch.object(self.m, '_start', return_value=('', 'cd' * 8, '')):
                r = self.c.post('/cluster/api/ops/heap/run', json={'vars': {'heap_gb': 8}},
                                headers=dict(self.ok, **{'X-Cluster-Ops': '1'}))
            self.assertEqual(r.status_code, 409)

    def test_a_monitoring_tool_without_its_own_words_still_has_a_page(self):
        conf = dict(self.conf(), monitoring=[{'id': 'other', 'label': 'Other', 'url': 'https://other.example.com/'}])
        with mock.patch.object(cluster_ops, 'load', return_value=conf):
            page = self.c.get('/cluster/monitoring/other', headers=self.ok)
        self.assertEqual(page.status_code, 200)
        self.assertIn(b'Other, a monitoring tool of the cluster.', page.data)

    def test_no_list_no_page(self):
        with mock.patch.object(cluster_ops, 'load', return_value=None):
            self.assertEqual(self.c.get('/cluster/', headers=self.ok).status_code, 404)
            self.assertEqual(self.c.get('/cluster/api/ops', headers=self.ok).status_code, 404)


if __name__ == '__main__':
    unittest.main()

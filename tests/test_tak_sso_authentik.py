"""Tests for files/tak_sso_authentik.py (cluster-sso.yml): TAK Server's Authentik application,
against a fake Authentik API on a local port, so its own HTTP calls are exercised too.

They need an infra-TAK checkout (TAK_SSO_INFRATAK, else TAK_CA_TOOL_INFRATAK, else ~/infra-TAK);
skipped without one.

    TAK_SSO_INFRATAK=~/infra-TAK python3 -m unittest discover -s tests
"""
import http.server
import importlib.util
import json
import os
import sys
import threading
import unittest
import urllib.parse

sys.dont_write_bytecode = True

INFRATAK = os.environ.get('TAK_SSO_INFRATAK', os.environ.get('TAK_CA_TOOL_INFRATAK', os.path.expanduser('~/infra-TAK')))
HAVE = os.path.isfile(os.path.join(INFRATAK, 'modules', 'takserver_sso.py'))
SCRIPT = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'files', 'tak_sso_authentik.py')


class FakeAuthentik:
    """Just enough of Authentik's API for the script: flows, scope mappings, key pairs, OAuth2
    providers, applications and the admin settings. Every write is recorded."""

    def __init__(self):
        self.providers, self.apps, self.keypairs, self.writes = {}, {}, [], []
        self.settings = {'default_user_change_username': True, 'default_user_change_name': True}
        self.next_pk = 10

    def handle(self, method, path, body):
        url = urllib.parse.urlparse(path)
        q = dict(urllib.parse.parse_qsl(url.query))
        p = url.path.removeprefix('/api/v3/')
        if method != 'GET':
            self.writes.append((method, p))
        if p == 'flows/instances/':
            slugs = {'authorization': ['default-provider-authorization-explicit-consent', 'default-provider-authorization-implicit-consent'],
                     'invalidation': ['default-invalidation-flow', 'default-provider-invalidation-flow']}[q['designation']]
            return 200, {'results': [{'pk': f'pk-{s}', 'slug': s} for s in slugs]}
        if p == 'propertymappings/provider/scope/':
            return 200, {'results': [{'pk': f'scope-{s}', 'scope_name': s, 'managed': f'goauthentik.io/providers/oauth2/scope-{s}'}
                                     for s in ('openid', 'profile', 'email', 'offline_access')]}
        if p == 'crypto/certificatekeypairs/':
            return 200, {'results': [k for k in self.keypairs if k['name'] == q.get('name')]}
        if p == 'crypto/certificatekeypairs/generate/':
            self.keypairs.append({'pk': 'kp-1', 'name': body['common_name']})
            return 200, {}
        if p == 'providers/oauth2/':
            if method == 'POST':
                pk = self.next_pk = self.next_pk + 1
                self.providers[pk] = dict(body, pk=pk, client_id=f'id-{pk}', client_secret=f'secret-{pk}')
                return 201, self.providers[pk]
            return 200, {'results': [v for v in self.providers.values() if q.get('search', '') in v['name']]}
        if p.startswith('providers/oauth2/'):
            pk = int(p.split('/')[2])
            if method == 'PATCH':
                self.providers[pk].update(body)
            if method == 'DELETE':
                del self.providers[pk]
                return 204, None
            return 200, self.providers[pk]
        if p == 'core/applications/':
            if method == 'POST':
                self.apps[body['slug']] = dict(body)
                return 201, body
            return 200, {'results': [a for a in self.apps.values() if a['slug'] == q.get('slug')]}
        if p.startswith('core/applications/'):
            slug = p.split('/')[2]
            if method == 'PATCH':
                self.apps[slug].update(body)
            if method == 'DELETE':
                del self.apps[slug]
                return 204, None
            return 200, self.apps[slug]
        if p == 'admin/settings/':
            if method == 'PATCH':
                self.settings.update(body)
            return 200, self.settings
        return 404, {'detail': f'no {method} {p}'}


@unittest.skipUnless(HAVE, f'no infra-TAK checkout at {INFRATAK}')
class TakSsoAuthentik(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.environ['TAK_SSO_INFRATAK'] = INFRATAK
        spec = importlib.util.spec_from_file_location('tak_sso_authentik', SCRIPT)
        cls.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.mod)

    def setUp(self):
        self.ak = ak = FakeAuthentik()

        class Handler(http.server.BaseHTTPRequestHandler):
            def _do(self):
                n = int(self.headers.get('Content-Length') or 0)
                body = json.loads(self.rfile.read(n)) if n else None
                assert self.headers['Authorization'] == 'Bearer tok'
                st, out = ak.handle(self.command, self.path, body)
                raw = json.dumps(out).encode() if out is not None else b''
                self.send_response(st)
                self.send_header('Content-Length', str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
            do_GET = do_POST = do_PATCH = do_DELETE = _do

            def log_message(self, *a):
                pass

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.mod.AK = f'http://127.0.0.1:{self.server.server_port}/api/v3/'
        self.mod.TOKEN = 'tok'
        self.mod.changed = False

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def present(self):
        self.mod.changed = False
        return self.mod.present('tak.lab', 'authentik.tak.home.arpa')

    def test_present_makes_infra_taks_application(self):
        out = self.present()
        self.assertTrue(out['changed'])
        (prov,) = self.ak.providers.values()
        self.assertEqual((out['client_id'], out['client_secret']), (prov['client_id'], prov['client_secret']))
        self.assertEqual(prov['name'], self.mod.sso.PROVIDER_NAME)
        self.assertEqual(prov['authorization_flow'], 'pk-default-provider-authorization-implicit-consent')
        self.assertEqual(prov['invalidation_flow'], 'pk-default-provider-invalidation-flow')
        self.assertEqual(prov['signing_key'], 'kp-1')
        self.assertEqual(sorted(prov['property_mappings']), ['scope-email', 'scope-openid', 'scope-profile'])
        self.assertEqual([u['url'] for u in prov['redirect_uris']], ['https://tak.lab/login/redirect'])
        self.assertEqual(self.ak.apps[self.mod.sso.SLUG]['provider'], prov['pk'])
        self.assertFalse(self.ak.settings['default_user_change_username'])

    def test_present_again_changes_nothing(self):
        self.present()
        before = len(self.ak.writes)
        out = self.present()
        self.assertFalse(out['changed'])
        self.assertEqual(len(self.ak.writes), before)

    def test_a_changed_provider_is_written_back(self):
        self.present()
        (prov,) = self.ak.providers.values()
        prov['redirect_uris'] = [{'matching_mode': 'strict', 'url': 'https://other/login/redirect'}]
        out = self.present()
        self.assertTrue(out['changed'])
        self.assertEqual([u['url'] for u in prov['redirect_uris']], ['https://tak.lab/login/redirect'])
        self.assertEqual(len(self.ak.providers), 1)

    def test_absent_takes_both_out(self):
        self.present()
        self.mod.changed = False
        self.assertEqual(self.mod.absent(), {'changed': True})
        self.assertEqual((self.ak.providers, self.ak.apps), ({}, {}))
        self.mod.changed = False
        self.assertEqual(self.mod.absent(), {'changed': False})

    def test_not_host_names_refused(self):
        with self.assertRaises(SystemExit):
            self.mod.present('https://tak.lab/', 'authentik.tak.home.arpa')


if __name__ == '__main__':
    unittest.main()

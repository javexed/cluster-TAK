"""Tests for roles/monitoring_agent/files/check_tak_number: the diagram's numbers (TAK clients,
load balancer sessions, database commits a second) from VictoriaMetrics.

    python3 -m unittest discover -s tests
"""
import contextlib
import http.server
import importlib.machinery
import importlib.util
import io
import json
import os
import sys
import threading
import unittest
import urllib.parse

sys.dont_write_bytecode = True

PLUGIN = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'monitoring_agent', 'files', 'check_tak_number')
_loader = importlib.machinery.SourceFileLoader('check_tak_number', PLUGIN)
_spec = importlib.util.spec_from_loader('check_tak_number', _loader)
ctn = importlib.util.module_from_spec(_spec)
_loader.exec_module(ctn)


class FakeVictoria(http.server.BaseHTTPRequestHandler):
    answers = {}
    asked = []

    def do_GET(self):
        query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)['query'][0]
        FakeVictoria.asked.append(query)
        result = [{'metric': {}, 'value': [0, v]} for v in FakeVictoria.answers.get(query, [])]
        body = json.dumps({'status': 'success', 'data': {'resultType': 'vector', 'result': result}}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def clients(host):
    return f'sum(haproxy_sessions_count{{haproxy_proxy_name="tak_cot",haproxy_service_name="{host}"}})'


class CheckTakNumber(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.HTTPServer(('127.0.0.1', 0), FakeVictoria)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = f'http://127.0.0.1:{cls.server.server_port}'

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        FakeVictoria.answers = {}
        FakeVictoria.asked = []

    def run_check(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = ctn.main(['check_tak_number', *args])
        return code, out.getvalue().strip()

    def test_clients(self):
        FakeVictoria.answers = {clients('tak-1'): ['3'], clients('tak-2'): ['1']}
        self.assertEqual(self.run_check('clients', 'tak-1', self.base), (0, 'OK - 3 TAK clients connected | clients=3;;;0'))
        self.assertEqual(self.run_check('clients', 'tak-2', self.base), (0, 'OK - 1 TAK client connected | clients=1;;;0'))

    def test_sessions_are_those_held_to_the_tak_hosts(self):
        FakeVictoria.answers = {ctn.NUMBERS['sessions'][0].format(h='lb-2'): ['36']}
        self.assertEqual(self.run_check('sessions', 'lb-2', self.base), (0, 'OK - 36 sessions open | sessions=36;;;0'))
        self.assertIn('haproxy_proxy_name=~"tak_.*"', FakeVictoria.asked[0])
        self.assertIn('haproxy_service_name!~"FRONTEND|BACKEND"', FakeVictoria.asked[0])

    def test_commits_a_second(self):
        FakeVictoria.answers = {ctn.NUMBERS['commits'][0].format(h='pg-1'): ['8.3466']}
        self.assertEqual(self.run_check('commits', 'pg-1', self.base), (0, 'OK - 8.3 commits a second | commits/s=8.3;;;0'))
        self.assertIn('rate(postgresql_commits_total{host_name="pg-1"}[5m])', FakeVictoria.asked[0])

    def test_no_number_is_unknown(self):
        code, out = self.run_check('clients', 'tak-1', self.base)
        self.assertEqual(code, 3)
        self.assertIn('no clients for tak-1', out)

    def test_no_victoria_is_unknown(self):
        code, out = self.run_check('commits', 'pg-1', 'http://127.0.0.1:9')
        self.assertEqual(code, 3)
        self.assertIn('did not answer', out)

    def test_only_its_own_numbers_and_names(self):
        for args in (['clients', 'x"} or vector(1) #'], ['memory', 'tak-1'], ['clients'], []):
            code, out = self.run_check(*args, self.base) if args else self.run_check()
            self.assertEqual(code, 3, args)
            self.assertIn('usage', out)
        self.assertEqual(FakeVictoria.asked, [])


if __name__ == '__main__':
    unittest.main()

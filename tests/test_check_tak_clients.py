"""Tests for roles/monitoring_agent/files/check_tak_clients: a TAK host's connected clients, from
the load balancers' HAProxy statistics in VictoriaMetrics.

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

PLUGIN = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'monitoring_agent', 'files', 'check_tak_clients')
_loader = importlib.machinery.SourceFileLoader('check_tak_clients', PLUGIN)
_spec = importlib.util.spec_from_loader('check_tak_clients', _loader)
ctc = importlib.util.module_from_spec(_spec)
_loader.exec_module(ctc)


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


def query(host):
    return f'sum(haproxy_sessions_count{{haproxy_proxy_name="tak_cot",haproxy_service_name="{host}"}})'


class CheckTakClients(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.HTTPServer(('127.0.0.1', 0), FakeVictoria)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = f'http://127.0.0.1:{cls.server.server_port}'

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def run_check(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = ctc.main(['check_tak_clients', *args])
        return code, out.getvalue().strip()

    def test_the_number(self):
        FakeVictoria.answers = {query('tak-1'): ['3'], query('tak-2'): ['1']}
        self.assertEqual(self.run_check('tak-1', self.base), (0, 'OK - 3 TAK clients connected | clients=3;;;0'))
        self.assertEqual(self.run_check('tak-2', self.base), (0, 'OK - 1 TAK client connected | clients=1;;;0'))

    def test_no_statistics_is_unknown(self):
        FakeVictoria.answers = {}
        code, out = self.run_check('tak-1', self.base)
        self.assertEqual(code, 3)
        self.assertIn('no HAProxy statistics for tak-1', out)

    def test_no_victoria_is_unknown(self):
        code, out = self.run_check('tak-1', 'http://127.0.0.1:9')
        self.assertEqual(code, 3)
        self.assertIn('did not answer', out)

    def test_a_name_cannot_change_the_query(self):
        FakeVictoria.asked = []
        code, _ = self.run_check('x"} or vector(1) #', self.base)
        self.assertEqual(code, 3)
        self.assertEqual(FakeVictoria.asked, [])


if __name__ == '__main__':
    unittest.main()

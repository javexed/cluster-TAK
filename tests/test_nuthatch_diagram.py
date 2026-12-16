"""Tests for the TAK cluster diagram: roles/monitoring/templates/tak-cluster.drawio.j2 and
roles/monitoring/files/nuthatch-diagram (which puts it on a shared nuthatch dashboard).

    python3 -m unittest discover -s tests
"""
import http.server
import importlib.machinery
import importlib.util
import json
import os
import re
import sys
import tempfile
import threading
import unittest
import xml.dom.minidom

sys.dont_write_bytecode = True

ROLE = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'monitoring')
_loader = importlib.machinery.SourceFileLoader('nuthatch_diagram', os.path.join(ROLE, 'files', 'nuthatch-diagram'))
_spec = importlib.util.spec_from_loader('nuthatch_diagram', _loader)
nd = importlib.util.module_from_spec(_spec)
_loader.exec_module(nd)

try:
    import jinja2
except ImportError:  # pragma: no cover
    jinja2 = None


def render(groups, hostvars, agents=None, numbers_from=''):
    env = jinja2.Environment(loader=jinja2.FileSystemLoader(os.path.join(ROLE, 'templates')),
                             extensions=['jinja2.ext.do'], undefined=jinja2.StrictUndefined)
    env.filters['regex_replace'] = lambda s, pat, rep: re.sub(pat, rep, s)
    env.filters['bool'] = lambda v: v if isinstance(v, bool) else str(v).strip().lower() in ('true', 'yes', '1', 'on')  # Ansible's
    everyone = sorted({h for hs in groups.values() for h in hs})
    agents = agents if agents is not None else [h for h in everyone if h not in groups.get('management', [])]
    return env.get_template('tak-cluster.drawio.j2').render(
        groups=groups, hostvars=hostvars, monitoring_agent_hosts=agents,
        tak_numbers_from=numbers_from, tak_haproxy_numbers=bool(numbers_from and groups.get('tak_lb')))


def bindings(text):
    return re.findall(r'nuthatch="([^"]*)"', text)


@unittest.skipIf(jinja2 is None, 'jinja2 is not installed')
class Drawing(unittest.TestCase):
    def test_cluster(self):
        groups = {'management': ['mgmt'], 'observability': ['obs'], 'tak_hosts': ['t1', 't2', 't3'],
                  'tak_primary': ['t1'], 'tak_secondary': ['t2', 't3'], 'tak_db': ['pg1', 'pg2'],
                  'pg_witness': ['w'], 'tak_lb': ['lb1', 'lb2']}
        hostvars = {h: {'ansible_host': '192.0.2.1'} for hs in groups.values() for h in hs}
        hostvars['lb1']['tak_lb_vip'] = '192.0.2.99'
        text = render(groups, hostvars, numbers_from='obs')
        xml.dom.minidom.parseString(text)
        b = bindings(text)
        for want in ['t1; t1/Memory:used; t1/Clients:clients', 'lb2; lb2/haproxy; lb2/keepalived; lb2/Sessions:sessions',
                     'pg1; pg1/Patroni; pg1/Commits:commits/s', 'w', 'mgmt', 'obs',
                     'database-address; database-address/Address on the leader', 't3/CoT (8089)']:
            self.assertIn(want, b)
        self.assertTrue(any(x.startswith('tak-address;') for x in b))
        self.assertIn('192.0.2.99', text)
        self.assertEqual(len(re.findall(r'id="lane-', text)), 5)
        # The floating addresses are frames around what they float over, lines from them.
        self.assertIn('id="vip"', text)
        self.assertIn('source="vip" target="h-t2"', text)
        self.assertIn('target="dbaddr"', text)

    def test_single_server(self):
        groups = {'management': ['mgmt'], 'tak_hosts': ['tak-1'], 'tak_primary': ['tak-1']}
        text = render(groups, {'mgmt': {'ansible_host': '192.0.2.5'}, 'tak-1': {'ansible_host': '192.0.2.10'}})
        xml.dom.minidom.parseString(text)
        self.assertEqual(bindings(text), ['tak-1; tak-1/Memory:used', 'mgmt'])
        self.assertNotIn('edge="1"', text)

    def test_names_are_escaped(self):
        groups = {'management': ['m'], 'tak_hosts': ['a<b&"c'], 'tak_primary': ['a<b&"c']}
        text = render(groups, {})
        xml.dom.minidom.parseString(text)


class FakeNuthatch(http.server.BaseHTTPRequestHandler):
    boards = []
    calls = []

    def log_message(self, *a):
        pass

    def answer(self, body, status=200, headers=None):
        data = json.dumps(body).encode()
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get('Content-Length') or 0)
        return json.loads(self.rfile.read(n) or b'{}')

    def do_POST(self):
        b = self.body()
        self.calls.append(('POST', self.path))
        if self.path == '/api/v1/login':
            ok = b == {'user': 'ops', 'password': 'pw'}
            return self.answer({'csrf': 'x'} if ok else {'error': 'no'}, 200 if ok else 401, {'Set-Cookie': 'nh=s; Path=/'})
        if self.headers.get('Cookie') != 'nh=s' or self.headers.get('x-nuthatch-csrf') != 'x':
            return self.answer({'error': 'no'}, 403)
        if self.path == '/api/v1/dashboards':
            board = {**b, 'id': len(self.boards) + 1, 'owner': 'ops'}
            self.boards.append(board)
            return self.answer(board)
        return self.answer({})

    def do_GET(self):
        self.calls.append(('GET', self.path))
        return self.answer(self.boards)

    def do_PUT(self):
        b = self.body()
        self.calls.append(('PUT', self.path))
        i = int(self.path.rsplit('/', 1)[1]) - 1
        self.boards[i] = {**self.boards[i], **b}
        return self.answer(self.boards[i])


class Installer(unittest.TestCase):
    def setUp(self):
        FakeNuthatch.boards, FakeNuthatch.calls = [], []
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), FakeNuthatch)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f'http://127.0.0.1:{self.server.server_port}'
        self.dir = tempfile.TemporaryDirectory()
        self.pw = os.path.join(self.dir.name, 'pw')
        with open(self.pw, 'w') as f:
            f.write('pw\n')
        self.drawing = os.path.join(self.dir.name, 'tak-cluster.drawio')
        self.draw('<mxfile>1</mxfile>')

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.dir.cleanup()

    def draw(self, text):
        with open(self.drawing, 'w') as f:
            f.write(text)

    def run_it(self):
        return nd.main(self.url, 'ops', self.pw, 'TAK cluster', self.drawing)

    def test_made_kept_changed(self):
        self.assertEqual(self.run_it(), 'made')
        board = FakeNuthatch.boards[0]
        self.assertTrue(board['shared'])
        self.assertEqual(board['widgets'][0]['name'], 'tak-cluster.drawio')
        self.assertEqual(self.run_it(), 'kept')
        self.draw('<mxfile>2</mxfile>')
        board['widgets'].append({'type': 'note', 'text': 'mine', 'layout': {'x': 0, 'y': 10, 'w': 4, 'h': 2}})
        self.assertEqual(self.run_it(), 'changed')
        board = FakeNuthatch.boards[0]
        self.assertEqual(board['widgets'][0]['drawing'], '<mxfile>2</mxfile>')
        self.assertEqual(board['widgets'][1]['text'], 'mine')
        self.assertEqual(len(FakeNuthatch.boards), 1)
        self.assertIn(('POST', '/api/v1/logout'), FakeNuthatch.calls)

    def test_a_drawing_of_ones_own_stays(self):
        self.run_it()
        FakeNuthatch.boards[0]['widgets'][0].update(name='ours.drawio', drawing='<mxfile>ours</mxfile>')
        self.draw('<mxfile>2</mxfile>')
        self.assertEqual(self.run_it(), 'kept: its drawing was replaced by hand')
        self.assertEqual(FakeNuthatch.boards[0]['widgets'][0]['drawing'], '<mxfile>ours</mxfile>')
        FakeNuthatch.boards[0]['widgets'] = []
        self.assertEqual(self.run_it(), 'kept: the dashboard has no diagram panel')

    def test_a_drawing_changed_by_hand_under_the_same_name_stays(self):
        state = os.path.join(self.dir.name, 'state')
        run = lambda: nd.main(self.url, 'ops', self.pw, 'TAK cluster', self.drawing, state)
        self.assertEqual(run(), 'made')
        self.draw('<mxfile>2</mxfile>')
        self.assertEqual(run(), 'changed')
        # Edited in draw.io, put back as tak-cluster.drawio.
        FakeNuthatch.boards[0]['widgets'][0]['drawing'] = '<mxfile>mine</mxfile>'
        self.draw('<mxfile>3</mxfile>')
        self.assertEqual(run(), 'kept: its drawing was changed by hand')
        self.assertEqual(FakeNuthatch.boards[0]['widgets'][0]['drawing'], '<mxfile>mine</mxfile>')

    def test_someone_elses_dashboard_of_that_title_is_not_touched(self):
        FakeNuthatch.boards.append({'id': 1, 'owner': 'alice', 'title': 'TAK cluster', 'shared': True, 'widgets': []})
        self.assertEqual(self.run_it(), 'made')
        self.assertEqual(len(FakeNuthatch.boards), 2)
        self.assertEqual(FakeNuthatch.boards[0]['widgets'], [])


if __name__ == '__main__':
    unittest.main()

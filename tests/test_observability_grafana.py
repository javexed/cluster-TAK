"""The observability VM's Grafana (roles/observability): its plugins pinned with a sha256 and
Grafana downloading none itself, and the provisioned dashboards valid, each with its own uid,
reading only the data sources provisioned for them."""
import glob
import json
import os
import re
import unittest

try:
    import yaml
except ImportError:  # ansible-core brings it; without it, nothing to test here
    yaml = None

ROLE = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'observability')
DASHBOARDS = sorted(glob.glob(os.path.join(ROLE, 'files', 'dashboards', '*.json')))


def defaults():
    with open(os.path.join(ROLE, 'defaults', 'main.yml')) as f:
        return yaml.safe_load(f)


def panels(d):
    for p in d.get('panels', []):
        yield p
        yield from p.get('panels', [])


@unittest.skipIf(yaml is None, 'PyYAML comes with ansible-core')
class Plugins(unittest.TestCase):
    def test_pinned(self):
        d = defaults()
        ids = []
        for p in d['grafana_plugins']:
            ids.append(p['id'])
            var = re.fullmatch(r'\{\{ (\w+) \}\}', p['sha256']).group(1)
            self.assertRegex(d[var], r'^[0-9a-f]{64}$', p['id'])
            ver = re.fullmatch(r'\{\{ (\w+) \}\}', p['version']).group(1)
            url = re.fullmatch(r'\{\{ (\w+) \}\}', p['url'])
            self.assertIn('{{ %s }}' % ver, d[url.group(1)] if url else p['url'], p['id'])
        self.assertEqual(len(ids), len(set(ids)))
        for want in ('prometheus', 'tempo', 'grafana-exploretraces-app',
                     'victoriametrics-logs-datasource'):
            self.assertIn(want, ids)

    def test_grafana_downloads_none(self):
        with open(os.path.join(ROLE, 'templates', 'grafana.ini.j2')) as f:
            ini = f.read()
        section = ini.split('[plugins]', 1)[1].split('\n[', 1)[0]
        self.assertRegex(section, r'(?m)^preinstall_disabled = true$')
        self.assertRegex(section, r'(?m)^public_key_retrieval_disabled = true$')


class Dashboards(unittest.TestCase):
    def test_valid_and_uids_unique(self):
        self.assertTrue(DASHBOARDS)
        uids = []
        for path in DASHBOARDS:
            with open(path) as f:
                d = json.load(f)
            uids.append(d['uid'])
            self.assertIn('tak-cluster', d['tags'], path)
        self.assertEqual(len(uids), len(set(uids)))

    def test_only_provisioned_data_sources(self):
        known = {'victoriametrics', 'victorialogs', 'tempo'}
        for path in DASHBOARDS:
            with open(path) as f:
                d = json.load(f)
            for p in panels(d):
                for t in [p] + p.get('targets', []):
                    uid = (t.get('datasource') or {}).get('uid')
                    if uid and not uid.startswith('$') and uid != '-- Grafana --':
                        self.assertIn(uid, known, '%s: %s' % (os.path.basename(path), p.get('title')))

    def test_failures_and_performance(self):
        with open(os.path.join(ROLE, 'files', 'dashboards', 'failures-performance.json')) as f:
            d = json.load(f)
        exprs = [t.get('expr') or t.get('query') for p in panels(d) for t in p.get('targets', [])]
        text = '\n'.join(e for e in exprs if e)
        # The gateway's span metrics (otelcol-gateway.yaml.j2), by response code and exception.
        self.assertIn('http_response_status_code', text)
        self.assertIn('traces_spanmetrics_events_total', text)
        # PromQL takes $operation as Grafana's Prometheus data source escapes it; TraceQL takes
        # it regex-escaped in a raw string, where a backslash needs no escaping.
        for e in exprs:
            if e and 'operation' in e:
                if e.startswith('{'):
                    self.assertIn('name=~`${operation:regex}`', e)
                else:
                    self.assertIn('span_name=~"$operation"', e)


if __name__ == '__main__':
    unittest.main()

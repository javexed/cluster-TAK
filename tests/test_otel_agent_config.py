"""The collector's configuration (roles/otel_agent config.yaml.j2) for each kind of VM: valid YAML,
every pipeline's receivers defined, and the Java agent's, HAProxy's, Patroni's and etcd's parts
only where they belong."""
import json
import os
import re
import unittest

try:
    import jinja2
    import yaml
except ImportError:  # ansible-core brings both; without it, nothing to test here
    jinja2 = yaml = None

TEMPLATE = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'otel_agent',
                        'templates', 'config.yaml.j2')
UNITS = {'tak': ['takserver-messaging'], 'database': ['patroni'], 'loadbalancer': ['keepalived'],
         'witness': ['etcd'], 'management': ['checkd'], 'other': []}


def _bool(v):
    return v if isinstance(v, bool) else str(v).strip().lower() in ('1', 'true', 'yes', 'on')


def render(role, **extra):
    env = jinja2.Environment(undefined=jinja2.StrictUndefined, keep_trailing_newline=True)
    env.filters['bool'] = _bool
    env.filters['to_json'] = json.dumps
    with open(TEMPLATE) as f:
        t = env.from_string(f.read())
    v = dict(otel_role=role, otel_units=UNITS, inventory_hostname='vm-1', ansible_host='192.0.2.5',
             otel_endpoint='192.0.2.9:4317', otel_interval='60s', otel_postgres_user='otel_monitor',
             otel_postgres_password='pw"1')
    v.update(extra)
    return yaml.safe_load(t.render(**v))


@unittest.skipIf(jinja2 is None, 'jinja2 and PyYAML come with ansible-core')
class CollectorConfig(unittest.TestCase):
    def assert_wired(self, c):
        for name, p in c['service']['pipelines'].items():
            for r in p['receivers']:
                self.assertIn(r, c['receivers'], f'{name}: receiver {r}')
            for x in p['processors']:
                self.assertIn(x, c['processors'], f'{name}: processor {x}')

    def test_every_role_renders(self):
        for role in UNITS:
            for java in (False, True):
                with self.subTest(role=role, java=java):
                    self.assert_wired(render(role, otel_java_agent=java))

    def test_java_agent_on_a_tak_host(self):
        c = render('tak', otel_java_agent=True)
        p = c['service']['pipelines']
        self.assertEqual(p['traces']['receivers'], ['otlp'])
        self.assertEqual(p['metrics/java']['receivers'], ['otlp'])
        # Only from this VM: the agent sends to 127.0.0.1.
        for proto in c['receivers']['otlp']['protocols'].values():
            self.assertTrue(proto['endpoint'].startswith('127.0.0.1:'))
        # The agent's own service.name (tak-<component>) is kept.
        keys = [a['key'] for a in c['processors']['resource/java']['attributes']]
        self.assertNotIn('service.name', keys)

    def test_no_java_agent_by_default_or_elsewhere(self):
        for role, extra in (('tak', {}), ('tak', {'otel_java_agent': False}),
                            ('database', {'otel_java_agent': True})):
            with self.subTest(role=role, extra=extra):
                c = render(role, **extra)
                self.assertNotIn('otlp', c['receivers'])
                self.assertNotIn('traces', c['service']['pipelines'])

    def test_haproxy_on_a_load_balancer(self):
        c = render('loadbalancer')
        self.assertEqual(c['receivers']['haproxy']['endpoint'], 'http://192.0.2.5:8404/;csv')
        self.assertIn('haproxy', c['service']['pipelines']['metrics']['receivers'])

    def test_no_haproxy_without_its_stats_page_or_elsewhere(self):
        for role, extra in (('loadbalancer', {'tak_lb_stats': False}), ('tak', {})):
            with self.subTest(role=role, extra=extra):
                self.assertNotIn('haproxy', render(role, **extra)['receivers'])

    def jobs(self, c):
        return {j['job_name']: j for j in c['receivers']['prometheus/ha']['config']['scrape_configs']}

    def test_patroni_and_etcd_on_a_patroni_database_vm(self):
        c = render('database', pg_ha='patroni')
        self.assertIn('prometheus/ha', c['service']['pipelines']['metrics']['receivers'])
        jobs = self.jobs(c)
        self.assertEqual(jobs['patroni']['static_configs'][0]['targets'], ['127.0.0.1:8008'])
        self.assertEqual(jobs['etcd']['static_configs'][0]['targets'], ['127.0.0.1:2379'])

    def test_etcd_only_on_the_witness(self):
        jobs = self.jobs(render('witness', pg_ha='patroni'))
        self.assertEqual(sorted(jobs), ['etcd'])

    def test_etcd_keeps_a_chosen_few(self):
        keep = re.compile(self.jobs(render('witness'))['etcd']['metric_relabel_configs'][0]['regex'])
        for name in ('etcd_server_has_leader', 'etcd_server_leader_changes_seen_total',
                     'etcd_server_proposals_failed_total', 'etcd_mvcc_db_total_size_in_bytes',
                     'etcd_mvcc_db_total_size_in_use_in_bytes',
                     'etcd_disk_wal_fsync_duration_seconds_bucket',
                     'etcd_network_peer_round_trip_time_seconds_count'):
            self.assertTrue(keep.fullmatch(name), name)
        for name in ('grpc_server_handled_total', 'etcd_debugging_mvcc_keys_total',
                     'go_gc_duration_seconds', 'etcd_server_proposals_committed_totalx'):
            self.assertFalse(keep.fullmatch(name), name)

    def test_no_patroni_without_it_or_elsewhere(self):
        for role, extra in (('database', {}), ('database', {'pg_ha': 'none'}),
                            ('tak', {'pg_ha': 'patroni'}), ('management', {'pg_ha': 'patroni'})):
            with self.subTest(role=role, extra=extra):
                c = render(role, **extra)
                self.assertNotIn('prometheus/ha', c['receivers'])


if __name__ == '__main__':
    unittest.main()

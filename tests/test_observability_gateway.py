"""The observability VM's gateway (roles/observability otelcol-gateway.yaml.j2): valid YAML, every
pipeline wired, span metrics and the service graph counted from every trace (before the
sampling), and Tempo sent only the traces the sampling keeps."""
import os
import unittest

try:
    import jinja2
    import yaml
except ImportError:  # ansible-core brings both; without it, nothing to test here
    jinja2 = yaml = None

ROLE = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'observability')


def render(**extra):
    with open(os.path.join(ROLE, 'defaults', 'main.yml')) as f:
        d = yaml.safe_load(f)
    v = {k: d[k] for k in d if k.startswith('observability_trace') or k.endswith('_port')}
    v.update(extra)
    env = jinja2.Environment(undefined=jinja2.StrictUndefined)
    with open(os.path.join(ROLE, 'templates', 'otelcol-gateway.yaml.j2')) as f:
        return yaml.safe_load(env.from_string(f.read()).render(**v))


@unittest.skipIf(jinja2 is None, 'jinja2 and PyYAML come with ansible-core')
class Gateway(unittest.TestCase):
    def test_wired(self):
        c = render()
        known = set(c['receivers']) | set(c['connectors'])
        sinks = set(c['exporters']) | set(c['connectors'])
        for name, p in c['service']['pipelines'].items():
            for r in p['receivers']:
                self.assertIn(r, known, f'{name}: receiver {r}')
            for x in p.get('processors', []):
                self.assertIn(x, c['processors'], f'{name}: processor {x}')
            for e in p['exporters']:
                self.assertIn(e, sinks, f'{name}: exporter {e}')

    def test_counted_from_every_trace_before_the_sampling(self):
        p = render()['service']['pipelines']
        self.assertEqual(p['traces/count']['receivers'], ['otlp'])
        self.assertNotIn('tail_sampling', p['traces/count']['processors'])
        self.assertEqual(sorted(p['traces/count']['exporters']), ['service_graph', 'span_metrics'])
        self.assertEqual(sorted(p['metrics/traces']['receivers']), ['service_graph', 'span_metrics'])
        self.assertEqual(p['metrics/traces']['exporters'], ['otlp_http/metrics'])

    def test_tempo_gets_the_sampled_traces(self):
        p = render()['service']['pipelines']['traces']
        self.assertIn('tail_sampling', p['processors'])
        self.assertEqual(p['exporters'], ['otlp_grpc/traces'])

    def test_policies_follow_the_settings(self):
        c = render(observability_trace_slow_ms=250, observability_trace_keep_percent=5)
        pol = {x['name']: x for x in c['processors']['tail_sampling']['policies']}
        self.assertEqual(pol['errors']['status_code']['status_codes'], ['ERROR'])
        self.assertEqual(pol['slow']['latency']['threshold_ms'], 250)
        self.assertEqual(pol['share']['probabilistic']['sampling_percentage'], 5)

    def test_span_metrics_keep_only_what_tells_series_apart(self):
        st = render()['processors']['transform/traces']['metric_statements']
        self.assertTrue(any('keep_keys(resource.attributes' in s and '"service.name"' in s for s in st))

    def test_span_metrics_by_response_code_and_exception(self):
        sm = render()['connectors']['span_metrics']
        self.assertIn('http.response.status_code', [d['name'] for d in sm['dimensions']])
        self.assertTrue(sm['events']['enabled'])
        self.assertIn('exception.type', [d['name'] for d in sm['events']['dimensions']])


if __name__ == '__main__':
    unittest.main()

"""Tests for roles/cluster_ops/files/infratak-cluster-op (the cluster-operation runner).

    python3 -m unittest discover -s tests
"""
import importlib.machinery
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True  # the runner has no .py name; keep its cache out of the role

RUNNER = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'cluster_ops', 'files',
                      'infratak-cluster-op')
_loader = importlib.machinery.SourceFileLoader('cluster_op', RUNNER)
_spec = importlib.util.spec_from_loader('cluster_op', _loader)
op = importlib.util.module_from_spec(_spec)
_loader.exec_module(op)

CONF = {
    'version': 1, 'cluster': 'lab', 'inventory': '/opt/x/inventory.yml', 'playbook_dir': '/opt/x',
    'operations': [
        {'id': 'restart', 'playbook': 'cluster-restart.yml'},
        {'id': 'heap', 'playbook': 'cluster-heap.yml', 'vars': {'heap_gb': {'type': 'int', 'min': 2, 'max': 64}}},
        {'id': 'client-cert', 'playbook': 'cluster-client-cert.yml',
         'vars': {'cert_name': {'type': 'string', 'pattern': '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'}}},
        {'id': 'mode', 'playbook': 'm.yml', 'vars': {'level': {'type': 'enum', 'values': ['low', 'high']}}},
    ],
}


def write_conf(d, conf, mode=0o644):
    path = os.path.join(d, 'cluster-ops.json')
    with open(path, 'w') as f:
        json.dump(conf, f)
    os.chmod(path, mode)
    return path


class Config(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def load(self, conf, mode=0o644, uid=0):
        path = write_conf(self.d, conf, mode)
        real = os.lstat

        def lstat(p):
            st = real(p)
            return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, uid, st.st_gid,
                                   st.st_size, st.st_atime, st.st_mtime, st.st_ctime))
        with mock.patch.object(op.os, 'lstat', lstat):
            return op.load_config(path)

    def test_loads_operations_by_id(self):
        self.assertEqual(set(self.load(CONF)['operations']), {'restart', 'heap', 'client-cert', 'mode'})

    def test_refuses_a_file_root_does_not_own(self):
        with self.assertRaises(op.Refused):
            self.load(CONF, uid=1000)

    def test_refuses_a_group_or_world_writable_file(self):
        for mode in (0o664, 0o646):
            with self.subTest(mode=oct(mode)), self.assertRaises(op.Refused):
                self.load(CONF, mode=mode)

    def test_refuses_a_symlink(self):
        target = write_conf(self.d, CONF)
        link = os.path.join(self.d, 'link.json')
        os.symlink(target, link)
        with self.assertRaises(op.Refused):
            op.load_config(link)

    def test_refuses_a_playbook_path(self):
        for pb in ('../x.yml', '/etc/x.yml', 'sub/x.yml', 'x.sh'):
            bad = dict(CONF, operations=[{'id': 'x', 'playbook': pb}])
            with self.subTest(playbook=pb), self.assertRaises(op.Refused):
                self.load(bad)

    def test_refuses_relative_inventory(self):
        with self.assertRaises(op.Refused):
            self.load(dict(CONF, inventory='inventory.yml'))

    def test_refuses_other_versions(self):
        with self.assertRaises(op.Refused):
            self.load(dict(CONF, version=2))


class Request(unittest.TestCase):
    def setUp(self):
        conf = dict(CONF, operations={o['id']: o for o in CONF['operations']})
        self.conf = conf

    def check(self, request):
        return op.check_request(self.conf, request)

    def test_operation_without_vars(self):
        o, values = self.check({'op': 'restart'})
        self.assertEqual((o['playbook'], values), ('cluster-restart.yml', {}))

    def test_int_in_range(self):
        self.assertEqual(self.check({'op': 'heap', 'vars': {'heap_gb': 4}})[1], {'heap_gb': 4})

    def test_int_refusals(self):
        for v in (1, 65, '4', 4.0, True, None):
            with self.subTest(value=v), self.assertRaises(op.Refused):
                self.check({'op': 'heap', 'vars': {'heap_gb': v}})

    def test_string_must_match(self):
        self.assertEqual(self.check({'op': 'client-cert', 'vars': {'cert_name': 'alice.1'}})[1],
                         {'cert_name': 'alice.1'})
        for v in ('', '-x', 'a b', 'a/b', '../x', 'x' * 65, 7):
            with self.subTest(value=v), self.assertRaises(op.Refused):
                self.check({'op': 'client-cert', 'vars': {'cert_name': v}})

    def test_jinja_never_passes_even_if_the_pattern_allows_it(self):
        loose = dict(self.conf['operations']['client-cert'],
                     vars={'cert_name': {'type': 'string', 'pattern': '^.*$'}})
        conf = dict(self.conf, operations=dict(self.conf['operations'], **{'client-cert': loose}))
        for v in ("{{ lookup('pipe', 'id') }}", '{% if 1 %}x{% endif %}', '{#x#}'):
            with self.subTest(value=v), self.assertRaises(op.Refused):
                op.check_request(conf, {'op': 'client-cert', 'vars': {'cert_name': v}})

    def test_enum(self):
        self.assertEqual(self.check({'op': 'mode', 'vars': {'level': 'low'}})[1], {'level': 'low'})
        with self.assertRaises(op.Refused):
            self.check({'op': 'mode', 'vars': {'level': 'max'}})

    def test_unknown_operation_extra_and_missing_vars(self):
        for request in ({'op': 'shell'}, {'op': 'restart', 'vars': {'x': 1}}, {'op': 'heap'},
                        {'op': 'heap', 'vars': {'heap_gb': 4, 'become': True}},
                        {'op': 'restart', 'extra': 1}, ['restart'], {'op': 'heap', 'vars': [4]}):
            with self.subTest(request=request), self.assertRaises(op.Refused):
                self.check(request)


class Command(unittest.TestCase):
    def test_one_fixed_command(self):
        o = CONF['operations'][1]
        self.assertEqual(op.command(CONF, o, '/s/private/r.json', '/s/out/r'),
                         ['ansible-playbook', '-i', '/opt/x/inventory.yml', '/opt/x/cluster-heap.yml',
                          '-e', '@/s/private/r.json', '-e', 'artifact_dir=/s/out/r'])


class Main(unittest.TestCase):
    def test_refuses_a_bad_run_id(self):
        for argv in (['x'], ['x', 'abc'], ['x', '../../etc/passwd'], ['x', '0123456789abcdef', 'y']):
            with self.subTest(argv=argv):
                self.assertEqual(op.main(argv), 2)

    def test_request_size_cap(self):
        d = tempfile.mkdtemp()
        os.mkdir(os.path.join(d, 'requests'))
        with open(os.path.join(d, 'requests', '0123456789abcdef.json'), 'w') as f:
            f.write(' ' * (op.MAX_REQUEST + 1))
        with self.assertRaises(op.Refused):
            op.read_request('0123456789abcdef', state=d)

    def test_request_symlink_refused(self):
        d = tempfile.mkdtemp()
        os.mkdir(os.path.join(d, 'requests'))
        os.symlink('/etc/hostname', os.path.join(d, 'requests', '0123456789abcdef.json'))
        with self.assertRaises(OSError):
            op.read_request('0123456789abcdef', state=d)


if __name__ == '__main__':
    unittest.main()

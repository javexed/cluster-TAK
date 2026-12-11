"""Tests for tak-ca-tool's user commands (roles/tak_cluster/files/tak-ca-tool.py), used by
cluster-directory-user.yml.

    python3 -m unittest discover -s tests
"""
import importlib.util
import json
import os
import sys
import unittest

sys.dont_write_bytecode = True  # keep the cache out of the role

TOOL = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'tak_cluster', 'files',
                    'tak-ca-tool.py')
_spec = importlib.util.spec_from_file_location('tak_ca_tool', TOOL)
tool = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tool)


def sub(uid, username, client, address, port):
    """One entry of subscriptions/all, as TAK 5.8 gives it."""
    return {'subscriptionUid': uid, 'username': username, 'clientUid': client,
            'ipAddress': address, 'port': port}


# What the lab's subscriptions/all held: the admin certificate's, a phone through the load
# balancer, a disabled user's device (TAK blanks the name), and an entry with no address.
SUBS = [
    sub('tls:2', 'admin', '', ' 192.0.2.24', '33216'),
    sub('tls:64', 'alice', 'ANDROID-1', ' 192.0.2.24', '33436'),
    sub('tls:65', 'alice', 'ANDROID-2', ' 192.0.2.26', '40100'),
    sub('tls:70', None, 'ANDROID-3', ' 192.0.2.24', '41000'),
    sub('tls:71', 'bob', 'ANDROID-9', ' 192.0.2.24', '42000'),
    sub('tls:72', None, '', None, None),
]


class UserConnections(unittest.TestCase):
    def test_by_name(self):
        sources, clients = tool.user_connections(SUBS, 'alice', set())
        self.assertEqual(sources, {'192.0.2.24:33436', '192.0.2.26:40100'})
        self.assertEqual(clients, {'ANDROID-1', 'ANDROID-2'})

    def test_by_client_once_the_name_is_blank(self):
        sources, clients = tool.user_connections(SUBS, 'alice', {'ANDROID-3'})
        self.assertIn('192.0.2.24:41000', sources)
        self.assertIn('ANDROID-3', clients)

    def test_an_empty_client_matches_nothing(self):
        sources, _ = tool.user_connections(SUBS, 'carol', {''})
        self.assertEqual(sources, set())

    def test_other_users_are_left(self):
        sources, _ = tool.user_connections(SUBS, 'alice', {'ANDROID-1'})
        self.assertNotIn('192.0.2.24:42000', sources)
        self.assertNotIn('192.0.2.24:33216', sources)

    def test_no_address_no_source(self):
        self.assertEqual(tool.source(SUBS[-1]), '')
        self.assertEqual(tool.source(SUBS[1]), '192.0.2.24:33436')


class UserCerts(unittest.TestCase):
    CERTS = [{'id': 10, 'userDn': 'alice', 'clientUid': 'ANDROID-1'},
             {'id': 11, 'userDn': 'alice', 'clientUid': None},
             {'id': 12, 'userDn': 'bob', 'clientUid': 'ANDROID-9'}]

    def test_the_users_only(self):
        ids, clients = tool.user_certs(self.CERTS, 'alice')
        self.assertEqual(ids, ['10', '11'])
        self.assertEqual(clients, {'ANDROID-1'})

    def test_none(self):
        self.assertEqual(tool.user_certs(self.CERTS, 'carol'), ([], set()))


class Api(unittest.TestCase):
    def test_listed_takes_data_or_a_list(self):
        self.assertEqual(tool.listed(json.dumps({'version': '3', 'data': [1, 2]})), [1, 2])
        self.assertEqual(tool.listed(json.dumps([3])), [3])

    def test_the_password_is_quoted_for_curl(self):
        config = tool.curl_config('a"b\\c')
        self.assertIn('cert-type = "P12"', config)
        self.assertIn(':a\\"b\\\\c"', config)


if __name__ == '__main__':
    unittest.main()

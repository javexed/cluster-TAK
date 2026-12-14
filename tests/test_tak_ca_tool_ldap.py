"""Tests for tak-ca-tool's sign-in commands (roles/tak_cluster/files/tak-ca-tool.py).

    python3 -m unittest discover -s tests
"""
import importlib.util
import io
import os
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from contextlib import redirect_stdout

sys.dont_write_bytecode = True  # keep the cache out of the role

TOOL = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'tak_cluster', 'files',
                    'tak-ca-tool.py')
_spec = importlib.util.spec_from_file_location('tak_ca_tool', TOOL)
tool = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tool)

NS = '{http://bbn.com/marti/xml/config}'
# TAK 5.8's stock <auth>, as a cluster member has it.
CORE = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Configuration xmlns="http://bbn.com/marti/xml/config">
    <network multicastTTL="5">
        <connector port="8443" _name="https"/>
    </network>
    <auth x509useGroupCache="true">
        <File location="UserAuthenticationFile.xml"/>
    </auth>
    <submission ignoreStaleMessages="false"/>
</Configuration>
"""
URL = 'ldap://192.0.2.30:389'


class LdapAuth(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, 'CoreConfig.xml')
        with open(self.path, 'w') as f:
            f.write(CORE)

    def tearDown(self):
        self.dir.cleanup()

    def run_tool(self, url, password='s3cret'):
        out = io.StringIO()
        with redirect_stdout(out):
            tool.ldap_auth(self.path, url, password)
        with open(self.path) as f:
            return f.read(), out.getvalue()

    def auth(self, text):
        return ET.fromstring(text.encode()).find(f'{NS}auth')

    def test_on_gives_infra_taks_attributes_and_keeps_file(self):
        text, out = self.run_tool(URL)
        self.assertTrue(out.startswith('changed '))
        auth = self.auth(text)
        for k, v in tool.AUTH_ATTRS:
            self.assertEqual(auth.get(k), v)
        ldap = auth.find(f'{NS}ldap')
        self.assertEqual(ldap.get('url'), URL)
        self.assertEqual(ldap.get('serviceAccountCredential'), 's3cret')
        self.assertEqual(ldap.get('updateinterval'), '30000')
        self.assertIsNotNone(auth.find(f'{NS}File'))
        # Everything outside <auth> is untouched.
        self.assertIn('<connector port="8443" _name="https"/>', text)
        self.assertIn('<submission ignoreStaleMessages="false"/>', text)
        self.assertEqual(tool.ldap_url(self.path), URL)

    def test_on_twice_changes_nothing(self):
        first, _ = self.run_tool(URL)
        second, out = self.run_tool(URL)
        self.assertEqual(first, second)
        self.assertEqual(out, '')
        self.assertEqual(second.count('<ldap '), 1)

    def test_a_new_password_or_address_replaces_the_element(self):
        self.run_tool(URL)
        text, out = self.run_tool('ldap://192.0.2.5:389', 'other')
        self.assertTrue(out.startswith('changed '))
        self.assertEqual(text.count('<ldap '), 1)
        ldap = self.auth(text).find(f'{NS}ldap')
        self.assertEqual((ldap.get('url'), ldap.get('serviceAccountCredential')), ('ldap://192.0.2.5:389', 'other'))

    def test_a_password_is_escaped(self):
        text, _ = self.run_tool(URL, 'a"b<c>&d')
        self.assertEqual(self.auth(text).find(f'{NS}ldap').get('serviceAccountCredential'), 'a"b<c>&d')

    def test_takes_own_rewrite_changes_nothing(self):
        # TAK rewrites conf/CoreConfig.xml at start: its own attribute order, attributes added.
        text, _ = self.run_tool(URL)
        ldap = tool.LDAP_ELEMENT.search(text).group(0).strip()
        pairs = sorted(tool.attrs(ldap).items(), reverse=True) + [('ldapSecurityType', 'simple')]
        rewritten = '<ldap ' + ' '.join(f'{k}="{tool.xml_attr(v)}"' for k, v in pairs) + '/>'
        with open(self.path, 'w') as f:
            f.write(text.replace(ldap, rewritten))
        after, out = self.run_tool(URL)
        self.assertEqual(out, '')
        self.assertIn(rewritten, after)

    def test_off_goes_back_to_file_sign_in(self):
        self.run_tool(URL)
        text, out = self.run_tool(None, None)
        self.assertTrue(out.startswith('changed '))
        auth = self.auth(text)
        self.assertIsNone(auth.find(f'{NS}ldap'))
        self.assertIsNone(auth.get('default'))
        self.assertIsNotNone(auth.find(f'{NS}File'))
        self.assertEqual(tool.ldap_url(self.path), '')
        self.assertEqual(self.run_tool(None, None)[1], '')

    def test_refuses_a_bad_url_or_no_password(self):
        for url, password in (('http://x:389', 'p'), ('ldap://x', 'p'), ('ldap://x:389 y', 'p'), (URL, '')):
            with self.assertRaises(SystemExit):
                self.run_tool(url, password)
        with open(self.path) as f:
            self.assertEqual(f.read(), CORE)


if __name__ == '__main__':
    unittest.main()

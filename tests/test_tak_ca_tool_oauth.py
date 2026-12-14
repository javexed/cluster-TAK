"""Tests for tak-ca-tool's oauth-sso and oauth-url (roles/tak_cluster/files/tak-ca-tool.py): TAK
Server's sign-in through Authentik, with infra-TAK's own block (modules/takserver_sso.py).

They need an infra-TAK checkout (TAK_CA_TOOL_INFRATAK, else ~/infra-TAK); skipped without one.

    TAK_CA_TOOL_INFRATAK=~/infra-TAK python3 -m unittest discover -s tests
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

INFRATAK = os.environ.get('TAK_CA_TOOL_INFRATAK', os.path.expanduser('~/infra-TAK'))
HAVE = os.path.isfile(os.path.join(INFRATAK, 'modules', 'takserver_sso.py'))
os.environ['TAK_CA_TOOL_INFRATAK'] = INFRATAK

TOOL = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'tak_cluster', 'files',
                    'tak-ca-tool.py')
_spec = importlib.util.spec_from_file_location('tak_ca_tool_oauth', TOOL)
tool = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tool)

NS = '{http://bbn.com/marti/xml/config}'
CORE = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Configuration xmlns="http://bbn.com/marti/xml/config">
    <network multicastTTL="5">
        <connector port="8443" _name="https"/>
    </network>
    <auth default="ldap" x509groups="true">
        <ldap url="ldap://192.0.2.30:389" serviceAccountCredential="pw"/>
        <File location="UserAuthenticationFile.xml"/>
    </auth>
    <submission ignoreStaleMessages="false"/>
</Configuration>
"""
# The parts of TAK 5.8's CoreConfig.xsd that takserver_sso.schema_features reads.
XSD = """<?xml version="1.0"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
  <xs:element name="oauth">
    <xs:complexType>
      <xs:sequence>
        <xs:element name="openIdDiscoveryConfiguration" minOccurs="0"/>
      </xs:sequence>
      <xs:attribute name="usernameClaim"/>
      <xs:attribute name="groupprefix"/>
      <xs:attribute name="groupNameExtractorRegex"/>
      <xs:attribute name="useTakServerLoginPage"/>
      <xs:attribute name="adminGroup"/>
    </xs:complexType>
  </xs:element>
</xs:schema>
"""
SPEC = {'tak_host': 'tak.lab', 'authentik_host': 'authentik.tak.home.arpa',
        'client_id': 'abc123', 'client_secret': 's3cret'}


@unittest.skipUnless(HAVE, f'no infra-TAK checkout at {INFRATAK}')
class OauthSso(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, 'CoreConfig.xml')
        xsd = os.path.join(self.dir.name, 'CoreConfig.xsd')
        with open(self.path, 'w') as f:
            f.write(CORE)
        with open(xsd, 'w') as f:
            f.write(XSD)
        os.environ['TAK_CA_TOOL_XSD'] = xsd

    def tearDown(self):
        self.dir.cleanup()

    def run_tool(self, spec):
        out = io.StringIO()
        with redirect_stdout(out):
            tool.oauth_sso(self.path, spec)
        with open(self.path) as f:
            return f.read(), out.getvalue()

    def auth(self, text):
        return ET.fromstring(text.encode()).find(f'{NS}auth')

    def test_on_writes_infra_taks_block_last_in_auth(self):
        text, out = self.run_tool(SPEC)
        self.assertTrue(out.startswith('changed '))
        kids = [c.tag.replace(NS, '') for c in self.auth(text)]
        self.assertEqual(kids, ['ldap', 'File', 'oauth'])
        oauth = self.auth(text).find(f'{NS}oauth')
        self.assertEqual(oauth.get('groupprefix'), 'tak_')
        self.assertEqual(oauth.get('adminGroup'), 'ROLE_ADMIN')
        disc = oauth.find(f'{NS}openIdDiscoveryConfiguration')
        self.assertEqual(disc.get('redirectUri'), 'https://tak.lab/login/redirect')
        self.assertEqual(disc.get('configurationUri'),
                         'https://authentik.tak.home.arpa/application/o/tak-server-sso/.well-known/openid-configuration')
        self.assertEqual(tool.oauth_name(self.path), disc.get('configurationUri'))

    def test_again_changes_nothing(self):
        self.run_tool(SPEC)
        before = open(self.path).read()
        text, out = self.run_tool(SPEC)
        self.assertEqual(out, '')
        self.assertEqual(text, before)

    def test_a_new_secret_replaces_the_block(self):
        self.run_tool(SPEC)
        text, out = self.run_tool(dict(SPEC, client_secret='other'))
        self.assertTrue(out.startswith('changed '))
        self.assertEqual(text.count('<oauth '), 1)
        self.assertIn('secret="other"', text)

    def test_off_takes_it_out_and_leaves_the_rest(self):
        self.run_tool(SPEC)
        text, out = self.run_tool(None)
        self.assertTrue(out.startswith('changed '))
        self.assertEqual(text, CORE)
        self.assertEqual(tool.oauth_name(self.path), '')

    def test_off_without_a_block_changes_nothing(self):
        text, out = self.run_tool(None)
        self.assertEqual((text, out), (CORE, ''))

    def test_ldap_written_again_goes_before_the_block(self):
        self.run_tool(SPEC)
        with redirect_stdout(io.StringIO()):
            tool.ldap_auth(self.path, 'ldap://192.0.2.31:389', 'pw2')
        text = open(self.path).read()
        kids = [c.tag.replace(NS, '') for c in self.auth(text)]
        self.assertLess(kids.index('ldap'), kids.index('oauth'))


if __name__ == '__main__':
    unittest.main()

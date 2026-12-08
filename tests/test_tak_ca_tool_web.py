"""Tests for tak-ca-tool's 8446 commands (roles/tak_cluster/files/tak-ca-tool.py).

    python3 -m unittest discover -s tests
"""
import importlib.util
import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

sys.dont_write_bytecode = True  # keep the cache out of the role

TOOL = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'tak_cluster', 'files',
                    'tak-ca-tool.py')
_spec = importlib.util.spec_from_file_location('tak_ca_tool', TOOL)
tool = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tool)

CORE = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Configuration xmlns="http://bbn.com/marti/xml/config">
    <network multicastTTL="5">
        <input auth="x509" _name="stdssl" protocol="tls" port="8089" coreVersion="2"/>
        <connector port="8443" _name="https"/>
        <connector port="8444" useFederationTruststore="true" _name="fed_https"/>
        {connector}
    </network>
</Configuration>
"""


class WebConnector(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, 'CoreConfig.xml')

    def tearDown(self):
        self.dir.cleanup()

    def run_tool(self, text, on):
        with open(self.path, 'w') as f:
            f.write(text)
        out = io.StringIO()
        with redirect_stdout(out):
            tool.web_connector(self.path, on, 'atakatak')
        with open(self.path) as f:
            return f.read(), out.getvalue()

    def test_tak_default_to_web_certificate(self):
        text, out = self.run_tool(CORE.format(connector=tool.CONNECTOR_TAK), True)
        self.assertIn(tool.connector_web('atakatak'), text)
        self.assertNotIn('_name="cert_https"', text)
        self.assertTrue(out.startswith('changed '))
        # The other connectors are untouched.
        self.assertIn('<connector port="8443" _name="https"/>', text)
        self.assertIn('<connector port="8444" useFederationTruststore="true" _name="fed_https"/>', text)

    def test_already_on_the_web_certificate_is_left_alone(self):
        before = CORE.format(connector=tool.connector_web('atakatak'))
        text, out = self.run_tool(before, True)
        self.assertEqual(text, before)
        self.assertEqual(out, '')

    def test_revert_to_tak_own_certificate(self):
        text, out = self.run_tool(CORE.format(connector=tool.connector_web('atakatak')), False)
        self.assertIn(tool.CONNECTOR_TAK, text)
        self.assertNotIn('takserver-le.jks', text)
        self.assertTrue(out.startswith('changed '))

    def test_a_namespace_prefix_and_a_space_before_the_close(self):
        before = CORE.format(connector='<ns0:connector port="8446" clientAuth="false" _name="cert_https" />')
        text, _ = self.run_tool(before, True)
        self.assertIn(tool.connector_web('atakatak'), text)
        self.assertNotIn('ns0:connector', text)

    def test_no_8446_connector_is_an_error(self):
        with self.assertRaises(SystemExit):
            self.run_tool(CORE.format(connector=''), True)

    def test_mode_and_owner_are_kept(self):
        with open(self.path, 'w') as f:
            f.write(CORE.format(connector=tool.CONNECTOR_TAK))
        os.chmod(self.path, 0o640)
        with redirect_stdout(io.StringIO()):
            tool.web_connector(self.path, True, 'atakatak')
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o640)


if __name__ == '__main__':
    unittest.main()

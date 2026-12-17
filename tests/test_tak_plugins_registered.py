"""Tests for roles/tak_cluster/files/tak-plugins-registered.sh: restart TAK's plugin manager when
its current run could not register its plugins with messaging ("error inititalizing plugins").

The real script runs with systemctl and logger stubbed on PATH; every call is recorded.

    python3 -m unittest discover -s tests
"""
import os
import subprocess
import tempfile
import textwrap
import time
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'tak_cluster', 'files',
                      'tak-plugins-registered.sh')

START = '2026-12-17-11:57:29.100 [main] t.s.plugins.service.PluginService - Starting PluginService v5.8-RELEASE-105\n'
LOADED = '2026-12-17-11:59:06.141 [ForkJoinPool-1-worker-1] t.server.plugins.lab.PingPongPlugin - lab ping-pong plugin started\n'
ERROR = ('2026-12-17-11:59:06.184 [main] tak.server.plugins.PluginStarter - error inititalizing plugins\n'
         'java.lang.NullPointerException\n'
         '\tat com.bbn.marti.service.PluginStore.getInstance(PluginStore.java:21)\n')
STARTED = '2026-12-17-11:59:06.186 [main] t.s.plugins.service.PluginService - Started PluginService in 97.146 seconds\n'


class PluginsRegistered(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.bin = os.path.join(self.dir, 'bin')
        os.mkdir(self.bin)
        self.calls = os.path.join(self.dir, 'calls')
        self.log = os.path.join(self.dir, 'takserver-plugins.log')
        self.stamp = os.path.join(self.dir, 'last')
        self.active = True
        for name, body in (
                ('systemctl', '''
                    echo "systemctl $*" >> "$CALLS"
                    if [ "$1" = is-active ]; then [ -e "$DIR/active" ]; exit; fi
                    exit 0'''),
                ('logger', 'echo "logger $*" >> "$CALLS"')):
            path = os.path.join(self.bin, name)
            with open(path, 'w') as f:
                f.write('#!/bin/bash\n' + textwrap.dedent(body).strip() + '\n')
            os.chmod(path, 0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def run_check(self, log=None, gap=None):
        if log is not None:
            with open(self.log, 'w') as f:
                f.write(log)
        active = os.path.join(self.dir, 'active')
        if self.active:
            open(active, 'w').close()
        elif os.path.exists(active):
            os.remove(active)
        if os.path.exists(self.calls):
            os.remove(self.calls)
        env = dict(os.environ, PATH=self.bin + os.pathsep + os.environ['PATH'], CALLS=self.calls,
                   DIR=self.dir, TAK_PLUGINS_LOG=self.log, TAK_PLUGINS_STAMP=self.stamp)
        if gap is not None:
            env['TAK_PLUGINS_GAP'] = str(gap)
        r = subprocess.run(['bash', SCRIPT], env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        if not os.path.exists(self.calls):
            return []
        with open(self.calls) as f:
            return f.read().splitlines()

    def restarted(self, calls):
        return 'systemctl restart takserver-plugins' in calls

    def test_a_run_that_could_not_register_is_restarted_and_said_so(self):
        calls = self.run_check(START + LOADED + ERROR + STARTED)
        self.assertTrue(self.restarted(calls))
        self.assertTrue(any(c.startswith('logger -t tak-plugins-registered ') for c in calls))

    def test_a_registered_run_is_left_alone(self):
        self.assertFalse(self.restarted(self.run_check(START + LOADED + STARTED)))

    def test_a_run_still_starting_is_left_alone(self):
        self.assertFalse(self.restarted(self.run_check(START + LOADED + ERROR)))

    def test_only_the_current_run_counts(self):
        # The error belongs to the run before the restart that fixed it.
        self.assertFalse(self.restarted(self.run_check(START + ERROR + STARTED + START + LOADED + STARTED)))
        # A good run, then a restart that failed.
        self.assertTrue(self.restarted(self.run_check(START + STARTED + START + ERROR + STARTED)))

    def test_a_log_rotated_since_the_start_is_left_alone(self):
        self.assertFalse(self.restarted(self.run_check(ERROR + STARTED)))

    def test_a_stopped_manager_is_left_alone(self):
        self.active = False
        calls = self.run_check(START + ERROR + STARTED)
        self.assertEqual(calls, ['systemctl is-active --quiet takserver-plugins'])

    def test_no_log_is_left_alone(self):
        self.assertFalse(self.restarted(self.run_check()))

    def test_at_most_one_restart_in_the_gap(self):
        log = START + ERROR + STARTED
        self.assertTrue(self.restarted(self.run_check(log)))
        self.assertFalse(self.restarted(self.run_check(log)))       # same run, within 300 s
        self.assertTrue(self.restarted(self.run_check(log, gap=0)))

    def test_a_stamp_that_is_not_a_number_does_not_stop_it(self):
        with open(self.stamp, 'w') as f:
            f.write('garbage\n')
        self.assertTrue(self.restarted(self.run_check(START + ERROR + STARTED)))
        with open(self.stamp) as f:
            self.assertLessEqual(abs(int(f.read()) - time.time()), 5)


if __name__ == '__main__':
    unittest.main()

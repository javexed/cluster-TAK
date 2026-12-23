"""Tests for roles/tak_cluster_guard: the TAK cluster guard's start (start.sh), its watch
(watch.sh), its library (lib.sh), its health endpoint (health.py) and its delivery canary
(canary.py).

    python3 -m unittest discover -s tests

The real scripts run with their paths pointed into a temporary folder (TCG_* and TAK_HOME) and
systemctl, pgrep, pkill, ss, curl, journalctl, ip, getent, timeout (the TCP probe), logger and
sleep stubbed; every call is recorded. The canary runs against a fake TAK 8089 (needs openssl).
"""
import importlib.util
import json
import os
import select
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest

sys.dont_write_bytecode = True

FILES = os.path.join(os.path.dirname(__file__), '..', 'ansible', 'roles', 'tak_cluster_guard', 'files')
BIN = '/usr/bin:/bin:' + os.path.dirname(sys.executable)

NATS3 = ['192.0.2.1:4222', '192.0.2.2:4222', '192.0.2.3:4222']
CLUSTER_CC = '<Configuration><cluster enabled="true" kubernetes="false" natsURL="nats://tak-nats:4222"/></Configuration>'
USERS = ('<UserAuthenticationFile>'
         '<User identifier="admin" password="x"><groupList>__ANON__</groupList></User>'
         '<User identifier="user1" password="x"><groupList>BLUE</groupList></User>'
         '</UserAuthenticationFile>')
SECONDARY = {'role': 'secondary', 'components': ['messaging', 'api'], 'primary': '192.0.2.1',
             'ignite_unit': 'tak-ignite', 'nats': NATS3}
PRIMARY = {'role': 'primary', 'components': ['config', 'messaging', 'api', 'retention'],
           'ignite_unit': 'tak-ignite', 'nats': NATS3}

SYSTEMCTL = r'''#!/bin/bash
echo "systemctl $*" >> "$CALLS"
q=; [ "$2" = --quiet ] && q=1
u=${3:-$2}; [ -n "$q" ] || u=$2
case "$1" in
  is-active) for a in ${ACTIVE-takserver-messaging tak-ignite}; do [ "$a" = "$u" ] && exit 0; done; exit 3 ;;
  is-failed) for a in $FAILED; do [ "$a" = "$u" ] && exit 0; done; exit 1 ;;
  is-system-running) echo "${SYSTEM_STATE:-running}" ;;
  show) case " $* " in *Result*) echo exit-code ;; *) echo "${MONO:-100000000}" ;; esac ;;
  start) [ "$2" = takserver-config ] && echo "Started TAK Server config Microservice" >> "$CONFIG_LOG" ;;
esac
exit 0
'''

PGREP = r'''#!/bin/bash
echo "pgrep $*" >> "$CALLS"
pat="${@: -1}"
for p in ${PROCS-spring.profiles.active=messaging spring.profiles.active=api}; do
  if [ "$p" = "$pat" ]; then
    case " $* " in *" -o "*) echo 4242 ;; esac
    exit 0
  fi
done
exit 1
'''

TIMEOUT = r'''#!/bin/bash
hp=$(printf '%s' "$*" | grep -oE '/dev/tcp/[^ "]+' | cut -d/ -f4-)
echo "probe $hp" >> "$CALLS"
case " ${REACH-192.0.2.1/4222 192.0.2.2/4222 192.0.2.3/4222 192.0.2.1/8443} " in *" $hp "*) exit 0 ;; esac
exit 1
'''

# curl http://HOST:PORT/cluster -> $PAGE_<last octet> (JSON), or nothing.
CURL = r'''#!/bin/bash
echo "curl $*" >> "$CALLS"
url="${@: -1}"; h=${url#http://}; h=${h%%:*}
v="PAGE_${h##*.}"
[ -n "${!v}" ] && { printf '%s' "${!v}"; exit 0; }
exit 7
'''

SS = r'''#!/bin/bash
echo "ss $*" >> "$CALLS"
case " $* " in
  *" -ltnH "*) [ -n "${NO8089:-}" ] || echo "LISTEN 0 4096 *:8089 *:*" ;;
  *) printf '%s\n' "${SS-0 0 192.0.2.3:41234 192.0.2.2:4222 users:((\"java\",pid=4242,fd=200))}" ;;
esac
'''

JOURNALCTL = r'''#!/bin/bash
echo "journalctl $*" >> "$CALLS"
[ -n "$TOPO" ] && echo "[22:02:15] Topology snapshot [ver=53, locNode=7a72ffa8, servers=$TOPO, clients=4, state=ACTIVE]"
exit 0
'''


class Box:
    """A sandboxed member: the guard's folders, TAK's files and the stubs."""

    def __init__(self, root):
        self.root = root
        p = lambda *a: os.path.join(root, *a)  # noqa: E731
        self.dir, self.etc, self.state, self.logs, self.run_dir = p('opt'), p('etc'), p('state'), p('log'), p('run')
        self.tak, self.stubs, self.gd = p('tak'), p('bin'), p('gd')
        for d in (self.dir, self.etc, self.state, self.logs, self.run_dir, self.stubs, self.gd,
                  os.path.join(self.tak, 'logs'), os.path.join(self.tak, 'work')):
            os.makedirs(d, exist_ok=True)
        for f in ('lib.sh', 'start.sh', 'watch.sh'):
            shutil.copy(os.path.join(FILES, f), os.path.join(self.dir, f))
        self.calls = p('calls.log')
        self.alerts = p('alerts.txt')
        stubs = {'systemctl': SYSTEMCTL, 'pgrep': PGREP, 'timeout': TIMEOUT, 'curl': CURL, 'ss': SS,
                 'journalctl': JOURNALCTL,
                 'ip': '#!/bin/bash\necho "2: br-tak    inet ${SELF-192.0.2.3}/24 scope global br-tak"\n',
                 'getent': '#!/bin/bash\nexit 2\n',
                 'sleep': '#!/bin/sh\necho "sleep $*" >> "$CALLS"\n',
                 'pkill': '#!/bin/sh\necho "pkill $*" >> "$CALLS"\n',
                 'logger': '#!/bin/sh\necho "logger $*" >> "$CALLS"\n'}
        for name, body in stubs.items():
            with open(os.path.join(self.stubs, name), 'w') as f:
                f.write(body)
            os.chmod(os.path.join(self.stubs, name), 0o755)
        with open(os.path.join(self.gd, 'send-alert-email.sh'), 'w') as f:
            f.write('#!/bin/sh\necho "alert $1" >> "$CALLS"\necho "Subject: $1" >> %s\ncat >> %s\n' % (self.alerts, self.alerts))
        os.chmod(os.path.join(self.gd, 'send-alert-email.sh'), 0o755)
        self.setup()

    def setup(self, member=SECONDARY, cluster=True, users=USERS):
        with open(os.path.join(self.tak, 'CoreConfig.xml'), 'w') as f:
            f.write(CLUSTER_CC if cluster else '<Configuration/>')
        with open(os.path.join(self.tak, 'UserAuthenticationFile.xml'), 'w') as f:
            f.write(users)
        conf = os.path.join(self.etc, 'cluster.json')
        if member is None:
            if os.path.exists(conf):
                os.unlink(conf)
        else:
            with open(conf, 'w') as f:
                json.dump(member, f)

    def run(self, script='watch.sh', *args, uptime=5000, rc=0, **env_extra):
        with open(os.path.join(self.root, 'uptime'), 'w') as f:
            f.write('%d.42 9999.00\n' % uptime)
        if os.path.exists(self.calls):
            os.unlink(self.calls)
        env = {'PATH': '%s:%s:/usr/sbin:/sbin' % (self.stubs, BIN), 'CALLS': self.calls,
               'CONFIG_LOG': os.path.join(self.tak, 'logs', 'takserver-config.log'),
               'TCG_DIR': self.dir, 'TCG_ETC': self.etc, 'TCG_STATE': self.state,
               'TCG_LOGDIR': self.logs, 'TCG_RUN': self.run_dir, 'TCG_UPTIME': os.path.join(self.root, 'uptime'),
               'TAK_HOME': self.tak, 'GD_DIR': self.gd, 'TCG_CANARY_DIR': os.path.join(self.etc, 'canary'),
               'TCG_SERVER': 'member-3'}
        env.update({k: str(v) for k, v in env_extra.items()})
        r = subprocess.run(['bash', os.path.join(self.dir, script), *args], capture_output=True, text=True,
                           env=env, timeout=60)
        if rc is not None:
            assert r.returncode == rc, (r.returncode, r.stdout, r.stderr)
        self.last = r
        return open(self.calls).read() if os.path.exists(self.calls) else ''

    def cstate(self):
        with open(os.path.join(self.state, 'cluster-state.json')) as f:
            return json.load(f)

    def restarts(self):
        p = os.path.join(self.logs, 'restarts.log')
        return open(p).read() if os.path.exists(p) else ''

    def alerted(self):
        return open(self.alerts).read() if os.path.exists(self.alerts) else ''

    def write(self, rel, text, mode='w'):
        path = os.path.join(self.root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, mode) as f:
            f.write(text)
        return path


def restarted(calls):
    return [l for l in calls.splitlines() if l.startswith(('systemctl stop', 'systemctl start', 'systemctl restart'))
            and 'tak-cluster-guard-canary' not in l]


class GuardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.box = Box(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()


class TestStart(GuardTest):
    def test_takserver_service_skips_itself_on_a_member_only(self):
        self.box.run('start.sh', 'condition', rc=1)
        self.box.setup(cluster=False)
        self.box.run('start.sh', 'condition', rc=0)
        self.box.setup(member=None)
        self.box.run('start.sh', 'condition', rc=0)
        self.box.setup(member={'components': ['api']})      # no messaging: not a member
        self.box.run('start.sh', 'condition', rc=0)

    def test_kubernetes_or_a_commented_out_cluster_is_not_a_member(self):
        self.box.write('tak/CoreConfig.xml', '<Configuration><cluster enabled="true" kubernetes="true"/></Configuration>')
        self.box.run('start.sh', 'condition', rc=0)
        self.box.write('tak/CoreConfig.xml', '<Configuration><!-- <cluster enabled="true"/> --></Configuration>')
        self.box.run('start.sh', 'condition', rc=0)
        self.box.write('tak/CoreConfig.xml', '<Configuration><cluster\n  enabled="true"\n  kubernetes="false"/></Configuration>')
        self.box.run('start.sh', 'condition', rc=1)

    def test_the_primary_starts_ignite_then_config_then_the_rest(self):
        self.box.setup(member=PRIMARY)
        calls = self.box.run('start.sh', ACTIVE='tak-ignite')
        starts = [l for l in calls.splitlines() if l.startswith('systemctl start')]
        self.assertEqual(starts, ['systemctl start takserver-config', 'systemctl start takserver-messaging',
                                  'systemctl start takserver-api', 'systemctl start takserver-retention'])
        self.assertIn('systemctl is-active --quiet tak-ignite', calls)

    def test_a_secondary_waits_for_the_primary_before_starting_messaging(self):
        calls = self.box.run('start.sh', ACTIVE='tak-ignite')
        lines = calls.splitlines()
        self.assertLess(lines.index('probe 192.0.2.1/8443'), lines.index('systemctl start takserver-messaging'))
        self.assertNotIn('systemctl start takserver-config', calls)

    def test_a_running_member_starts_nothing(self):
        calls = self.box.run('start.sh')
        self.assertEqual([l for l in calls.splitlines() if l.startswith('systemctl start')], [])

    def test_drain_raises_the_flag_and_a_start_takes_it_down(self):
        flag = os.path.join(self.box.run_dir, 'drain')
        calls = self.box.run('start.sh', 'drain', '7')
        self.assertTrue(os.path.exists(flag))
        self.assertIn('sleep 7', calls)
        self.box.run('start.sh', 'undrain')
        self.assertFalse(os.path.exists(flag))
        self.box.run('start.sh', 'drain', '0')
        self.box.run('start.sh', ACTIVE='tak-ignite')
        self.assertFalse(os.path.exists(flag))

    def test_shutdown_drains_with_the_member_s_seconds_and_a_plain_stop_does_not(self):
        self.box.setup(member=dict(SECONDARY, drain_seconds=4))
        self.box.run('start.sh', 'stop')
        self.assertFalse(os.path.exists(os.path.join(self.box.run_dir, 'drain')))
        calls = self.box.run('start.sh', 'stop', SYSTEM_STATE='stopping')
        self.assertIn('sleep 4', calls)

    def test_stop_components_kills_only_tak_s_own_jvms_and_reports_survivors(self):
        calls = self.box.run('start.sh', 'stop-components', rc=1)
        self.assertIn('still running', self.box.last.stdout)
        self.assertIn('pkill -9 -u tak -f spring.profiles.active=messaging', calls)
        self.assertNotIn('pkill -u tak\n', calls)
        self.box.run('start.sh', 'stop-components', PROCS='')


class TestWatch(GuardTest):
    def test_a_host_that_is_no_member_is_left_alone(self):
        self.box.setup(member=None)
        calls = self.box.run()
        self.assertFalse(os.path.exists(os.path.join(self.box.state, 'cluster-state.json')))
        self.assertEqual(restarted(calls), [])

    def test_a_healthy_member_writes_a_healthy_state_and_does_nothing(self):
        calls = self.box.run()
        s = self.box.cstate()
        self.assertEqual((s['members'], s['reachable'], s['quorum_ok'], s['nats_link'], s['role']),
                         (3, 3, True, 'up', 'secondary'))
        self.assertEqual(s['components'], ['messaging', 'api'])
        self.assertEqual(restarted(calls), [])
        self.assertEqual(self.box.alerted(), '')

    def test_the_minority_drains_after_two_checks_and_comes_back(self):
        self.box.run(REACH='192.0.2.3/4222')
        self.assertTrue(self.box.cstate()['quorum_ok'])
        self.box.run(REACH='192.0.2.3/4222')
        self.assertFalse(self.box.cstate()['quorum_ok'])
        self.assertIn('cut off from the cluster', self.box.alerted())
        calls = self.box.run(REACH='192.0.2.3/4222', PROCS='')       # nothing restarts in the minority
        self.assertEqual(restarted(calls), [])
        self.box.run()
        self.assertTrue(self.box.cstate()['quorum_ok'])
        self.assertIn('rejoined the cluster', self.box.alerted())

    def test_reaching_no_member_is_a_nats_outage_not_a_split(self):
        for _ in range(3):
            calls = self.box.run(REACH='')
        self.assertTrue(self.box.cstate()['quorum_ok'])
        self.assertEqual(self.box.alerted().count('Subject: TAK Cluster: no NATS server reachable'), 1)
        self.assertEqual(restarted(calls), [])

    def test_two_members_never_enforce_a_quorum(self):
        self.box.setup(member=dict(SECONDARY, nats=NATS3[:2]))
        for _ in range(3):
            self.box.run(REACH='192.0.2.2/4222')
        s = self.box.cstate()
        self.assertEqual((s['quorum_enforced'], s['quorum_ok']), (False, True))

    def test_a_lost_nats_link_drains_then_restarts_messaging_only(self):
        for i in range(8):
            calls = self.box.run(SS='0 0 192.0.2.3:8089 192.0.2.69:5555 users:(("java",pid=4242,fd=201))')
            self.assertEqual(restarted(calls), [], i)
        self.assertFalse(self.box.cstate()['nats_link_ok'])
        calls = self.box.run(SS='0 0 192.0.2.3:8089 192.0.2.69:5555 users:(("java",pid=4242,fd=201))')
        self.assertEqual(restarted(calls), ['systemctl stop takserver-messaging', 'systemctl start takserver-messaging'])

    def test_startup_grace_holds_every_restart(self):
        for _ in range(10):
            calls = self.box.run(PROCS='', uptime=600)
        self.assertEqual(restarted(calls), [])
        for _ in range(10):
            calls = self.box.run(PROCS='', MONO=4800 * 1000000)       # TAK started 200 s ago
        self.assertEqual(restarted(calls), [])

    def test_only_the_api_missing_restarts_the_api_alone(self):
        for _ in range(8):
            self.assertEqual(restarted(self.box.run(PROCS='spring.profiles.active=messaging')), [])
        calls = self.box.run(PROCS='spring.profiles.active=messaging')
        self.assertEqual(restarted(calls), ['systemctl stop takserver-api', 'systemctl start takserver-api'])
        self.assertIn('the API process has been missing', self.box.restarts())

    def test_messaging_missing_restarts_the_member_in_order(self):
        for _ in range(9):
            calls = self.box.run(PROCS='spring.profiles.active=api')
        self.assertEqual(restarted(calls), ['systemctl stop takserver-api', 'systemctl stop takserver-messaging',
                                            'systemctl start takserver-messaging', 'systemctl start takserver-api'])
        self.assertFalse(os.path.exists(os.path.join(self.box.tak, 'work')))

    def test_8089_not_listening_for_five_minutes_restarts_the_member(self):
        for _ in range(14):
            self.assertEqual(restarted(self.box.run(NO8089=1)), [])
        self.assertNotEqual(restarted(self.box.run(NO8089=1)), [])
        self.assertIn('8089 has not been listening', self.box.restarts())

    def test_a_new_heap_oom_restarts_the_member(self):
        log = self.box.write('tak/logs/takserver-messaging.log', 'started\n')
        self.assertEqual(restarted(self.box.run()), [])
        self.box.write('tak/logs/takserver-messaging.log', 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        self.assertNotEqual(restarted(self.box.run()), [])
        self.assertIn('OutOfMemoryError', self.box.restarts())
        self.assertTrue(os.path.exists(log))

    def test_a_failed_start_is_started_again_after_boot_settles(self):
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=900)), [])
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=1300)
        self.assertIn('systemctl start takserver-messaging', calls)

    def test_a_stopped_member_is_someone_s_planned_stop(self):
        for _ in range(10):
            calls = self.box.run(ACTIVE='tak-ignite', PROCS='')
        self.assertEqual(restarted(calls), [])

    def test_lock_cooldown_cap_and_drain_hold_a_restart(self):
        for blocker in ('lock', 'cooldown', 'cap', 'drain'):
            with self.subTest(blocker=blocker):
                for f in os.listdir(self.box.state):
                    os.unlink(os.path.join(self.box.state, f))
                for f in os.listdir(self.box.run_dir):
                    os.unlink(os.path.join(self.box.run_dir, f))
                if blocker == 'lock':
                    self.box.write('state/restart.lock', '')
                elif blocker == 'cooldown':
                    self.box.write('state/last_restart_time', str(int(time.time()) - 60))
                elif blocker == 'cap':
                    self.box.write('state/restart_window', str(int(time.time())))
                    self.box.write('state/restart_count_24h', '3')
                else:
                    self.box.write('run/drain', '')
                for _ in range(9):
                    calls = self.box.run(PROCS='spring.profiles.active=messaging')
                self.assertEqual(restarted(calls), [])
        self.assertIn('daily restart cap', self.box.restarts())

    def test_left_behind_by_a_split_drains_at_once_and_rejoins_after_two_minutes(self):
        big = json.dumps({'grid_servers': 2})
        self.box.run(TOPO=1, PAGE_1=big, PAGE_2=big)
        self.assertFalse(self.box.cstate()['grid_ok'])
        for _ in range(4):
            self.assertEqual(restarted(self.box.run(TOPO=1, PAGE_1=big, PAGE_2=big)), [])
        calls = self.box.run(TOPO=1, PAGE_1=big, PAGE_2=big)
        r = restarted(calls)
        self.assertEqual(r[:2], ['systemctl stop takserver-api', 'systemctl stop takserver-messaging'])
        self.assertIn('systemctl restart tak-ignite', r)
        self.assertLess(r.index('systemctl restart tak-ignite'), r.index('systemctl start takserver-messaging'))

    def test_a_grid_of_one_with_no_bigger_grid_elsewhere_is_left_alone(self):
        for _ in range(7):
            calls = self.box.run(TOPO=1)
        self.assertTrue(self.box.cstate()['grid_ok'])
        self.assertEqual(restarted(calls), [])

    def test_users_differing_from_every_peer_alert_once_and_never_restart(self):
        other = json.dumps({'userfile': 'aaaaaaaaaaaaaaaa'})
        for _ in range(10):
            calls = self.box.run(PAGE_1=other, PAGE_2=other)
        self.assertFalse(self.box.cstate()['users_ok'])
        self.assertEqual(self.box.alerted().count('differ from the other members'), 1)
        self.assertEqual(restarted(calls), [])
        own = self.box.cstate()['userfile']
        self.box.run(PAGE_1=json.dumps({'userfile': own}), PAGE_2=other)
        self.assertTrue(self.box.cstate()['users_ok'])

    def test_new_subscription_failures_fail_health_for_one_check(self):
        self.box.write('tak/logs/takserver-messaging.log', 'ok\n')
        self.box.run()
        self.box.write('tak/logs/takserver-messaging.log', 'Remote exception adding subscription\n', mode='a')
        self.box.run()
        self.assertFalse(self.box.cstate()['subscriptions_ok'])
        self.box.run()
        self.assertTrue(self.box.cstate()['subscriptions_ok'])

    def _canary(self, last='ok', misses=0, since=0, seen=(), age=5, name='takguard-canary-member-3'):
        for f in ('client.pem', 'client.key', 'ca.pem'):
            self.box.write('etc/canary/' + f, 'x')
        self.box.write('state/canary-state.json', json.dumps({
            'at': time.time() - age, 'name': name, 'seq': 12, 'last': last, 'misses_in_row': misses,
            'missed_since': since or None, 'interval': 20, 'peers_seen': list(seen)}))

    def test_without_a_canary_certificate_delivery_is_off(self):
        self.box.run()
        self.assertEqual(self.box.cstate()['delivery'], 'off')

    def test_the_watch_starts_the_canary_and_two_misses_drain(self):
        self._canary(last='missed', misses=1)
        calls = self.box.run()
        self.assertIn('systemctl start --no-block tak-cluster-guard-canary.service', calls)
        self.assertEqual((self.box.cstate()['delivery'], self.box.cstate()['canary_name']), ('ok', 'takguard-canary-member-3'))
        self._canary(last='missed', misses=2, since=int(time.time()) - 40)
        self.box.run()
        self.assertEqual((self.box.cstate()['delivery'], self.box.cstate()['delivery_ok']), ('failing', False))

    def test_three_minutes_without_delivery_restart_the_member_in_order(self):
        self._canary(last='missed', misses=9, since=int(time.time()) - 200)
        calls = self.box.run()
        self.assertIn('systemctl start takserver-messaging', restarted(calls))
        self._canary(last='missed', misses=9, since=int(time.time()) - 200)
        for f in ('last_restart_time',):
            os.unlink(os.path.join(self.box.state, f))
        calls = self.box.run(REACH='192.0.2.3/4222')          # in the minority: never
        self.assertEqual(restarted(calls), [])

    def test_a_canary_without_a_verdict_is_never_a_failure(self):
        for kind in ('unconnected', 'stale'):
            with self.subTest(kind=kind):
                self._canary(last='unconnected' if kind == 'unconnected' else 'missed', misses=9,
                             since=int(time.time()) - 600, age=5 if kind == 'unconnected' else 400)
                self.box.run()
                self.assertTrue(self.box.cstate()['delivery_ok'])

    def test_other_members_canaries_missing_alert_after_three_minutes(self):
        p1 = json.dumps({'canary_name': 'takguard-canary-member-1'})
        p2 = json.dumps({'canary_name': 'takguard-canary-member-2'})
        for _ in range(9):
            self._canary(seen=['takguard-canary-member-1'])
            self.box.run(PAGE_1=p1, PAGE_2=p2)
        self.assertEqual(self.box.alerted(), '')
        for _ in range(9):
            self._canary(seen=[])
            calls = self.box.run(PAGE_1=p1, PAGE_2=p2)
        self.assertIn('is missing', self.box.alerted())
        self.assertEqual(restarted(calls), [])
        self.assertEqual((self.box.cstate()['delivery_peers'], self.box.cstate()['delivery_peers_seen']), (2, 0))


class TestHealth(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        spec = importlib.util.spec_from_file_location('tcg_health', os.path.join(FILES, 'health.py'))
        self.mod = mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod.CLUSTER_STATE = os.path.join(self.tmp.name, 'cluster-state.json')
        mod.FORK_STATE = os.path.join(self.tmp.name, 'old-state.json')
        mod.DRAIN_FLAG = os.path.join(self.tmp.name, 'drain')
        self.listening = {'8089', '8443'}
        self.active = True

        class R:
            def __init__(self, rc, out=''):
                self.returncode, self.stdout = rc, out

        def fake_run(cmd):
            if cmd[:2] == ['systemctl', 'is-active']:
                return R(0 if self.active else 3)
            if cmd[0] == 'ss':
                port = cmd[-1].rsplit(':', 1)[-1]
                return R(0, 'LISTEN 0 4096 *:%s *:*' % port if port in self.listening else '')
            return R(0)
        mod._run = fake_run

    def tearDown(self):
        self.tmp.cleanup()

    def state(self, path=None, **kw):
        s = {'at': time.time(), 'quorum_ok': True, 'nats_link_ok': True, 'grid_ok': True,
             'subscriptions_ok': True, 'delivery_ok': True, 'userfile': 'abc', 'secret': 'x'}
        s.update(kw)
        with open(path or self.mod.CLUSTER_STATE, 'w') as f:
            json.dump(s, f)

    def test_healthy(self):
        self.state()
        self.assertTrue(self.mod.run_checks()['healthy'])

    def test_each_watch_verdict_fails_it(self):
        for key in ('quorum_ok', 'nats_link_ok', 'grid_ok', 'subscriptions_ok', 'delivery_ok'):
            with self.subTest(key=key):
                self.state(**{key: False})
                self.assertFalse(self.mod.run_checks()['healthy'])

    def test_components_ports_and_the_drain_fail_it(self):
        self.state()
        self.listening = {'8089'}
        self.assertFalse(self.mod.run_checks()['healthy'])
        self.listening = {'8089', '8443'}
        self.active = False
        self.assertFalse(self.mod.run_checks()['healthy'])
        self.active = True
        open(self.mod.DRAIN_FLAG, 'w').close()
        self.assertFalse(self.mod.run_checks()['in_service'])

    def test_a_missing_or_stale_watch_state_never_fails_it(self):
        self.assertTrue(self.mod.run_checks()['healthy'])
        self.state(at=time.time() - 600, quorum_ok=False)
        self.assertTrue(self.mod.run_checks()['healthy'])
        with open(self.mod.CLUSTER_STATE, 'w') as f:
            f.write('not json')
        self.assertTrue(self.mod.run_checks()['healthy'])

    def test_a_restart_holds_503_for_as_long_as_it_may_last(self):
        for age, healthy in ((600, False), (1700, False), (2000, True)):
            with self.subTest(age=age):
                self.state(at=time.time() - age, restarting=True)
                self.assertEqual(self.mod.run_checks()['healthy'], healthy)

    def test_cluster_publishes_only_its_own_fields(self):
        self.state(canary_name='takguard-canary-member-3')
        page = self.mod.public_state()
        self.assertNotIn('secret', page)
        self.assertEqual(page['canary_name'], 'takguard-canary-member-3')
        self.assertEqual(page['userfile'], 'abc')

    def test_the_old_guard_dog_state_counts_until_the_guard_writes_its_own(self):
        self.state(path=self.mod.FORK_STATE, quorum_ok=False)
        self.assertFalse(self.mod.run_checks()['healthy'])
        self.state()
        self.assertTrue(self.mod.run_checks()['healthy'])


def _canary_module():
    spec = importlib.util.spec_from_file_location('tcg_canary', os.path.join(FILES, 'canary.py'))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class FakeTak:
    """A member's 8089: every event a client sends goes to its other clients, unless
    deliver=False. extra: events sent to every client every 0.2 s (another member's canary)."""

    def __init__(self, d, deliver=True, extra=()):
        self.deliver, self.extra = deliver, list(extra)
        self.ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH, cafile=os.path.join(d, 'ca.pem'))
        self.ctx.load_cert_chain(os.path.join(d, 'server.pem'), os.path.join(d, 'server.key'))
        self.ctx.verify_mode = ssl.CERT_REQUIRED
        self.ctx.verify_flags &= ~getattr(ssl, 'VERIFY_X509_STRICT', 0)
        self.lsock = socket.create_server(('127.0.0.1', 0))
        self.port = self.lsock.getsockname()[1]
        self.conns, self.lock, self.stopped, self.io = [], threading.Lock(), False, {}
        threading.Thread(target=self.accept_loop, daemon=True).start()

    def accept_loop(self):
        while not self.stopped:
            try:
                raw, _ = self.lsock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(raw,), daemon=True).start()

    def send_to(self, conn, data):
        try:
            with self.io[conn]:
                conn.sendall(data)
        except (OSError, KeyError):
            pass

    def serve(self, raw):
        try:
            conn = self.ctx.wrap_socket(raw, server_side=True)
        except (ssl.SSLError, OSError):
            raw.close()
            return
        with self.lock:
            self.conns.append(conn)
            self.io[conn] = threading.Lock()
        conn.settimeout(0.2)
        buf, next_extra = b'', 0.0
        while not self.stopped:
            if self.extra and time.time() >= next_extra:
                next_extra = time.time() + 0.2
                for e in self.extra:
                    self.send_to(conn, e)
            if not conn.pending() and not select.select([conn], [], [], 0.1)[0]:
                continue
            try:
                with self.io[conn]:
                    data = conn.recv(65536)
            except (socket.timeout, ssl.SSLWantReadError):
                continue
            except (OSError, ssl.SSLError):
                break
            if not data:
                break
            buf += data
            while b'</event>' in buf:
                i = buf.index(b'</event>') + len(b'</event>')
                event, buf = buf[:i], buf[i:]
                if self.deliver:
                    with self.lock:
                        others = [c for c in self.conns if c is not conn]
                    for c in others:
                        self.send_to(c, event)

    def close(self):
        self.stopped = True
        self.lsock.close()
        with self.lock:
            for c in self.conns:
                try:
                    c.close()
                except OSError:
                    pass


@unittest.skipIf(shutil.which('openssl') is None, 'needs the openssl command')
class TestCanary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        d = cls.d = cls.tmp.name

        def openssl(*args):
            subprocess.run(['openssl', *args], cwd=d, check=True, capture_output=True)
        openssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=test-ca',
                '-keyout', 'ca.key', '-out', 'ca.pem')
        for name, cn, ext in (('server', 'member-1.example.com', 'subjectAltName=DNS:member-1.example.com'),
                              ('client', 'takguard-canary-member-1', 'extendedKeyUsage=clientAuth')):
            openssl('req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=%s' % cn,
                    '-keyout', '%s.key' % name, '-out', '%s.csr' % name)
            with open(os.path.join(d, '%s.ext' % name), 'w') as f:
                f.write(ext + '\n')
            openssl('x509', '-req', '-in', '%s.csr' % name, '-CA', 'ca.pem', '-CAkey', 'ca.key',
                    '-CAcreateserial', '-days', '2', '-extfile', '%s.ext' % name, '-out', '%s.pem' % name)
        os.mkdir(os.path.join(d, 'canary'))
        for f in ('client.pem', 'client.key', 'ca.pem'):
            shutil.copy(os.path.join(d, f), os.path.join(d, 'canary', f))

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def run_canary(self, port, checks=3):
        state = os.path.join(self.d, 'canary-state-%d.json' % port)
        mod = _canary_module()
        t = threading.Thread(target=mod.main, args=([
            '--port', str(port), '--dir', os.path.join(self.d, 'canary'), '--state', state,
            '--interval', '0.6', '--deadline', '0.4', '--checks', str(checks)],), daemon=True)
        t.start()
        t.join(30)
        self.assertFalse(t.is_alive(), 'the canary did not finish')
        with open(state) as f:
            return json.load(f)

    def test_a_delivering_member_passes_every_check(self):
        srv = FakeTak(self.d)
        try:
            s = self.run_canary(srv.port)
        finally:
            srv.close()
        self.assertEqual(s['name'], 'takguard-canary-member-1')
        self.assertEqual((s['last'], s['misses_in_row'], s['missed_since']), ('ok', 0, None))

    def test_a_member_that_delivers_nothing_misses_every_check(self):
        srv = FakeTak(self.d, deliver=False)
        try:
            s = self.run_canary(srv.port)
        finally:
            srv.close()
        self.assertEqual((s['last'], s['misses_in_row']), ('missed', 3))

    def test_nothing_listening_is_unconnected_not_a_miss(self):
        with socket.create_server(('127.0.0.1', 0)) as s:
            port = s.getsockname()[1]
        st = self.run_canary(port, checks=2)
        self.assertEqual((st['last'], st['misses_in_row'], st['connected']), ('unconnected', 0, False))

    def test_other_members_canaries_are_recorded_by_name(self):
        mod = _canary_module()
        peer = mod.cot('takguard-canary-member-2-a', 'abcdef', 7, 30)
        srv = FakeTak(self.d, extra=[peer])
        try:
            s = self.run_canary(srv.port)
        finally:
            srv.close()
        self.assertEqual(s['peers_seen'], ['takguard-canary-member-2'])

    def test_without_its_certificate_the_canary_does_nothing(self):
        mod = _canary_module()
        state = os.path.join(self.d, 'none.json')
        self.assertEqual(mod.main(['--dir', os.path.join(self.d, 'nothing'), '--state', state, '--checks', '1']), 0)
        self.assertFalse(os.path.exists(state))

    def test_one_thread_reads_and_writes_each_connection(self):
        src = open(os.path.join(FILES, 'canary.py')).read()
        self.assertNotIn('import threading', src)


if __name__ == '__main__':
    unittest.main()

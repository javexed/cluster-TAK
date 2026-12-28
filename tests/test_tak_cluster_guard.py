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
BOOT = '0f0e0d0c-1111-2222-3333-444455556666'


def page(**kw):
    """Another member's /cluster page, fresh unless said otherwise."""
    p = {'age': 5, 'stale': False}
    p.update(kw)
    return json.dumps(p)

SYSTEMCTL = r'''#!/bin/bash
echo "systemctl $*" >> "$CALLS"
q=; [ "$2" = --quiet ] && q=1
u=${3:-$2}; [ -n "$q" ] || u=$2
case "$1" in
  is-active) [ -e "$CALLS.units/$u" ] && exit 0; for a in ${ACTIVE-takserver-messaging tak-ignite}; do [ "$a" = "$u" ] && exit 0; done; exit 3 ;;
  is-failed) for a in $FAILED; do [ "$a" = "$u" ] && exit 0; done; exit 1 ;;
  is-system-running) echo "${SYSTEM_STATE:-running}" ;;
  show) case " $* " in *Result*) echo exit-code ;; *) echo "${MONO:-100000000}" ;; esac ;;
  stop) rm -f "$CALLS.units/$2" ;;
  start) mkdir -p "$CALLS.units"; touch "$CALLS.units/$2"; [ "$2" = takserver-config ] && echo "Started TAK Server config Microservice" >> "$CONFIG_LOG" ;;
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
        self.boot(BOOT)
        self.setup()

    def boot(self, boot_id):
        with open(os.path.join(self.root, 'boot_id'), 'w') as f:
            f.write(boot_id + '\n')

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
        shutil.rmtree(self.calls + '.units', ignore_errors=True)     # units started in this run
        env = {'PATH': '%s:%s:/usr/sbin:/sbin' % (self.stubs, BIN), 'CALLS': self.calls,
               'CONFIG_LOG': os.path.join(self.tak, 'logs', 'takserver-config.log'),
               'TCG_DIR': self.dir, 'TCG_ETC': self.etc, 'TCG_STATE': self.state,
               'TCG_LOGDIR': self.logs, 'TCG_RUN': self.run_dir, 'TCG_UPTIME': os.path.join(self.root, 'uptime'),
               'TCG_BOOT_ID': os.path.join(self.root, 'boot_id'),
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

    def test_with_a_cluster_json_the_condition_fails_closed(self):
        broken = os.path.join(self.box.stubs, 'python3')
        with open(broken, 'w') as f:
            f.write('#!/bin/sh\nexit 127\n')
        os.chmod(broken, 0o755)
        self.box.run('start.sh', 'condition', rc=1)                 # python3 not running
        os.unlink(broken)
        self.box.write('etc/cluster.json', '{"components": ["messaging"')
        self.box.run('start.sh', 'condition', rc=1)                 # cluster.json unreadable
        self.box.setup()
        os.unlink(os.path.join(self.box.tak, 'CoreConfig.xml'))
        self.box.run('start.sh', 'condition', rc=1)                 # CoreConfig missing
        self.box.setup()
        if os.geteuid() != 0:
            os.chmod(os.path.join(self.box.tak, 'CoreConfig.xml'), 0)
            self.box.run('start.sh', 'condition', rc=1)             # CoreConfig unreadable
            os.chmod(os.path.join(self.box.tak, 'CoreConfig.xml'), 0o644)
        os.rename(os.path.join(self.box.dir, 'lib.sh'), os.path.join(self.box.dir, 'lib.sh.x'))
        self.box.run('start.sh', 'condition', rc=1)                 # lib.sh missing
        self.box.setup(member=None)
        self.box.run('start.sh', 'condition', rc=0)                 # no cluster.json: TAK as usual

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
                    self.box.write('run/restart.lock', '%s 4990' % BOOT)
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
        big = page(grid_servers=2)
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
        other = page(userfile='aaaaaaaaaaaaaaaa')
        for _ in range(10):
            calls = self.box.run(PAGE_1=other, PAGE_2=other)
        self.assertFalse(self.box.cstate()['users_ok'])
        self.assertEqual(self.box.alerted().count('differ from the other members'), 1)
        self.assertEqual(restarted(calls), [])
        own = self.box.cstate()['userfile']
        self.box.run(PAGE_1=page(userfile=own), PAGE_2=other)
        self.assertTrue(self.box.cstate()['users_ok'])

    def test_subscription_failures_two_checks_in_a_row_fail_health_for_that_check(self):
        log = 'tak/logs/takserver-messaging.log'
        self.box.write(log, 'ok\n')
        self.box.run()
        self.box.write(log, 'Remote exception adding subscription\n' * 3, mode='a')
        self.box.run()
        s = self.box.cstate()           # one check's lines alone: published, not failed
        self.assertEqual((s['subscriptions_ok'], s['subscriptions_failing']), (True, True))
        self.box.write(log, 'Remote exception adding subscription\n', mode='a')
        self.box.run()
        self.assertFalse(self.box.cstate()['subscriptions_ok'])
        self.box.run()
        s = self.box.cstate()
        self.assertEqual((s['subscriptions_ok'], s['subscriptions_failing']), (True, True))
        self.box.run()
        self.assertFalse(self.box.cstate()['subscriptions_failing'])

    def test_subscription_failures_on_most_members_are_cluster_wide(self):
        log = 'tak/logs/takserver-messaging.log'
        self.box.write(log, 'ok\n')
        self.box.run()
        failing = page(subscriptions_failing=True)
        for _ in range(3):
            self.box.write(log, 'Remote exception adding subscription\n', mode='a')
            self.box.run(PAGE_1=failing, PAGE_2=failing)
            s = self.box.cstate()
            self.assertEqual((s['subscriptions_ok'], s['subscriptions_cluster_wide']), (True, True))
        self.assertEqual(self.box.alerted().count('cannot subscribe on most members'), 1)
        # One of two others failing is not most: this member's own failure counts again, once the
        # others have not said so for 3 minutes.
        for _ in range(9):
            self.box.write(log, 'Remote exception adding subscription\n', mode='a')
            self.box.run(PAGE_1=failing, PAGE_2=page(subscriptions_failing=False))
            self.assertTrue(self.box.cstate()['subscriptions_cluster_wide'])
        self.box.write(log, 'Remote exception adding subscription\n', mode='a')
        self.box.run(PAGE_1=failing, PAGE_2=page(subscriptions_failing=False))
        self.assertFalse(self.box.cstate()['subscriptions_ok'])
        # A stale page says nothing.
        self.box.write(log, 'Remote exception adding subscription\n', mode='a')
        stale = page(subscriptions_failing=True, age=600, stale=True)
        self.box.run(PAGE_1=stale, PAGE_2=stale)
        self.assertFalse(self.box.cstate()['subscriptions_ok'])

    def _canary(self, last='ok', misses=0, since=0, seen=(), age=5, name='takguard-canary-member-3',
                missed_for=None, box=None):
        box = box or self.box
        for f in ('client.pem', 'client.key', 'ca.pem'):
            box.write('etc/canary/' + f, 'x')
        s = {'at': time.time() - age, 'name': name, 'seq': 12, 'last': last, 'misses_in_row': misses,
             'missed_since': since or None, 'interval': 20, 'peers_seen': list(seen)}
        if missed_for is not None:
            s['missed_for'] = missed_for
        box.write('state/canary-state.json', json.dumps(s))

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
        p1 = page(canary_name='takguard-canary-member-1')
        p2 = page(canary_name='takguard-canary-member-2')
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


    def test_an_even_split_drains_neither_half(self):
        n4 = NATS3 + ['192.0.2.4:4222']
        self.box.setup(member=dict(SECONDARY, nats=n4))
        for reach in ('192.0.2.1/4222 192.0.2.2/4222', '192.0.2.3/4222 192.0.2.4/4222'):
            with self.subTest(reach=reach):
                for f in os.listdir(self.box.state):
                    os.unlink(os.path.join(self.box.state, f))
                self._canary(last='missed', misses=9, missed_for=200)
                for _ in range(3):
                    calls = self.box.run(REACH=reach)
                s = self.box.cstate()
                self.assertEqual((s['members'], s['reachable'], s['quorum_ok']), (4, 2, True))
                self.assertEqual(restarted(calls), [])               # no majority: no restart
        for _ in range(2):
            self.box.run(REACH='192.0.2.3/4222')                     # 1 of 4 is the minority
        self.assertFalse(self.box.cstate()['quorum_ok'])

    def test_no_nats_at_all_never_restarts_messaging_and_the_count_starts_again(self):
        lost = '0 0 192.0.2.3:8089 192.0.2.69:5555 users:(("java",pid=4242,fd=201))'
        self.box.write('state/nats_link_bad', '12')
        calls = self.box.run(REACH='', SS=lost)
        self.assertEqual(restarted(calls), [])
        self.assertFalse(os.path.exists(os.path.join(self.box.state, 'nats_link_bad')))
        calls = self.box.run(SS=lost)                               # NATS back: counting from 1
        self.assertEqual(restarted(calls), [])
        self.assertTrue(self.box.cstate()['nats_link_ok'])

    def test_peers_restarting_or_draining_defer_a_restart(self):
        for busy in (page(restarting=True), page(draining=True),
                     json.dumps({'stale': True, 'age': 300, 'restarting': True}),
                     json.dumps({'stale': True, 'draining': True})):
            with self.subTest(busy=busy):
                for f in os.listdir(self.box.state):
                    os.unlink(os.path.join(self.box.state, f))
                for _ in range(12):
                    calls = self.box.run(PROCS='spring.profiles.active=api', PAGE_1=busy, PAGE_2=page())
                    self.assertEqual(restarted(calls), [])
        self.assertEqual(self.box.restarts().count('another member reports'), 4)
        calls = self.box.run(PROCS='spring.profiles.active=api', PAGE_1=page(), PAGE_2=page())
        self.assertIn('systemctl start takserver-messaging', restarted(calls))
        # A restart flag older than any restart lasts is not one.
        for f in ('last_restart_time',):
            os.unlink(os.path.join(self.box.state, f))
        for _ in range(9):
            calls = self.box.run(PROCS='spring.profiles.active=api',
                                 PAGE_1=json.dumps({'stale': True, 'age': 4000, 'restarting': True}))
        self.assertIn('systemctl start takserver-messaging', restarted(calls))

    def test_a_forgotten_drain_does_not_hold_the_others_back(self):
        old, new = page(draining=True, draining_for=3700), page(draining=True, draining_for=3500)
        for _ in range(9):
            calls = self.box.run(PROCS='spring.profiles.active=api', PAGE_1=new)
        self.assertEqual(restarted(calls), [])
        calls = self.box.run(PROCS='spring.profiles.active=api', PAGE_1=old,
                             PAGE_2=json.dumps({'stale': True, 'draining': True, 'draining_for': 200000}))
        self.assertIn('systemctl start takserver-messaging', restarted(calls))

    def test_a_restart_waiting_ten_minutes_for_another_member_alerts_once(self):
        for i in range(60):
            self.box.run(PROCS='spring.profiles.active=api', PAGE_1=page(draining=True))
            self.assertEqual(self.box.alerted().count('is waiting for another member'), int(i >= 9 + 29 - 1), i)

    def test_a_drain_somebody_forgot_alerts_on_the_member_itself(self):
        flag = self.box.write('run/drain', '')
        self.box.run()
        self.assertEqual(self.box.alerted(), '')
        os.utime(flag, (time.time() - 3700,) * 2)
        for _ in range(3):
            self.box.run()
        self.assertEqual(self.box.alerted().count('has been drained for 61 minutes'), 1)

    def test_two_members_due_at_once_only_one_restarts(self):
        # Neither saw the other at the first look; by the second both say they are about to.
        with open(os.path.join(self.box.stubs, 'sleep'), 'w') as f:
            f.write('#!/bin/sh\necho "sleep $*" >> "$CALLS"\ntouch %s/looked\n' % self.box.root)
        with open(os.path.join(self.box.stubs, 'curl'), 'w') as f:
            f.write('#!/bin/bash\nh=${@: -1}; h=${h#http://}; h=${h%%%%:*}\n'
                    '[ -e %s/looked ] && v=LATER_${h##*.} || v=PAGE_${h##*.}\nprintf "%%s" "${!v}"\n' % self.box.root)
        claim = page(restarting=True, claiming=True)
        for me, other, goes in (('192.0.2.1', 'LATER_2', True), ('192.0.2.3', 'LATER_2', False),
                                ('192.0.2.1', 'LATER_3', True), ('192.0.2.2', 'LATER_1', False)):
            for says in (claim, page(restarting=True)):
                with self.subTest(me=me, other=other, says=says):
                    for d in (self.box.state, self.box.run_dir):
                        for f in os.listdir(d):
                            os.unlink(os.path.join(d, f))
                    p = os.path.join(self.box.root, 'looked')
                    os.path.exists(p) and os.unlink(p)
                    calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', SELF=me, **{other: says})
                    self.assertIn('sleep 6', calls)
                    # One already restarting goes first, wherever it is listed.
                    self.assertEqual(restarted(calls) != [], goes and says is claim)
                    if not (goes and says is claim):
                        s = self.box.cstate()
                        self.assertEqual((s['restarting'], s['claiming']), (False, False))
                        with open(os.path.join(self.box.state, 'restart_count_24h')) as f:
                            self.assertEqual(f.read().strip(), '0')

    def test_a_heap_oom_waits_for_its_turn(self):
        log = 'tak/logs/takserver-messaging.log'
        self.box.write(log, 'ok\n')
        self.box.run()
        self.box.write(log, 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        self.assertEqual(restarted(self.box.run(PAGE_1=page(restarting=True))), [])
        self.assertEqual(restarted(self.box.run(PAGE_1=page(restarting=True))), [])
        self.assertIn('systemctl start takserver-messaging', restarted(self.box.run()))
        # Started again by someone else meanwhile: it is over.
        os.unlink(os.path.join(self.box.state, 'last_restart_time'))
        self.box.write(log, 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        self.box.run(PAGE_1=page(restarting=True))
        self.assertEqual(restarted(self.box.run(MONO='900000000')), [])

    def test_what_a_dying_jvm_logs_makes_no_second_restart(self):
        log = 'tak/logs/takserver-messaging.log'
        self.box.write(log, 'ok\n')
        self.box.run()
        with open(os.path.join(self.box.stubs, 'pkill'), 'w') as f:
            f.write('#!/bin/sh\necho "java.lang.OutOfMemoryError: Java heap space" >> "$TAK_HOME/logs/takserver-messaging.log"\n')
        self.box.write(log, 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        self.assertNotEqual(restarted(self.box.run()), [])
        for up in (5700, 6100, 7000):
            self.assertEqual(restarted(self.box.run(uptime=up, MONO='5010000000')), [], up)
        # A new one still counts.
        self.box.write(log, 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        self.assertNotEqual(restarted(self.box.run(uptime=7100, MONO='5010000000')), [])

    def test_a_restart_lasts_until_the_member_serves_and_a_failed_start_is_made_again(self):
        # 8089 listens at the fifth look; the first start fails at the second.
        with open(os.path.join(self.box.stubs, 'sleep'), 'w') as f:
            f.write("""#!/bin/bash
echo "sleep $*" >> "$CALLS"
[ "$1" = 5 ] || exit 0
echo x >> %(r)s/looks; n=$(wc -l < %(r)s/looks)
grep -o '"restarting": [a-z]*' %(r)s/state/cluster-state.json >> "$CALLS"
[ "$n" = 1 ] && echo "ERROR o.s.boot.SpringApplication - Application run failed" >> "$TAK_HOME/logs/takserver-messaging.log"
[ "$n" = 5 ] && touch %(r)s/serves
exit 0
""" % {'r': self.box.root})
        with open(os.path.join(self.box.stubs, 'ss'), 'w') as f:
            f.write('#!/bin/bash\n[ -e %s/serves ] && echo LISTEN\nexit 0\n' % self.box.root)
        self.box.write('tak/logs/takserver-messaging.log', 'SpringApplication - Application run failed (an old one)\n')
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging')
        self.assertEqual(calls.count('"restarting": true'), 5)
        self.assertEqual(calls.count('systemctl start takserver-messaging'), 2)
        self.assertEqual(calls.count('systemctl start takserver-api'), 2)
        self.assertIn('the start of messaging failed', self.box.restarts())
        self.assertFalse(os.path.exists(os.path.join(self.box.run_dir, 'restart.lock')))

    def test_a_heap_oom_is_not_acted_on_hours_later(self):
        self.box.write('state/oom_bad', '%s 100 1000 api\n' % BOOT)
        self.assertNotEqual(restarted(self.box.run(uptime=6300)), [])
        os.unlink(os.path.join(self.box.state, 'last_restart_time'))
        self.box.write('state/oom_bad', '%s 100 1000 api\n' % BOOT)
        self.assertEqual(restarted(self.box.run(uptime=6500)), [])

    FAILED = {'ACTIVE': 'tak-ignite', 'FAILED': 'takserver-messaging'}

    def stub(self, name, body):
        with open(os.path.join(self.box.stubs, name), 'w') as f:
            f.write('#!/bin/bash\n' + body)

    def test_the_alert_follows_the_restart_with_its_outcome_and_waits_until_it_gets_out(self):
        sender = os.path.join(self.box.gd, 'send-alert-email.sh')
        with open(sender) as f:
            works = f.read()
        with open(sender, 'w') as f:
            f.write('#!/bin/sh\necho tried >> %s/tried\nexit 3\n' % self.box.root)
        self.box.run(**self.FAILED)
        self.assertFalse(os.path.exists(os.path.join(self.box.root, 'tried')))     # does not hold the restart up
        for _ in range(12):
            self.box.run()
        with open(os.path.join(self.box.root, 'tried')) as f:
            self.assertEqual(f.read().count('tried'), 1)
        with open(sender, 'w') as f:
            f.write(works)
        for _ in range(20):
            self.box.run()
        self.assertEqual(self.box.alerted().count('Subject: TAK Cluster Alert on member-3'), 1)
        self.assertIn('failed to start', self.box.alerted())
        self.assertIn('It serves again', self.box.alerted())

    def test_a_restart_alert_nobody_takes_is_given_up_after_a_day(self):
        with open(os.path.join(self.box.gd, 'send-alert-email.sh'), 'w') as f:
            f.write('#!/bin/sh\nexit 3\n')
        self.box.run(**self.FAILED)
        self.box.run()
        mail = os.path.join(self.box.state, 'restart_mail')
        self.assertTrue(os.path.exists(mail))
        os.utime(mail, (time.time() - 90000,) * 2)
        self.box.run()
        self.assertFalse(os.path.exists(mail))

    def test_a_restart_that_never_serves_says_so_and_gives_the_others_their_turn(self):
        calls = self.box.run(NO8089=1, **self.FAILED)
        self.assertEqual(calls.count('systemctl start takserver-messaging'), 1)
        self.assertIn('NOT serving', self.box.restarts())
        self.assertIn('nothing listens on 8089 or 8443', self.box.restarts())
        self.box.run(NO8089=1)
        self.assertIs(self.box.cstate()['restarting'], False)
        self.assertIn('NOT serving', self.box.alerted())

    def test_a_start_that_fails_at_once_is_made_again_once(self):
        self.stub('systemctl', SYSTEMCTL.replace('#!/bin/bash\n', '').replace('  start) ', """  start)
    [ "$2" = takserver-api ] && echo "o.s.boot.SpringApplication - Application run failed" >> "$TAK_HOME/logs/takserver-api.log"
    """))
        calls = self.box.run(NO8089=1, **self.FAILED)
        # Both, stopped before either starts: one stopped while the other starts makes it fail.
        self.assertEqual([l.split()[1:] for l in restarted(calls)],
                         2 * [['stop', 'takserver-api'], ['stop', 'takserver-messaging'],
                              ['start', 'takserver-messaging'], ['start', 'takserver-api']])

    def test_a_planned_stop_during_the_wait_is_left_alone(self):
        for how in ('rm -f "$CALLS.units/takserver-messaging"', 'touch "$TCG_RUN/drain"'):
            with self.subTest(how=how):
                self.stub('sleep', """echo "sleep $*" >> "$CALLS"
[ "$1" = 5 ] || exit 0
echo "--- operation" >> "$CALLS"
%s
echo "SpringApplication - Application run failed" >> "$TAK_HOME/logs/takserver-messaging.log"
""" % how)
                calls = self.box.run(NO8089=1, **self.FAILED)
                self.assertEqual(restarted(calls.split('--- operation', 1)[1]), [])
                self.assertIn('left alone', self.box.restarts())
                shutil.rmtree(self.box.state)
                os.makedirs(self.box.state)

    def test_a_restart_waits_for_the_api_too(self):
        self.stub('ss', """case " $* " in *:8089*) echo LISTEN ;; *:8443*) [ -e %s/api ] && echo LISTEN ;; esac
""" % self.box.root)
        self.stub('sleep', """echo "sleep $*" >> "$CALLS"
[ "$1" = 5 ] && touch %s/api
exit 0
""" % self.box.root)
        self.assertIn('sleep 5\n', self.box.run(**self.FAILED))
        self.assertIn('serves again', self.box.restarts())

    def test_the_api_not_listening_for_five_minutes_restarts_the_api(self):
        self.stub('ss', SS.replace('#!/bin/bash\n', '').replace('*" -ltnH "*)', '*:8443*) ;;\n  *" -ltnH "*)'))
        for _ in range(14):
            self.assertEqual(restarted(self.box.run()), [])
        self.assertEqual(restarted(self.box.run()), ['systemctl stop takserver-api', 'systemctl start takserver-api'])

    def test_a_restart_cut_short_is_finished_by_the_next_check(self):
        self.stub('sleep', '[ "$1" = 1 ] && kill -TERM $PPID\nexit 0\n')          # between stop and start
        calls = self.box.run(rc=None, **self.FAILED)
        self.assertNotIn('systemctl start takserver', calls)
        self.stub('sleep', 'exit 0\n')
        with open(os.path.join(self.box.gd, 'send-alert-email.sh'), 'a') as f:      # what the others see
            f.write('cp %s/cluster-state.json %s/at-alert.json\n' % (self.box.state, self.box.root))
        drained = os.path.join(self.box.run_dir, 'drain')
        open(drained, 'w').close()
        self.assertEqual(restarted(self.box.run(uptime=5010, ACTIVE='tak-ignite')), [])         # someone's now
        self.assertIs(self.box.cstate()['restarting'], False)      # the others do not wait for it
        os.unlink(drained)
        self.box.write('state/restart_mail', 'x\n')                # an alert still to send, before the start
        self.assertEqual(restarted(self.box.run(uptime=5020, ACTIVE='tak-ignite'))[-2:],
                         ['systemctl start takserver-messaging', 'systemctl start takserver-api'])
        with open(os.path.join(self.box.root, 'at-alert.json')) as f:
            self.assertIs(json.load(f)['restarting'], True)
        self.assertIn('cut short', self.box.restarts())
        self.assertEqual(restarted(self.box.run(uptime=5040, ACTIVE='tak-ignite')), [])         # a planned stop
        self.box.run()
        self.assertIn('The restart was cut short', self.box.alerted())

    def test_a_restart_cut_short_on_the_primary_starts_config_first_again(self):
        self.box.setup(member=PRIMARY)
        self.box.write('run/restart.unfinished', '%s 4990 config messaging api retention\n' % BOOT)
        calls = restarted(self.box.run(ACTIVE='tak-ignite takserver-config'))
        self.assertIn('systemctl stop takserver-config', calls)
        self.assertEqual([c for c in calls if ' start ' in c][:2],
                         ['systemctl start takserver-config', 'systemctl start takserver-messaging'])

    def test_a_check_the_timer_starts_during_a_planned_stop_does_not_undo_it(self):
        # The new check comes as the first watch is stopped, and restarts TAK; it is stopped as well.
        self.stub('systemctl', SYSTEMCTL.replace('#!/bin/bash\n', '').replace('  stop) ', """  stop)
    if [ "$2" = tak-cluster-guard-watch.service ]; then
      echo x >> "$CALLS.fired"
      [ "$(wc -l < "$CALLS.fired")" = 1 ] && touch "$CALLS.late"
    elif [ "$2" = takserver-messaging ] && [ -e "$CALLS.late" ]; then
      rm -f "$CALLS.late" "$CALLS.units/$2"; echo "timer: start" >> "$CALLS"
      mkdir -p "$CALLS.units"; touch "$CALLS.units/takserver-messaging" "$CALLS.units/takserver-api"; exit 0
    fi
    """))
        calls = self.box.run('start.sh', 'stop-components', PROCS='')
        self.assertIn('timer: start', calls)
        self.assertEqual(os.listdir(self.box.calls + '.units'), [])
        # A failed unit would be started again when the guard's cooldown ends.
        self.assertIn('systemctl reset-failed takserver-messaging takserver-api', calls)

    def test_a_planned_stop_ends_a_restart_of_the_guards(self):
        self.box.write('run/restart.unfinished', '%s 4990 messaging api\n' % BOOT)
        calls = self.box.run('start.sh', 'stop-components', PROCS='')
        self.assertLess(calls.index('systemctl stop tak-cluster-guard-watch.service'),
                        calls.index('systemctl stop takserver-messaging'))
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite')), [])

    def test_the_api_started_alone_gets_its_time(self):
        self.stub('ss', SS.replace('#!/bin/bash\n', '').replace('*" -ltnH "*)', '*:8443*) ;;\n  *" -ltnH "*)'))
        self.stub('systemctl', SYSTEMCTL.replace('#!/bin/bash\n', '').replace(
            '  show) case " $* " in', '  show) case " $* " in *takserver-api*) echo 4990000000 ;;'))
        for i in range(25):
            self.assertEqual(restarted(self.box.run(uptime=5000 + 20 * i)), [])

    def test_a_planned_stop_with_no_restart_cut_short_starts_nothing(self):
        self.box.run()
        for up in (5020, 6000, 9000):
            self.assertEqual(restarted(self.box.run(uptime=up, ACTIVE='tak-ignite')), [])
        self.box.write('run/restart.unfinished', 'another-boot 4900 messaging api\n')
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite')), [])

    def test_an_oom_of_a_jvm_somebody_restarted_is_over(self):
        log = 'tak/logs/takserver-messaging.log'
        self.box.write(log, 'ok\n')
        self.box.run()
        self.box.write(log, 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        for up in (5040, 5200, 5700, 6000):
            self.assertEqual(restarted(self.box.run(uptime=up, MONO='5020000000')), [], up)
        self.box.write(log, 'java.lang.OutOfMemoryError: Java heap space\n', mode='a')
        self.assertNotEqual(restarted(self.box.run(uptime=6020, MONO='5020000000')), [])

    def test_an_oom_of_the_api_while_messaging_restarts_still_counts(self):
        for c in ('messaging', 'api'):
            self.box.write('tak/logs/takserver-%s.log' % c, 'ok\n')
        self.stub('sleep', '[ "$1" = 1 ] && echo "OutOfMemoryError: Java heap space" >> "$TAK_HOME/logs/takserver-api.log"\nexit 0\n')
        lost = '0 0 192.0.2.3:1 192.0.2.9:99 users:(("java",pid=4242,fd=2))'
        got = [restarted(self.box.run(uptime=5000 + 20 * i, SS=lost)) for i in range(9)]
        self.assertEqual(got[-1], ['systemctl stop takserver-messaging', 'systemctl start takserver-messaging'])
        self.stub('sleep', 'exit 0\n')
        self.assertIn('systemctl start takserver-api', restarted(self.box.run(uptime=6200)))

    def test_a_member_starting_reads_as_restarting_to_the_others(self):
        self.box.run(NO8089=1, uptime=300)
        self.assertIs(self.box.cstate()['restarting'], True)
        self.box.run(uptime=300)
        self.assertIs(self.box.cstate()['restarting'], False)
        self.box.run(NO8089=1, uptime=900)                       # not serving 10 minutes on: not starting
        self.assertIs(self.box.cstate()['restarting'], False)

    def test_a_text_that_failed_is_no_alert(self):
        os.unlink(os.path.join(self.box.gd, 'send-alert-email.sh'))
        self.box.write('opt/t.sh', '. "$TCG_DIR/lib.sh"; tcg_alert s b; echo "rc=$?"\n')
        self.box.run('t.sh')
        self.assertIn('rc=0', self.box.last.stdout)              # nobody to send to
        self.box.write('etc/alert-relay.env', 'TCG_ALERT_PORT=1\n')
        shutil.copy(os.path.join(FILES, 'alert_forward.py'), self.box.dir)
        self.box.run('t.sh')
        self.assertIn('rc=1', self.box.last.stdout)

    def test_an_alert_that_did_not_get_out_is_raised_again_while_the_fault_lasts(self):
        sender = os.path.join(self.box.gd, 'send-alert-email.sh')
        with open(sender) as f:
            works = f.read()
        with open(sender, 'w') as f:
            f.write('#!/bin/sh\necho "tried" >> %s/tried\nexit 3\n' % self.box.root)      # held, or no relay
        cut = {'REACH': '192.0.2.3/4222'}
        for _ in range(12):
            self.box.run(**cut)
        with open(os.path.join(self.box.root, 'tried')) as f:
            self.assertEqual(f.read().count('tried'), 1)                    # not at every check
        with open(sender, 'w') as f:
            f.write(works)
        for _ in range(20):
            self.box.run(**cut)
        self.assertEqual(self.box.alerted().count('is cut off from the cluster'), 1)
        self.assertEqual(self.box.restarts().count('minority: reaches'), 1)
        self.box.run()
        self.assertEqual(self.box.alerted().count('rejoined the cluster'), 1)
        # Over before its alert got out (the management VM was cut off too): the return says it.
        with open(sender, 'w') as f:
            f.write('#!/bin/sh\nexit 3\n')
        for _ in range(3):
            self.box.run(**cut)
        with open(sender, 'w') as f:
            f.write(works)
        for _ in range(3):
            self.box.run()
        self.assertEqual(self.box.alerted().count('is cut off from the cluster'), 1)
        self.assertEqual(self.box.alerted().count('rejoined the cluster'), 2)

    def test_a_file_that_is_not_there_prints_no_error(self):
        self.box.run()
        self.assertEqual(self.box.last.stderr, '')

    def test_a_restart_lock_older_than_any_restart_is_ignored(self):
        self.box.write('state/restart.lock', '')                      # an older guard's, in /var/lib
        self.box.write('run/restart.lock', '%s 100' % BOOT)          # 4900 s old in this boot
        for _ in range(9):
            calls = self.box.run(PROCS='spring.profiles.active=messaging')
        self.assertEqual(restarted(calls), ['systemctl stop takserver-api', 'systemctl start takserver-api'])
        self.assertIn('ignoring a restart lock 4900 s old', self.box.restarts())
        self.assertFalse(os.path.exists(os.path.join(self.box.state, 'restart.lock')))
        self.assertFalse(os.path.exists(os.path.join(self.box.run_dir, 'restart.lock')))
        for lock in ('ffff0000-1111-2222-3333-444455556666 4990', ''):   # an earlier boot; no content
            with self.subTest(lock=lock):
                for f in os.listdir(self.box.state):
                    os.unlink(os.path.join(self.box.state, f))
                path = self.box.write('run/restart.lock', lock)
                os.utime(path, (time.time() - 7200,) * 2)
                for _ in range(9):
                    calls = self.box.run(PROCS='spring.profiles.active=messaging')
                self.assertNotEqual(restarted(calls), [])

    def test_unreadable_restart_counters_never_mean_no_restart_yet(self):
        # What a write that failed on a full disk leaves: the files truncated.
        self.box.write('state/last_restart_time', '')
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging')
        self.assertEqual(restarted(calls), [])
        self.assertIn('could not be read', self.box.restarts())
        with open(os.path.join(self.box.state, 'last_restart_time')) as f:
            self.assertEqual(f.read().split()[:2], [BOOT, '5000'])  # the cooldown runs from now
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=5800)), [])
        self.box.write('state/restart_window', '%s 4000 %d' % (BOOT, time.time()))
        # The day's count: written anew with one restart left, after a cooldown from now.
        self.box.write('state/restart_count_24h', '')
        for uptime in (6000, 6800):
            calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=uptime)
            self.assertEqual(restarted(calls), [])
        self.assertIn('restart_count_24h could not be read', self.box.restarts())
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=7000)
        self.assertIn('systemctl start takserver-messaging', calls)
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=8000)
        self.assertEqual(restarted(calls), [])
        self.assertIn('daily restart cap', self.box.alerted())

    def test_a_full_disk_never_turns_into_a_restart_every_check(self):
        # ulimit -f 0: every write to a file fails after it is truncated, like a full disk. The
        # stubs' record goes through a pipe, which the limit does not cover.
        self.box.write('opt/full.sh', '''#!/bin/bash
real="$CALLS"; fifo="$CALLS.fifo"; rm -f "$fifo"; mkfifo "$fifo"
cat "$fifo" >> "$real" & catpid=$!
exec 9>"$fifo"
export CALLS="$fifo"
trap "" XFSZ
( ulimit -f 0; bash "$TCG_DIR/watch.sh" )
exec 9>&-; wait $catpid
''')
        said = ''
        for _ in range(4):
            calls = self.box.run('full.sh', rc=None, ACTIVE='tak-ignite', FAILED='takserver-messaging')
            self.assertEqual(restarted(calls), [])
            said += calls
        self.assertIn('cannot be', said)                            # said so, in the journal

    def test_the_clock_stepped_back_holds_a_restart_for_one_cooldown_only(self):
        self.box.write('state/last_restart_time', str(int(time.time()) + 365 * 86400))
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging')), [])
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=6000)
        self.assertIn('systemctl start takserver-messaging', calls)
        # A day's window begun "in the future" begins again from now and keeps its count.
        for f in os.listdir(self.box.state):
            os.unlink(os.path.join(self.box.state, f))
        self.box.write('state/restart_window', str(int(time.time()) + 365 * 86400))
        self.box.write('state/restart_count_24h', '3')
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging')), [])
        with open(os.path.join(self.box.state, 'restart_window')) as f:
            self.assertEqual(f.read().split()[:2], [BOOT, '5000'])
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=60000)), [])
        calls = self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=5000 + 86400)
        self.assertIn('systemctl start takserver-messaging', calls)

    def test_the_cooldown_runs_on_seconds_since_boot(self):
        self.box.write('state/last_restart_time', '%s 4500 %d' % (BOOT, time.time() - 86400))
        self.assertEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging')), [])
        self.assertNotEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging', uptime=5400)), [])
        # From an earlier boot: no cooldown (the boot's own grace held).
        self.box.write('state/last_restart_time', 'ffff0000-1111-2222-3333-444455556666 4999 %d' % time.time())
        self.box.write('state/restart_count_24h', '0')
        self.assertNotEqual(restarted(self.box.run(ACTIVE='tak-ignite', FAILED='takserver-messaging')), [])

    def test_a_clock_jumping_forward_does_not_make_two_misses_three_minutes(self):
        self._canary(last='missed', misses=2, since=int(time.time()) - 3600, missed_for=40)
        self.assertEqual(restarted(self.box.run()), [])
        self._canary(last='missed', misses=2, since=int(time.time()) - 3600)     # no missed_for
        self.assertEqual(restarted(self.box.run()), [])
        self.assertEqual(self.box.cstate()['delivery'], 'failing')
        self._canary(last='missed', misses=9, since=int(time.time()), missed_for=200)
        self.assertNotEqual(restarted(self.box.run()), [])

    def test_canary_misses_on_most_members_are_cluster_wide(self):
        self._canary(last='missed', misses=9, missed_for=240)
        for peers in ((page(delivery='failing', canary_misses=5), page(delivery='failing', canary_misses=5)),
                      (page(delivery='failing', canary_misses=2), page(delivery='failing', canary_misses=3))):
            with self.subTest(peers=peers):
                calls = self.box.run(PAGE_1=peers[0], PAGE_2=peers[1])
                s = self.box.cstate()
                self.assertEqual((s['delivery'], s['delivery_ok'], s['delivery_cluster_wide'], s['canary_misses']),
                                 ('failing', True, True, 9))
                self.assertEqual(restarted(calls), [])
        self.assertEqual(self.box.alerted().count('CoT is not delivered on most members'), 1)
        # One of two others is not most; a stale page says nothing: this member's own failure again,
        # once the others have not said so for 3 minutes.
        for _ in range(9):
            calls = self.box.run(PAGE_1=page(delivery='ok', canary_misses=0), PAGE_2='')
            self.assertEqual((self.box.cstate()['delivery_ok'], restarted(calls)), (True, []))
        for peers in ((page(delivery='failing', canary_misses=5), page(delivery='ok', canary_misses=0)),
                      (page(delivery='failing', age=300, stale=True), json.dumps({'delivery': 'failing', 'at': time.time() - 300}))):
            with self.subTest(peers=peers):
                for f in ('last_restart_time',):
                    p = os.path.join(self.box.state, f)
                    os.path.exists(p) and os.unlink(p)
                calls = self.box.run(PAGE_1=peers[0], PAGE_2=peers[1])
                self.assertFalse(self.box.cstate()['delivery_ok'])
                self.assertIn('systemctl start takserver-messaging', restarted(calls))

    def test_one_transient_miss_elsewhere_hides_a_broken_member_for_a_minute_at_most(self):
        self._canary(last='missed', misses=30, missed_for=600)
        once = page(delivery='ok', canary_misses=1)
        for i in range(4):
            calls = self.box.run(PAGE_1=once)
            self.assertEqual(self.box.cstate()['delivery_ok'], i < 3, i)
            self.assertEqual(restarted(calls) != [], i == 3, i)
        # A peer taken out, or warming up, says nothing about the cluster.
        for busy in ({'draining': True, 'draining_for': 30}, {'restarting': True}):
            self.box.run(PAGE_1=page(delivery='failing', canary_misses=9, **busy), PAGE_2=page(delivery='ok', canary_misses=0))
            self.assertFalse(self.box.cstate()['delivery_ok'])

    def test_a_flapping_shared_fault_restarts_none_and_alerts_once(self):
        bad, good = page(delivery='failing', canary_misses=4), page(delivery='ok', canary_misses=0)
        for i in range(24):
            if i % 5 == 4:
                self._canary(last='ok', misses=0)
            else:
                self._canary(last='missed', misses=9, missed_for=600)
            env = {} if i % 4 == 1 else {'PAGE_1': good, 'PAGE_2': good} if i % 4 == 3 else {'PAGE_1': bad, 'PAGE_2': bad}
            calls = self.box.run(**env)
            self.assertEqual((self.box.cstate()['delivery_ok'], restarted(calls)), (True, []), i)
        self.assertEqual(self.box.alerted().count('CoT is not delivered on most members'), 1)

    def test_a_shared_fault_on_three_members_drains_none_and_restarts_none(self):
        """The canary's group taken from the canary user, on every member at once: each member's
        watch, a check at a time, with the others' last pages."""
        boxes = [self.box] + [Box(tempfile.mkdtemp(dir=self.tmp.name)) for _ in range(2)]
        pages = {}
        for rnd, (misses, missed_for) in enumerate(((1, 5), (2, 25), (5, 85), (9, 185), (12, 245))):
            for i, b in enumerate(boxes, 1):
                self._canary(last='missed', misses=misses, missed_for=missed_for, box=b)
                env = {'PAGE_%d' % j: pages[j] for j in pages if j != i}
                calls = b.run(SELF='192.0.2.%d' % i, **env)
                pages[i] = page(**b.cstate())
                self.assertEqual(restarted(calls), [], (rnd, i))
                self.assertTrue(b.cstate()['delivery_ok'], (rnd, i))
        for b in boxes:
            self.assertEqual(b.alerted().count('CoT is not delivered on most members'), 1)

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

    def test_a_member_only_about_to_restart_still_serves(self):
        self.state(restarting=True, claiming=True)
        self.assertTrue(self.mod.run_checks()['healthy'])
        self.state(restarting=True, claiming=False)
        self.assertFalse(self.mod.run_checks()['healthy'])

    def test_cluster_publishes_only_its_own_fields(self):
        self.state(canary_name='takguard-canary-member-3')
        page = self.mod.public_state()
        self.assertNotIn('secret', page)
        self.assertEqual(page['canary_name'], 'takguard-canary-member-3')
        self.assertEqual(page['userfile'], 'abc')

    def test_cluster_publishes_stale_findings_as_stale_only(self):
        self.state(at=time.time() - 7 * 86400, grid_servers=3, canary_name='x')
        self.assertEqual(self.mod.public_state(), {'stale': True, 'at': self.mod.read_state()['at'], 'age': 7 * 86400})
        self.state(at=time.time() - 300, restarting=True, grid_servers=3)
        page = self.mod.public_state()
        self.assertEqual((page['stale'], page['restarting'], 'grid_servers' in page), (True, True, False))
        self.state(at=time.time() - 3000, restarting=True)
        self.assertNotIn('restarting', self.mod.public_state())
        open(self.mod.DRAIN_FLAG, 'w').close()
        self.assertTrue(self.mod.public_state()['draining'])
        os.unlink(self.mod.CLUSTER_STATE)
        self.assertEqual(self.mod.public_state(), {'stale': True, 'draining': True, 'draining_for': 0})
        self.state(at=time.time() - 3)
        page = self.mod.public_state()
        self.assertEqual((page['stale'], page['age'], page['draining'], page['userfile']), (False, 3, True, 'abc'))

    def test_a_state_from_ahead_of_the_clock_is_stale(self):
        self.state(at=time.time() + 3600, quorum_ok=False)
        self.assertTrue(self.mod.run_checks()['healthy'])
        self.assertTrue(self.mod.public_state()['stale'])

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
        self.assertIsInstance(s['missed_for'], int)
        self.assertGreaterEqual(s['missed_for'], 1)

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

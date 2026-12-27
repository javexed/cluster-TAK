"""The shape of the member playbooks where an order or a guard matters and nothing but a lab run
would show it: the console started around the never-ban step, the guard's take-over order, and
the infra-TAK source checks agreeing with each other.

    python3 -m unittest discover -s tests
"""
import os
import re
import unittest

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ANSIBLE = os.path.join(ROOT, 'ansible')


def load(*parts):
    with open(os.path.join(ANSIBLE, *parts)) as fh:
        return yaml.safe_load(fh)


def names(tasks):
    return [t.get('name', '') for t in tasks]


def index(tasks, name):
    return names(tasks).index(name)


class ConsoleAroundTheNeverBanList(unittest.TestCase):
    """A member's console is stopped (tasks/member_console.yml): the fail2ban step starts it."""

    def setUp(self):
        tasks = load('roles', 'tak_cluster', 'tasks', 'never_ban.yml')
        self.block = next(t for t in tasks if 'block' in t and any(
            'trusted-cidrs' in str(b.get('ansible.builtin.uri', {}).get('url', '')) for b in t['block']))

    def test_the_console_starts_first_and_stops_whatever_happens(self):
        first, last = self.block['block'][0], self.block['always'][-1]
        self.assertTrue(first['ansible.builtin.include_tasks'].endswith('tasks/member_console.yml'))
        self.assertEqual(first['vars'], {'member_console': 'on'})
        self.assertTrue(last['ansible.builtin.include_tasks'].endswith('tasks/member_console.yml'))
        self.assertEqual(last['vars'], {'member_console': 'off'})

    def test_only_where_the_console_is_meant_to_be_off_and_is_stopped(self):
        cond = self.block['vars']['_fw_console_start']
        for part in ('cluster_mode', 'infratak_member_console', '_fw_console.rc'):
            self.assertIn(part, cond)
        self.assertEqual(self.block['block'][0]['when'], '_fw_console_start | bool')
        self.assertEqual(self.block['always'][-1]['when'], '_fw_console_start | bool')

    def test_only_when_an_address_is_missing_and_a_member_at_a_time(self):
        tasks = load('roles', 'tak_cluster', 'tasks', 'firewall.yml')
        add = next(t for t in tasks if t.get('ansible.builtin.include_tasks') == 'never_ban.yml')
        self.assertEqual(add['loop'], '{{ ansible_play_hosts }}')
        self.assertIn('_fw_turn == inventory_hostname', add['when'])
        self.assertIn('tak_cluster_never_ban_missing | length > 0', add['when'])
        self.assertFalse(any('trusted-cidrs' in str(t) for t in tasks))


class GuardInstall(unittest.TestCase):
    def test_the_drop_in_folders_exist_before_the_drop_ins(self):
        tasks = load('roles', 'tak_cluster_guard', 'tasks', 'main.yml')
        folders = tasks[index(tasks, 'Its folders')]
        made = [i['path'] for i in folders['loop']]
        for t in tasks[index(tasks, 'Its folders'):]:
            dest = t.get('ansible.builtin.copy', {}).get('dest', '')
            if '.d/' in dest:
                self.assertIn(os.path.dirname(dest), made)

    def test_no_copy_from_a_cluster_json_that_is_not_there(self):
        tasks = load('roles', 'tak_cluster_guard', 'tasks', 'main.yml')
        copy = tasks[index(tasks, "Taken over from Guard Dog's folder, where an older cluster-TAK wrote it")]
        self.assertIn('tcg_conf_old.stat.exists', copy['when'])
        self.assertLess(index(tasks, "Guard Dog's copy of it"), tasks.index(copy))

    def test_the_old_way_is_found_where_the_console_lives(self):
        tasks = load('roles', 'tak_cluster_guard', 'tasks', 'detect.yml')
        stat = next(t for t in tasks if 'ansible.builtin.stat' in t)
        self.assertTrue(stat['ansible.builtin.stat']['path'].startswith('{{ infratak_console_dir }}/'))


class GuardTakeover(unittest.TestCase):
    def setUp(self):
        self.tasks = load('roles', 'tak_cluster_guard', 'tasks', 'takeover.yml')

    def test_the_new_start_is_enabled_before_the_old_way_goes(self):
        enable = index(self.tasks, "The guard's start, at boot")
        self.assertEqual(self.tasks[enable]['ansible.builtin.systemd_service'],
                         {'name': 'tak-cluster-guard-start.service', 'enabled': True})
        # At once: two starts enabled at a boot can start a component twice.
        self.assertEqual(enable + 1, index(self.tasks, 'The old Guard Dog cluster units stop'))
        self.assertLess(index(self.tasks, 'The watch'), index(self.tasks, 'Their files go'))

    def test_a_member_left_stopped_is_not_started(self):
        start = self.tasks[index(self.tasks, "The guard's start, for a member that runs")]
        self.assertEqual(start['ansible.builtin.systemd_service']['state'], 'started')
        self.assertIn('tcg_tak_runs.rc == 0', start['when'])
        self.assertLess(index(self.tasks, "Does this member's TAK run"), self.tasks.index(start))


class InfraTakSource(unittest.TestCase):
    """configure.sh, roles/infratak and infratak-upgrade.yml ask the same of an infra-TAK."""

    def _loop(self, tasks, name):
        return next(t for t in tasks if t.get('name') == name)['loop']

    def test_every_check_wants_the_marker_and_none_the_fork_s_files(self):
        role = self._loop(load('roles', 'infratak', 'tasks', 'main.yml'), "Look for infra-TAK's cluster support")
        up = load('tasks', 'infratak_upgrade_host.yml')
        block = next(t for t in up if 'block' in t and 'The new build has what this cluster needs' in names(t['block']))
        upgrade = self._loop(block['block'], 'The new build has what this cluster needs')
        for loop in (role, upgrade):
            self.assertIn("['marker']", loop)
            self.assertIn('cluster_ops_site | default(true)', loop)
            self.assertNotIn('tak-cluster-watch.sh', loop)
        with open(os.path.join(ROOT, 'iac', 'lib', 'ask.sh')) as fh:
            ask = fh.read()
        self.assertIn('grep -q gd_tak_managed_externally', ask)

    def test_the_docs_offer_the_branch_configure_offers(self):
        with open(os.path.join(ROOT, 'iac', 'lib', 'ask.sh')) as fh:
            ref = re.search(r'^INFRATAK_CLUSTER_REF_DEFAULT="([^"]+)"', fh.read(), re.M).group(1)
        for doc in ('README.md', os.path.join('iac', 'proxmox', 'README.md')):
            with open(os.path.join(ROOT, doc)) as fh:
                self.assertIn(ref, fh.read(), doc)


class VerifyWaitsForTheCanary(unittest.TestCase):
    def test_the_watch_s_verdict_is_read_again_for_a_while(self):
        plays = load('verify.cluster.yml')
        tasks = [t for p in plays for t in p.get('tasks', [])]
        read = next(t for t in tasks if t.get('name') == 'Cluster guard - read what its watch found')
        self.assertIn('delivery', read['until'])
        self.assertGreaterEqual(read['retries'] * read['delay'], 120)


if __name__ == '__main__':
    unittest.main()

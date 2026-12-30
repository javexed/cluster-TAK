"""A shell line that starts with &&, || or | is a syntax error, unless the line before it ends
with a backslash. A YAML folded scalar (>-) keeps the line break before a more-indented line,
so an indented continuation of a long command becomes exactly that: the shell exits 2, and a
check that reads its rc as "no" quietly says no (site.yml's "members already in the cluster",
2026-12-23)."""
import glob
import os
import re
import unittest

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KEYS = {'ansible.builtin.shell', 'shell', 'cmd'}
LEAD = re.compile(r'\s*(&&|\|\||\|(?!\|))')


class _Loader(yaml.SafeLoader):
    pass


_Loader.add_multi_constructor('!', lambda loader, suffix, node: None)


def _commands(obj):
    if isinstance(obj, dict):
        for key, value in obj.items():
            if key in KEYS and isinstance(value, str):
                yield value
            yield from _commands(value)
    elif isinstance(obj, list):
        for item in obj:
            yield from _commands(item)


class FoldedShell(unittest.TestCase):
    def test_no_shell_line_starts_with_an_operator(self):
        bad = []
        for path in sorted(glob.glob(os.path.join(ROOT, 'ansible', '**', '*.yml'), recursive=True)):
            with open(path) as fh:
                try:
                    data = yaml.load(fh, Loader=_Loader)
                except yaml.YAMLError:
                    continue
            for cmd in _commands(data):
                lines = cmd.split('\n')
                for prev, line in zip(lines, lines[1:]):
                    if LEAD.match(line) and not prev.rstrip().endswith('\\'):
                        bad.append(f'{os.path.relpath(path, ROOT)}: {line.strip()[:70]}')
        self.assertFalse(bad, 'shell lines starting with an operator:\n' + '\n'.join(bad))


if __name__ == '__main__':
    unittest.main()

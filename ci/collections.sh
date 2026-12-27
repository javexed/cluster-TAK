#!/usr/bin/env bash
# The Ansible collections of ansible/requirements.yml, for CI: from Ansible Galaxy, or, while it is
# down, each one's newest release from its own GitHub repository (they have no dependencies).
set -euo pipefail
cd "$(dirname "$0")/.."
for i in 1 2 3; do
  ansible-galaxy collection install -r ansible/requirements.yml > /dev/null && exit 0
  sleep 10
done
echo "Ansible Galaxy does not answer: the collections from GitHub"
sed -nE 's/^ *- name: ([a-z_]+\.[a-z_]+).*/\1/p' ansible/requirements.yml | while read -r c; do
  repo="https://github.com/ansible-collections/$c.git"
  tag=$(git ls-remote --tags --refs "$repo" | sed 's#.*/tags/##' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
  ansible-galaxy collection install --no-deps "git+$repo,$tag" < /dev/null
done

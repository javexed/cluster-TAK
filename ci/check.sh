#!/usr/bin/env bash
# The checks that need no lab: CI runs them on every push (each forge's workflows/ci.yml),
# and they run the same way on your computer:
#
#   ci/check.sh            all of them (needs python3, ansible-core, shellcheck, tofu, bicep)
#   ci/check.sh unit ansible shell tofu bicep leak     some of them
#
# The lab tests (Proxmox, one at a time) are not here: they need the VMs.
set -uo pipefail
cd "$(dirname "$0")/.."
want=("$@"); (( ${#want[@]} )) || want=(unit ansible shell tofu bicep leak)
failed=()
step() { printf '\n== %s\n' "$1"; }
run() {  # run <name> <command...>
  if "${@:2}"; then printf '   ok   %s\n' "$1"; else printf '   FAIL %s\n' "$1"; failed+=("$1"); fi
}

for w in "${want[@]}"; do
  case "$w" in
    unit)
      step "unit tests (tests/)"
      run "python3 -m unittest" python3 -m unittest discover -s tests
      ;;
    ansible)
      step "every playbook parses (ansible-playbook --syntax-check)"
      for p in ansible/*.yml; do
        [[ "$(basename "$p")" == requirements.yml ]] && continue
        # member: cluster-member-remove.yml's hosts: names the member it removes.
        run "$p" bash -c 'cd ansible && ANSIBLE_LOCALHOST_WARNING=false ansible-playbook --syntax-check \
          -i ../ci/inventory.yml -e member=ci-tak-2 "$(basename "$1")" >/dev/null 2>"$2" || { cat "$2"; false; }' _ "$p" "$(mktemp)"
      done
      ;;
    shell)
      step "shell scripts (bash -n, shellcheck)"
      # Outside a git checkout (a copy), every .sh but .git's.
      mapfile -t scripts < <(git ls-files '*.sh' 2>/dev/null || find . -name '*.sh' -not -path './.git/*' | sort)
      for s in "${scripts[@]}"; do
        run "bash -n $s" bash -n "$s"
      done
      run "shellcheck -S error" shellcheck -S error "${scripts[@]}"
      ;;
    tofu)
      step "OpenTofu (iac/proxmox)"
      run "tofu fmt -check" tofu -chdir=iac/proxmox fmt -check
      run "tofu validate" bash -c 'tofu -chdir=iac/proxmox init -backend=false -input=false >/dev/null && tofu -chdir=iac/proxmox validate'
      ;;
    bicep)
      step "Bicep (iac/azure)"
      run "bicep build" bash -c 'out=$(mktemp -d) && bicep build iac/azure/main.bicep --outdir "$out"'
      ;;
    leak)
      # The generic tier (secrets, private addresses) on what git tracks. The commits a push adds,
      # and the private list of names, are the hooks' and GitHub's leak gate (scripts/leak-scan.sh).
      step "leak gate (scripts/leak-scan.sh)"
      run "the gate's own test" bash scripts/leak-scan.sh --selftest
      run "the tree" bash scripts/leak-scan.sh --tree .
      ;;
    *) echo "no check called $w"; failed+=("$w") ;;
  esac
done

echo
if (( ${#failed[@]} )); then echo "${#failed[@]} failed: ${failed[*]}"; exit 1; fi
echo "all passed"

#!/usr/bin/env bash
# Run the Ansible stages against what configure.sh deployed.
#
#   ./provision.sh                 # ask which stage, suggesting the next one
#   ./provision.sh preflight       # stage 1: checks only, safe to repeat
#   ./provision.sh infratak        # stage 2: install infra-TAK
#   ./provision.sh takserver       # stage 3: TAK Server against the managed database
#   ./provision.sh guarddog        # stage 4: Guard Dog
#   ./provision.sh all             # site.yml end to end
#
# A cluster (cluster_mode) has more stages: lab_dns, cluster (the members joined, the load
# balancers, cluster operations on the management VM) and monitoring. `all` builds it whole.
#   ./provision.sh secrets         # create or edit the vault file
#
#   --on-host     run Ansible ON the TAK host (the default when there is none here)
#   --from-here   run Ansible here, over SSH (the default when ansible-playbook exists)
#
# Unattended: export ANSIBLE_VAULT_PASSWORD_FILE=<file> and name the stage; no prompt.
#
# Every run regenerates the inventory from the deployment outputs first, so a host that
# came back from a deallocate with a new address is picked up rather than missed.
#
# WHERE ANSIBLE RUNS. Ansible cannot be a controller on Windows. From Git Bash this
# copies ansible/ to ~/tak-provision on the TAK host and runs it there against itself;
# from WSL, Linux or macOS it runs here. The vault file lives wherever Ansible runs and
# is never copied between the two - a secret should exist in one place.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export REPO_ROOT
# shellcheck source=iac/lib/ask.sh
source "$REPO_ROOT/iac/lib/ask.sh"
ask_trap_int

ANS_DIR="$REPO_ROOT/ansible"
SITE="$ANS_DIR/inventory/group_vars/all/90-site.yml"
VAULT_REL="inventory/group_vars/all/99-vault.yml"
STATE="$ANS_DIR/.provision.answers"
REMOTE_DIR="tak-provision"

STAGE=""
WHERE=""
for arg in "$@"; do
  case "$arg" in
    preflight|database|infratak|takserver|guarddog|lab_dns|cluster|monitoring|all|secrets) STAGE="$arg" ;;
    --on-host)   WHERE="host" ;;
    --from-here) WHERE="here" ;;
    -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) bad "Unknown argument: $arg"; exit 2 ;;
  esac
done

# shellcheck source=/dev/null
[[ -f "$STATE" ]] && source "$STATE"
DNS_READY="${DNS_READY:-}"
LAST_DONE="${LAST_DONE:-}"

# --- platform and site values ---------------------------------------------------

[[ -f "$SITE" ]] || { bad "No ansible/inventory/group_vars/all/90-site.yml. Run ./configure.sh first."; exit 1; }
PLATFORM="$(sed -n 's/^platform:[[:space:]]*\([a-z]*\).*/\1/p' "$SITE")"
[[ -n "$PLATFORM" ]] || { bad "90-site.yml sets no platform. Run ./configure.sh first."; exit 1; }

# --- where Ansible runs -----------------------------------------------------------

if [[ -z "$WHERE" ]]; then
  if command -v ansible-playbook >/dev/null 2>&1; then WHERE="here"; else WHERE="host"; fi
fi
CLUSTER="$(sed -nE 's/^cluster_mode:[[:space:]]*(true|false).*/\1/p' "$SITE")"
if [[ "$WHERE" == "host" && "$CLUSTER" == true ]]; then
  bad "--on-host is for a single host: a cluster's Ansible configures many VMs."
  note "Run this from WSL, Linux or macOS, with ansible-core installed."
  exit 1
fi
if [[ "$WHERE" == "host" && "$PLATFORM" == "proxmox" ]]; then
  bad "--on-host is Azure only: the Proxmox build has a database VM to configure too."
  note "Run this from WSL, Linux or macOS, with ansible-core installed."
  exit 1
fi

# --- inventory --------------------------------------------------------------------

say "1. Inventory from the deployment outputs"
GEN_ARGS=("$PLATFORM")
if [[ "$PLATFORM" == "azure" ]]; then
  note "The database and the certificate share are private endpoints. Until their names"
  note "resolve through DNS, preflight pins them in /etc/hosts on the TAK host."
  ask_yn DNS_READY "Do the private endpoint names resolve through DNS yet?" "${DNS_READY:-no}"
  [[ "$DNS_READY" == "no" ]] && GEN_ARGS+=(--pin)
fi
[[ "$WHERE" == "host" ]] && GEN_ARGS+=(--local)

if command -v az >/dev/null 2>&1 || command -v tofu >/dev/null 2>&1 || command -v terraform >/dev/null 2>&1; then
  # The generator ends with scp instructions for doing this by hand; this script does it.
  GEN_OUT="$("$ANS_DIR/inventory-from-outputs.sh" "${GEN_ARGS[@]}")"
  printf '%s\n' "$GEN_OUT" | sed '/Copy both/,$d'
elif [[ -f "$ANS_DIR/inventory/hosts.yml" ]]; then
  warn "Neither az nor tofu is installed here, so the inventory was NOT regenerated."
  warn "Using the existing inventory/hosts.yml - stale if the host address has changed."
else
  bad "No inventory, and neither az nor tofu here to build one from."; exit 1
fi
[[ -f "$ANS_DIR/inventory/hosts.yml" ]] || { bad "inventory/hosts.yml was not written."; exit 1; }

# The inventory is what Ansible will touch, so read the targets back out of it rather than
# trusting what we think we asked for.
ADMIN="$(sed -n 's/^ *ansible_user: *//p' "$ANS_DIR/inventory/hosts.yml" | head -1)"
mapfile -t TARGETS < <(sed -n 's/^ *overlay_self_ip: *//p' "$ANS_DIR/inventory/hosts.yml")
(( ${#TARGETS[@]} > 0 )) || { bad "No hosts in inventory/hosts.yml."; exit 1; }
# Every other host Ansible connects to needs its key accepted too - on Proxmox that is the
# database VM, which has an ansible_host but no overlay_self_ip. TARGETS[0] stays the TAK
# primary.
while read -r h; do
  [[ -n "$h" && " ${TARGETS[*]} " != *" $h "* ]] && TARGETS+=("$h")
done < <(sed -n 's/^ *ansible_host: *//p' "$ANS_DIR/inventory/hosts.yml")

# A --local inventory run from here would configure THIS machine. Refuse it outright.
if [[ "$WHERE" == "here" ]] && grep -q 'ansible_connection: local' "$ANS_DIR/inventory/hosts.yml"; then
  bad "inventory/hosts.yml targets this machine (ansible_connection: local), and Ansible"
  bad "is about to run here. That would configure your workstation, not the TAK host."
  note "Regenerate it: ./ansible/inventory-from-outputs.sh $PLATFORM$([[ "$DNS_READY" == "no" ]] && echo ' --pin')"
  exit 1
fi

say "2. Reaching the hosts"
# accept-new: trust a host key the first time it is seen, refuse a CHANGED one. Without
# this the first Ansible run dies on an unknown host key with host_key_checking on.
SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
for ip in "${TARGETS[@]}"; do
  # -n: ssh reads stdin otherwise, and swallows answers piped in for the vault's questions.
  if ssh -n "${SSH_OPTS[@]}" -o BatchMode=yes "$ADMIN@$ip" true 2>/dev/null; then
    good "$ADMIN@$ip"
  else
    bad "Cannot SSH to $ADMIN@$ip without a prompt."
    note "Check the key: ssh $ADMIN@$ip"
    note "From WSL the key must be in WSL's ~/.ssh with mode 600, not under /mnt/c."
    exit 1
  fi
done
TARGET="${TARGETS[0]}"

# --- stage ------------------------------------------------------------------------

STAGES=(preflight infratak takserver guarddog)
[[ "$PLATFORM" == "proxmox" ]] && STAGES=(database "${STAGES[@]}")
# local_database: PostgreSQL on the TAK host, built after preflight has checked the box.
if grep -qE '^local_database:[[:space:]]*(true|yes)' "$SITE"; then
  STAGES=(preflight database infratak takserver guarddog)
fi
# A cluster: TAK on every member first, then the members joined into one; Guard Dog after
# that, since it watches the cluster.
if [[ "$CLUSTER" == true ]]; then
  STAGES=(preflight infratak takserver lab_dns cluster guarddog monitoring)
  [[ "$PLATFORM" == "proxmox" ]] && STAGES=(database "${STAGES[@]}")
fi
stage_label() {
  case "$1" in
    database)  echo "database  - PostgreSQL on the database VM, or on the TAK host with local_database" ;;
    preflight) echo "preflight - check what the infrastructure left behind (safe to repeat)" ;;
    infratak)  echo "infratak  - install infra-TAK and its console" ;;
    takserver) echo "takserver - TAK Server against the database, then verify the schema" ;;
    guarddog)  echo "guarddog  - monitoring and alerting" ;;
    lab_dns)   echo "lab_dns   - the management VM answers for the private names (lab_dns)" ;;
    cluster)   echo "cluster   - join the members, the load balancers, cluster operations" ;;
    monitoring) echo "monitoring - Nuthatch, and Grafana with every VM's collector" ;;
    all)       echo "all       - every stage in order" ;;
    secrets)   echo "secrets   - create or edit the vault file" ;;
  esac
}
if [[ -z "$STAGE" ]]; then
  say "3. Which stage?"
  NEXT="${STAGES[0]}"
  for i in "${!STAGES[@]}"; do
    if [[ "${STAGES[$i]}" == "$LAST_DONE" ]] && (( i + 1 < ${#STAGES[@]} )); then
      NEXT="${STAGES[$((i+1))]}"
    fi
  done
  [[ -n "$LAST_DONE" ]] && note "Last stage that succeeded: $LAST_DONE."
  OPTS=()
  for s in "${STAGES[@]}" all secrets; do OPTS+=("$(stage_label "$s")"); done
  STAGE_CHOICE="$(stage_label "$NEXT")"
  ask_choice STAGE_CHOICE "Run:" "${OPTS[@]}"
  STAGE="${STAGE_CHOICE%% *}"
fi

# --- running it -------------------------------------------------------------------

# Under /mnt/c every directory looks world-writable, and Ansible then IGNORES the
# ansible.cfg in the current directory - inventory, roles path and all - with one easily
# missed warning. ANSIBLE_CONFIG is honoured regardless.
remote() { ssh -t "${SSH_OPTS[@]}" "$ADMIN@$TARGET" "$@"; }

# 0: an encrypted vault - whole-file, or per-value !vault blocks. 1: none. 2: a file in
# the clear that holds more than the example. An unencrypted copy of the example is what
# an interrupted first run used to leave behind; it holds nothing, so it is removed and
# counts as none.
VAULT_CHECK="f=$VAULT_REL; [ -f \"\$f\" ] || exit 1; \
  head -1 \"\$f\" | grep -q '^\\\$ANSIBLE_VAULT' && exit 0; grep -q '!vault' \"\$f\" && exit 0; \
  if cmp -s \"\$f\" \"\$f.example\"; then rm -f \"\$f\"; exit 1; fi; exit 2"
have_vault() {
  local rc=0
  vault_probe || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) bad "$VAULT_REL exists and is NOT encrypted, and it is not just the example."
       note "Encrypt it where Ansible runs: ansible-vault encrypt $VAULT_REL"
       note "or, if nothing in it matters, delete it and run ./provision.sh secrets."
       exit 1 ;;
  esac
}

if [[ "$WHERE" == "host" ]]; then
  say "Copying ansible/ to $ADMIN@$TARGET:~/$REMOTE_DIR"
  # Not the vault, not this machine's answers, not a backup of a hand-written inventory.
  tar -C "$REPO_ROOT" -czf - \
    --exclude="ansible/$VAULT_REL" --exclude='ansible/.provision.answers' \
    --exclude='ansible/inventory/hosts.yml.bak' ansible \
    | ssh "${SSH_OPTS[@]}" "$ADMIN@$TARGET" "mkdir -p ~/$REMOTE_DIR && tar -xzf - -C ~/$REMOTE_DIR"
  good "Copied."
  # Ubuntu's ansible-core carries no collections; requirements.yml names the three used.
  remote "command -v ansible-playbook >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq ansible-core; } \
    && cd ~/$REMOTE_DIR/ansible && ANSIBLE_CONFIG=\$PWD/ansible.cfg ansible-galaxy collection install -r requirements.yml >/dev/null"
  run_ansible() { remote "cd ~/$REMOTE_DIR/ansible && ANSIBLE_CONFIG=\$PWD/ansible.cfg $*"; }
  vault_probe() { ssh "${SSH_OPTS[@]}" "$ADMIN@$TARGET" "cd ~/$REMOTE_DIR/ansible && $VAULT_CHECK"; }
else
  (cd "$ANS_DIR" && ANSIBLE_CONFIG="$ANS_DIR/ansible.cfg" ansible-galaxy collection install -r requirements.yml >/dev/null)
  run_ansible() { (cd "$ANS_DIR" && ANSIBLE_CONFIG="$ANS_DIR/ansible.cfg" bash -c "$*"); }
  vault_probe() { (cd "$ANS_DIR" && bash -c "$VAULT_CHECK"); }
fi

if [[ "$STAGE" == "secrets" ]]; then
  if have_vault; then
    run_ansible "ansible-vault edit $VAULT_REL"
  else
    # The admin login is not a secret, and configure.sh recorded it: offer it as the default.
    PG_ADMIN=""
    if [[ -f "$REPO_ROOT/iac/azure/.configure.answers" ]]; then
      PG_ADMIN="$(sed -n "s/^PG_ADMIN='\(.*\)'$/\1/p" "$REPO_ROOT/iac/azure/.configure.answers")"
    fi
    say "Creating $VAULT_REL"
    run_ansible "./vault-init.sh '${PG_ADMIN//\'/}'"
  fi
  good "Vault saved."
  exit 0
fi

ARGS="ansible-playbook site.yml"
[[ "$STAGE" != "all" ]] && ARGS+=" --tags $STAGE"
if have_vault; then
  # Unattended: Ansible reads ANSIBLE_VAULT_PASSWORD_FILE on its own, and adding
  # --ask-vault-pass on top would still prompt. Only here - on --on-host the file
  # would have to exist on the TAK host, and a secret should live in one place.
  if [[ "$WHERE" == "here" && -n "${ANSIBLE_VAULT_PASSWORD_FILE:-}" ]]; then
    [[ -r "$ANSIBLE_VAULT_PASSWORD_FILE" ]] || { bad "ANSIBLE_VAULT_PASSWORD_FILE is set but unreadable: $ANSIBLE_VAULT_PASSWORD_FILE"; exit 1; }
    note "Vault password from ANSIBLE_VAULT_PASSWORD_FILE."
  else
    ARGS+=" --ask-vault-pass"
  fi
elif [[ "$STAGE" != "preflight" ]]; then
  bad "Stage '$STAGE' needs the vault file - console and database passwords - and there is none."
  note "Create it first: ./provision.sh secrets"
  exit 1
fi

say "Running: $ARGS"
if run_ansible "$ARGS"; then
  [[ "$STAGE" != "all" ]] && LAST_DONE="$STAGE"
  [[ "$STAGE" == "all" ]] && LAST_DONE="${STAGES[-1]}"
  printf "# Answers from the last ./provision.sh run. Delete to start clean.\nDNS_READY='%s'\nLAST_DONE='%s'\n" \
    "$DNS_READY" "$LAST_DONE" > "$STATE"
  good "Stage '$STAGE' succeeded."
  # An if, not `[[ ]] && note`: as the last command run, a false test would become the
  # script's exit status and report a successful `all` run as a failure.
  if [[ "$STAGE" != "all" ]]; then note "Next: ./provision.sh"; fi
  # The names a cluster's pages use, private ones especially, and the console's own CA on
  # the computer you browse from. Not run from here: it changes this computer, with sudo.
  if [[ "$STAGE" == "all" && "$CLUSTER" == true ]] && grep -qE '^web_cert_mode:[[:space:]]*(internal|custom)' "$SITE"; then
    note "Then, for this computer's browser: cd ansible && ansible-playbook workstation.yml --ask-vault-pass -K"
    note "  (the cluster's names in /etc/hosts and the console's CA; ansible/README.md)"
  fi
  exit 0
else
  printf "# Answers from the last ./provision.sh run. Delete to start clean.\nDNS_READY='%s'\nLAST_DONE='%s'\n" \
    "$DNS_READY" "$LAST_DONE" > "$STATE"
  bad "Stage '$STAGE' failed. Nothing after it was run."
  exit 1
fi

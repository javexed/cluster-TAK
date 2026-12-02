#!/usr/bin/env bash
# Interactive variable builder for the Proxmox build.
#
#   ./configure.sh            # ask, write terraform.tfvars
#   ./configure.sh --plan     # ...then run tofu plan
#
# Normally reached through the repository's top-level ./configure.sh, which asks which
# platform first. Running it directly is fine too.
#
# The API token is never asked for here and never written to a file. Export it:
#   export TF_VAR_pve_api_token='user@realm!tokenid=uuid'
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/ask.sh
source "$HERE/../lib/ask.sh"
ask_trap_int    # Ctrl-C leaves one clean line, not a half-drawn prompt
# Work in this directory whatever the caller's: terraform.tfvars, the answers file and
# --plan all belong here, not in the repo root (where they are not gitignored).
cd -- "$HERE"

OUT="terraform.tfvars"
RUN_PLAN="no"
for arg in "$@"; do
  case "$arg" in
    --plan) RUN_PLAN="yes" ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

STATE=".configure.answers"
# shellcheck source=/dev/null
[[ -f "$STATE" ]] && source "$STATE"

TOFU=""
for c in tofu terraform; do command -v "$c" >/dev/null 2>&1 && { TOFU="$c"; break; }; done

say "TAK on Proxmox - variable builder"
if [[ -n "$TOFU" ]]; then good "Found $TOFU."; else warn "Neither tofu nor terraform is on PATH."; fi

server_ip_help() {
  note "infra-TAK puts this address in the TAK connection links and profiles, the console"
  note "certificate and TAK Server's own certificate. Upstream picks it on every console"
  note "start: cloud metadata, then api.ipify.org / ifconfig.me, then the host's own address."
  echo
  note "upstream  - leave detection alone. Behind NAT with open internet egress (the usual"
  note "            on-prem case) that is your site's WAN address. Right when clients reach"
  note "            TAK through a port forward on that address."
  note "this host - point those two lookup services at 127.0.0.1 in /etc/hosts on the TAK"
  note "            host, so detection falls through to its LAN address ($TAK_IP). Right when"
  note "            clients reach TAK on the LAN or over a VPN. infra-TAK itself is unchanged."
  echo
  note "Not sure? If no port forward points at this host, choose 'this host'."
}

say "1. Proxmox"
ask PVE_ENDPOINT "API endpoint" "${PVE_ENDPOINT:-https://pve01.example.com:8006/}"
ask PVE_NODE     "Node name the VMs go on" "${PVE_NODE:-}"
ask_yn PVE_INSECURE "Is the node still using a self-signed certificate?" "${PVE_INSECURE:-no}"
ask NAME_PREFIX "Name prefix for the VMs (<prefix>-host-1, <prefix>-pg-1)" "${NAME_PREFIX:-org-dev-tak}"
ask TAK_VMID "VM ID for the TAK host (blank: Proxmox picks)" "${TAK_VMID:-}"
while [[ -n "$TAK_VMID" && ! "$TAK_VMID" =~ ^[0-9]+$ ]]; do note "A number, or blank."; ask TAK_VMID "VM ID for the TAK host (blank: Proxmox picks)" ""; done
ask PG_VMID  "VM ID for the PostgreSQL VM (blank: Proxmox picks)" "${PG_VMID:-}"
while [[ -n "$PG_VMID" && ! "$PG_VMID" =~ ^[0-9]+$ ]]; do note "A number, or blank."; ask PG_VMID "VM ID for the PostgreSQL VM (blank: Proxmox picks)" ""; done
note "Leave the IDs blank unless apply times out choosing one: on a cluster with gaps in"
note "its IDs, the provider can keep proposing an ID another node already uses."
UBU_JAMMY="22.04 LTS (jammy)"
UBU_NOBLE="24.04 LTS (noble)"
[[ "${UBUNTU:-jammy}" == noble ]] && UBUNTU_CHOICE="$UBU_NOBLE" || UBUNTU_CHOICE="$UBU_JAMMY"
ask_choice UBUNTU_CHOICE "Ubuntu release for both VMs" "$UBU_JAMMY" "$UBU_NOBLE"
[[ "$UBUNTU_CHOICE" == "$UBU_NOBLE" ]] && UBUNTU=noble || UBUNTU=jammy
OS_UBUNTU="Ubuntu, as the database VM"
OS_ALMA9="AlmaLinux 9"
[[ "${TAK_OS:-ubuntu}" == almalinux9 ]] && TAK_OS_CHOICE="$OS_ALMA9" || TAK_OS_CHOICE="$OS_UBUNTU"
ask_choice TAK_OS_CHOICE "OS for the TAK host" "$OS_UBUNTU" "$OS_ALMA9"
[[ "$TAK_OS_CHOICE" == "$OS_ALMA9" ]] && TAK_OS=almalinux9 || TAK_OS=ubuntu
[[ "$TAK_OS" == almalinux9 ]] && note "AlmaLinux 9 needs the TAK Server .rpm in ansible/files/, not the .deb."
ask DATASTORE "Datastore for VM disks" "${DATASTORE:-local-lvm}"
ask SNIPPETS  "Datastore for cloud-init snippets" "${SNIPPETS:-local}"
note "That datastore MUST have the Snippets content type enabled:"
note "Datacenter -> Storage -> edit -> Content -> Snippets. The default 'local' does not,"
note "and the failure when it is missing is obscure."

say "2. Network"
ask BRIDGE  "Bridge" "${BRIDGE:-vmbr0}"
ask VLAN    "VLAN tag (blank for untagged)" "${VLAN:-}"
ask TAK_IP  "Address for the TAK host" "${TAK_IP:-}"
while ! valid_ip "$TAK_IP"; do note "Not an IPv4 address."; ask TAK_IP "Address for the TAK host" ""; done
ask PG_IP   "Address for the PostgreSQL VM" "${PG_IP:-}"
while ! valid_ip "$PG_IP"; do note "Not an IPv4 address."; ask PG_IP "Address for the PostgreSQL VM" ""; done
ask GATEWAY "Default gateway" "${GATEWAY:-}"
while ! valid_ip "$GATEWAY"; do note "Not an IPv4 address."; ask GATEWAY "Default gateway" ""; done
ask NETMASK "Prefix length" "${NETMASK:-24}"
ask DNS1    "First resolver" "${DNS1:-}"
ask DNS2    "Second resolver (blank for none)" "${DNS2:-}"
ask SEARCH  "Search domain" "${SEARCH:-example.com}"

SIP_UPSTREAM="upstream - whatever infra-TAK detects (its default)"
SIP_LOCAL="this host - its LAN address, $TAK_IP"
[[ "${SERVER_IP_MODE:-upstream}" == local ]] && SERVER_IP_CHOICE="$SIP_LOCAL" || SERVER_IP_CHOICE="$SIP_UPSTREAM"
ask_explained SERVER_IP_CHOICE "Which address should infra-TAK advertise to TAK clients?" server_ip_help \
  "$SIP_UPSTREAM" "$SIP_LOCAL"
[[ "$SERVER_IP_CHOICE" == "$SIP_LOCAL" ]] && SERVER_IP_MODE=local || SERVER_IP_MODE=upstream

db_mode_help() {
  note "external database - this repo installs PostgreSQL 18 + PostGIS on the database VM"
  note "                    and infra-TAK connects to it (the console's 'External database')."
  note "                    Needs the full takserver .deb."
  note "two server        - the database VM is left bare and infra-TAK installs tak.gov's"
  note "                    takserver-database package on it over SSH (the console's 'Two"
  note "                    server'). The console then owns that database: TLS, firewall,"
  note "                    health agent, and the 5.8 PostgreSQL upgrade. Needs the"
  note "                    takserver-core and takserver-database .debs instead of the full one."
}
DBM_EXT="external database - this repo builds PostgreSQL"
DBM_TWO="two server - infra-TAK installs takserver-database"
[[ "${DB_MODE:-external_db}" == two_server ]] && DB_MODE_CHOICE="$DBM_TWO" || DB_MODE_CHOICE="$DBM_EXT"
ask_explained DB_MODE_CHOICE "How should the TAK database be installed on the database VM?" db_mode_help \
  "$DBM_EXT" "$DBM_TWO"
[[ "$DB_MODE_CHOICE" == "$DBM_TWO" ]] && DB_MODE=two_server || DB_MODE=external_db

say "3. Access"
ask ADMIN_USER "Admin username on both VMs" "${ADMIN_USER:-takadmin}"
ask SSH_KEY_FILE "Path to the admin SSH public key" "${SSH_KEY_FILE:-$HOME/.ssh/id_ed25519.pub}"
while [[ ! -f "$SSH_KEY_FILE" ]]; do
  bad "No such file: $SSH_KEY_FILE"
  ask SSH_KEY_FILE "Path to the admin SSH public key" ""
done
SSH_KEY="$(tr -d '\n' < "$SSH_KEY_FILE")"
case "$SSH_KEY" in
  ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*) good "Key looks well-formed." ;;
  *) bad "That does not look like an SSH public key - did you point at the private key?"; exit 1 ;;
esac

say "4. Sizing"
ask TAK_CORES  "TAK host cores" "${TAK_CORES:-8}"
ask TAK_MEM    "TAK host memory (MB)" "${TAK_MEM:-32768}"
ask TAK_DATA   "TAK host data disk (GB, mounted at /var/lib/docker)" "${TAK_DATA:-512}"
ask PG_CORES   "Database cores" "${PG_CORES:-4}"
ask PG_MEM     "Database memory (MB)" "${PG_MEM:-16384}"
while [[ "$DB_MODE" == two_server && "$PG_MEM" =~ ^[0-9]+$ ]] && (( PG_MEM < 4096 )); do
  note "Two server needs at least 4096: tak.gov's database package sets shared_buffers = 2560MB."
  ask PG_MEM "Database memory (MB)" "4096"
done
ask PG_DATA    "Database data disk (GB, mounted at /var/lib/postgresql)" "${PG_DATA:-512}"

say "5. Docker"
ask DOCKER_POOL "Docker address pool base" "${DOCKER_POOL:-10.41.0.0/16}"
while ! valid_cidr "$DOCKER_POOL"; do note "Expected CIDR."; ask DOCKER_POOL "Docker address pool base" ""; done
note "Docker's own default is 172.17.0.0/12, which silently swallows any destination"
note "inside it - the bridge route beats the default route. Clear this with IPAM,"
note "everywhere the host needs to reach."

# --- write -------------------------------------------------------------------

cat > "$STATE" <<STATEEOF
# Answers from the last ./configure.sh run. Delete to start clean.
PVE_ENDPOINT='$PVE_ENDPOINT'
PVE_NODE='$PVE_NODE'
PVE_INSECURE='$PVE_INSECURE'
NAME_PREFIX='$NAME_PREFIX'
UBUNTU='$UBUNTU'
TAK_OS='$TAK_OS'
TAK_VMID='$TAK_VMID'
PG_VMID='$PG_VMID'
DATASTORE='$DATASTORE'
SNIPPETS='$SNIPPETS'
BRIDGE='$BRIDGE'
VLAN='$VLAN'
TAK_IP='$TAK_IP'
PG_IP='$PG_IP'
GATEWAY='$GATEWAY'
NETMASK='$NETMASK'
DNS1='$DNS1'
DNS2='$DNS2'
SEARCH='$SEARCH'
ADMIN_USER='$ADMIN_USER'
SSH_KEY_FILE='$SSH_KEY_FILE'
TAK_CORES='$TAK_CORES'
TAK_MEM='$TAK_MEM'
TAK_DATA='$TAK_DATA'
PG_CORES='$PG_CORES'
PG_MEM='$PG_MEM'
PG_DATA='$PG_DATA'
DOCKER_POOL='$DOCKER_POOL'
SERVER_IP_MODE='$SERVER_IP_MODE'
DB_MODE='$DB_MODE'
STATEEOF
chmod 600 "$STATE"

ns="\"$DNS1\""
[[ -n "$DNS2" ]] && ns="$ns, \"$DNS2\""
vlan_line="vlan_id = null"
[[ -n "$VLAN" ]] && vlan_line="vlan_id = $VLAN"
insecure="false"
[[ "$PVE_INSECURE" == "yes" ]] && insecure="true"
tak_vmid_line="tak_vm_id = ${TAK_VMID:-null}"
pg_vmid_line="pg_vm_id  = ${PG_VMID:-null}"

# "Edit freely" means a rerun must not silently throw those edits away.
if [[ -f "$OUT" ]]; then
  cp -- "$OUT" "$OUT.bak"
  good "Kept the previous $OUT as $OUT.bak."
fi

cat > "$OUT" <<TFEOF
# Generated by configure.sh on $(date -u '+%Y-%m-%d %H:%MZ'). Edit freely.
#
# The API token is deliberately NOT here:
#   export TF_VAR_pve_api_token='user@realm!tokenid=uuid'

pve_endpoint = "$PVE_ENDPOINT"
pve_node     = "$PVE_NODE"
pve_insecure = $insecure

datastore          = "$DATASTORE"
snippets_datastore = "$SNIPPETS"

name_prefix = "$NAME_PREFIX"
ubuntu_image_url = "https://cloud-images.ubuntu.com/$UBUNTU/current/$UBUNTU-server-cloudimg-amd64.img"
tak_os           = "$TAK_OS"
$tak_vmid_line
$pg_vmid_line

network_bridge = "$BRIDGE"
$vlan_line

tak_ip        = "$TAK_IP"
pg_ip         = "$PG_IP"
gateway       = "$GATEWAY"
netmask       = $NETMASK
nameservers   = [$ns]
search_domain = "$SEARCH"

admin_username   = "$ADMIN_USER"
admin_public_key = "$SSH_KEY"

tak_cores        = $TAK_CORES
tak_memory_mb    = $TAK_MEM
tak_data_disk_gb = $TAK_DATA
pg_cores         = $PG_CORES
pg_memory_mb     = $PG_MEM
pg_data_disk_gb  = $PG_DATA

# Docker's default is 172.17.0.0/12; anything on-prem inside it becomes unreachable
# from the TAK host, silently.
docker_pool_base = "$DOCKER_POOL"
TFEOF

say "Wrote $OUT"
if [[ -n "$TOFU" ]]; then
  if "$TOFU" fmt -check "$OUT" >/dev/null 2>&1 || "$TOFU" fmt "$OUT" >/dev/null 2>&1; then
    good "Formatted."
  fi
fi

if [[ "$SERVER_IP_MODE" == local ]]; then
  set_site_var infratak_block_ip_echo true
else
  set_site_var infratak_block_ip_echo false
fi
set_site_var tak_db_mode "$DB_MODE"
[[ "$DB_MODE" == two_server ]] && note "Two server: put takserver-core_*.deb and takserver-database_*.deb in ansible/files/."

say "Still needed before you apply"
note "export TF_VAR_pve_api_token='user@realm!tokenid=<uuid>'"
note "The token needs PVEVMAdmin on /vms and Datastore.AllocateSpace on $DATASTORE."
note "Set pg_host: $PG_IP in ansible/inventory/group_vars/all/90-site.yml after apply,"
note "or take it from: tofu output -raw ansible_inventory"

if [[ "$RUN_PLAN" == "yes" ]]; then
  [[ -n "$TOFU" ]] || { bad "No tofu/terraform on PATH."; exit 1; }
  say "Running $TOFU plan"
  "$TOFU" init -input=false
  "$TOFU" plan
else
  # Printed here rather than by the top-level configure.sh, so that each platform owns
  # its own next step and the wrapper does not have to guess at one.
  say "Next"
  note "cd iac/proxmox && tofu plan"
fi

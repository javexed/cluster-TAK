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

pg_ha_help() {
  note "one VM  - a single database VM. If it fails, TAK's database is down until the VM is"
  note "          repaired or restored from backup."
  note "Patroni - PostgreSQL on several VMs, one leader and the rest standing by, with"
  note "          etcd deciding who leads. A failed leader is replaced in about half a"
  note "          minute; with synchronous replication nothing acknowledged is lost."
  note "          vip-manager keeps a floating address on the leader for TAK to connect to."
  echo
  note "Spread the VMs over Proxmox nodes: HA only survives what the VMs do not share."
}
pg_count_help() {
  note "etcd needs a majority of an odd number of members to choose a leader."
  note "2 - two database VMs and a small witness VM that runs only etcd (the third vote)."
  note "    Cheapest. The witness only adds fault tolerance where it fails separately"
  note "    from the database VMs - ideally a third physical machine."
  note "3 - three database VMs, no witness. Each holds a full copy of the data."
}
# ask_vm PREFIX "what": <PREFIX>_IP, <PREFIX>_VMID and <PREFIX>_NODE for one more VM.
ask_vm() {
  local p="$1" what="$2" ip="${1}_IP" id="${1}_VMID" node="${1}_NODE"
  ask "$ip" "Address for $what" "${!ip:-}"
  while ! valid_ip "${!ip}"; do note "Not an IPv4 address."; ask "$ip" "Address for $what" ""; done
  ask "$id" "VM ID for $what (blank: Proxmox picks)" "${!id:-}"
  while [[ -n "${!id}" && ! "${!id}" =~ ^[0-9]+$ ]]; do note "A number, or blank."; ask "$id" "VM ID for $what (blank: Proxmox picks)" ""; done
  ask "$node" "Proxmox node for $what" "${!node:-$PVE_NODE}"
}

pg_failsafe_help() {
  note "yes - when etcd stops answering (its VMs down, or too slow: etcd needs fast disks),"
  note "      the leader asks the other database VMs directly, and stays leader if every"
  note "      one of them answers. TAK keeps its database. (Patroni's failsafe_mode.)"
  note "no  - the leader steps down whenever etcd stops answering, even with every"
  note "      database VM fine: no database until etcd is back. Patroni's default."
}
PG_FS_ON="yes - stay leader while every database VM answers"
PG_FS_OFF="no - step down (Patroni's default)"
PG_HA_ONE="one VM"
PG_HA_PAT="Patroni HA cluster"
PG_REPLICA_IPS=(${PG_REPLICA_IPS:-}); PG_REPLICA_VMIDS=(${PG_REPLICA_VMIDS:-}); PG_REPLICA_NODES=(${PG_REPLICA_NODES:-})
if [[ "$DB_MODE" == external_db ]]; then
  [[ "${PG_HA:-none}" == patroni ]] && PG_HA_CHOICE="$PG_HA_PAT" || PG_HA_CHOICE="$PG_HA_ONE"
  ask_explained PG_HA_CHOICE "One database VM, or a Patroni HA cluster?" pg_ha_help "$PG_HA_ONE" "$PG_HA_PAT"
  [[ "$PG_HA_CHOICE" == "$PG_HA_PAT" ]] && PG_HA=patroni || PG_HA=none
else
  PG_HA=none
fi
if [[ "$PG_HA" == patroni ]]; then
  PG_COUNT_CHOICE="${PG_COUNT:-3}"
  ask_explained PG_COUNT_CHOICE "How many database VMs?" pg_count_help "2" "3"
  PG_COUNT="$PG_COUNT_CHOICE"
  note "The first database VM is the one above ($PG_IP)."
  for (( i = 2; i <= PG_COUNT; i++ )); do
    k=$(( i - 2 ))
    # ask keeps a variable's current value on an empty answer, so start each VM clean.
    ip=""; vmid=""; node=""
    [[ "${PG_REPLICA_VMIDS[$k]:-}" == - ]] && PG_REPLICA_VMIDS[$k]=""
    ask ip "Address for database VM $i" "${PG_REPLICA_IPS[$k]:-}"
    while ! valid_ip "$ip"; do note "Not an IPv4 address."; ask ip "Address for database VM $i" ""; done
    ask vmid "VM ID for database VM $i (blank: Proxmox picks)" "${PG_REPLICA_VMIDS[$k]:-}"
    while [[ -n "$vmid" && ! "$vmid" =~ ^[0-9]+$ ]]; do note "A number, or blank."; ask vmid "VM ID for database VM $i (blank: Proxmox picks)" ""; done
    ask node "Proxmox node for database VM $i" "${PG_REPLICA_NODES[$k]:-$PVE_NODE}"
    PG_REPLICA_IPS[$k]="$ip"; PG_REPLICA_VMIDS[$k]="${vmid:--}"; PG_REPLICA_NODES[$k]="$node"
  done
  PG_REPLICA_IPS=("${PG_REPLICA_IPS[@]:0:PG_COUNT-1}"); PG_REPLICA_VMIDS=("${PG_REPLICA_VMIDS[@]:0:PG_COUNT-1}")
  PG_REPLICA_NODES=("${PG_REPLICA_NODES[@]:0:PG_COUNT-1}")
  if (( PG_COUNT == 2 )); then
    note "Two database VMs need a witness, the third etcd vote."
    ask WITNESS_IP "Address for the witness VM" "${WITNESS_IP:-}"
    while ! valid_ip "$WITNESS_IP"; do note "Not an IPv4 address."; ask WITNESS_IP "Address for the witness VM" ""; done
    ask WITNESS_VMID "VM ID for the witness (blank: Proxmox picks)" "${WITNESS_VMID:-}"
    while [[ -n "$WITNESS_VMID" && ! "$WITNESS_VMID" =~ ^[0-9]+$ ]]; do note "A number, or blank."; ask WITNESS_VMID "VM ID for the witness (blank: Proxmox picks)" ""; done
    ask WITNESS_NODE "Proxmox node for the witness" "${WITNESS_NODE:-$PVE_NODE}"
  else
    WITNESS_IP=""; WITNESS_VMID=""; WITNESS_NODE=""
  fi
  ask PG_VIP "Floating address for the database (on the leader; TAK connects to it)" "${PG_VIP:-}"
  while ! valid_ip "$PG_VIP"; do note "Not an IPv4 address."; ask PG_VIP "Floating address for the database" ""; done
  [[ "${PG_FAILSAFE:-true}" == false ]] && PG_FAILSAFE_CHOICE="$PG_FS_OFF" || PG_FAILSAFE_CHOICE="$PG_FS_ON"
  ask_explained PG_FAILSAFE_CHOICE "Keep the database leader when etcd stops answering?" pg_failsafe_help \
    "$PG_FS_ON" "$PG_FS_OFF"
  [[ "$PG_FAILSAFE_CHOICE" == "$PG_FS_OFF" ]] && PG_FAILSAFE=false || PG_FAILSAFE=true
else
  PG_COUNT=1; PG_REPLICA_IPS=(); PG_REPLICA_VMIDS=(); PG_REPLICA_NODES=()
  WITNESS_IP=""; WITNESS_VMID=""; WITNESS_NODE=""; PG_VIP=""
fi

cluster_help() {
  note "one TAK host - TAK Server on one VM. A restart or a failed VM stops TAK until it is"
  note "               back. infra-TAK's own build."
  note "a cluster    - TAK Server on several VMs that share the work and the clients, with two"
  note "               load balancers in front holding one address for devices. A member can"
  note "               fail or be patched while the others serve. Adds a management VM (the"
  note "               infra-TAK console with Cluster operations, and Nuthatch) and optionally"
  note "               an observability VM (Grafana)."
}
CL_ONE="one TAK host"
CL_MANY="a cluster - several TAK hosts behind two load balancers"
TAK_SEC_IPS=(${TAK_SEC_IPS:-}); TAK_SEC_VMIDS=(${TAK_SEC_VMIDS:-}); TAK_SEC_NODES=(${TAK_SEC_NODES:-})
LB_IPS=(${LB_IPS:-}); LB_VMIDS=(${LB_VMIDS:-}); LB_NODES=(${LB_NODES:-})
say "2b. TAK"
TAK_NAME="${TAK_NAME:-$(site_var tak_service_fqdn | tr -d '"')}"
while true; do
  ask TAK_NAME "Name devices use for TAK (on its server certificate)" "$TAK_NAME"
  TAK_NAME="${TAK_NAME,,}"
  [[ "$TAK_NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] && break
  note "A DNS name, such as tak.example.com."
done
if [[ "$DB_MODE" == two_server ]]; then
  note "Two server is one TAK host: infra-TAK's two server mode has no cluster."
  CLUSTER=no
else
  [[ "${CLUSTER:-$( [[ "$(site_var cluster_mode)" == true ]] && echo yes || echo no )}" == yes ]] \
    && CLUSTER_CHOICE="$CL_MANY" || CLUSTER_CHOICE="$CL_ONE"
  ask_explained CLUSTER_CHOICE "One TAK host, or a cluster?" cluster_help "$CL_ONE" "$CL_MANY"
  [[ "$CLUSTER_CHOICE" == "$CL_MANY" ]] && CLUSTER=yes || CLUSTER=no
fi
if [[ "$CLUSTER" == yes ]]; then
  note "Three members is the tested size: a member can fail and two still serve."
  ask TAK_COUNT "How many TAK hosts, in all?" "${TAK_COUNT:-3}"
  while [[ ! "$TAK_COUNT" =~ ^[0-9]+$ ]] || (( TAK_COUNT < 2 || TAK_COUNT > 9 )); do
    note "Between 2 and 9."; ask TAK_COUNT "How many TAK hosts, in all?" "3"
  done
  note "The first TAK host is the one above ($TAK_IP)."
  # ask_vm_list ARRAY_PREFIX "what" FIRST LAST: <ARRAY_PREFIX>_IPS, _VMIDS ("-" for blank) and
  # _NODES for VMs FIRST..LAST, offering what a previous run saved.
  ask_vm_list() {
    local p="$1" what="$2" first="$3" last="$4" i k ip vmid node
    local -n ips="${p}_IPS" ids="${p}_VMIDS" nodes="${p}_NODES"
    for (( i = first; i <= last; i++ )); do
      k=$(( i - first ))
      ip=""; vmid=""; node=""
      [[ "${ids[$k]:-}" == - ]] && ids[$k]=""
      ask ip "Address for $what $i" "${ips[$k]:-}"
      while ! valid_ip "$ip"; do note "Not an IPv4 address."; ask ip "Address for $what $i" ""; done
      ask vmid "VM ID for $what $i (blank: Proxmox picks)" "${ids[$k]:-}"
      while [[ -n "$vmid" && ! "$vmid" =~ ^[0-9]+$ ]]; do note "A number, or blank."; ask vmid "VM ID for $what $i (blank: Proxmox picks)" ""; done
      ask node "Proxmox node for $what $i" "${nodes[$k]:-$PVE_NODE}"
      ips[$k]="$ip"; ids[$k]="${vmid:--}"; nodes[$k]="$node"
    done
    ips=("${ips[@]:0:last-first+1}"); ids=("${ids[@]:0:last-first+1}"); nodes=("${nodes[@]:0:last-first+1}")
  }
  ask_vm_list TAK_SEC "TAK host" 2 "$TAK_COUNT"
  note ""
  note "Two load balancers (HAProxy) send devices to the members that are healthy, and share"
  note "the cluster's address between them (keepalived): one fails, the other takes it."
  ask_vm_list LB "load balancer" 1 2
  ask TAK_VIP "The cluster's address, which devices connect to (not one of the VMs')" "${TAK_VIP:-}"
  while ! valid_ip "$TAK_VIP" || [[ " $TAK_IP ${TAK_SEC_IPS[*]} ${LB_IPS[*]} " == *" $TAK_VIP "* ]]; do
    note "An unused IPv4 address."; ask TAK_VIP "The cluster's address" ""
  done
  note ""
  ask_infratak_source
else
  TAK_COUNT=1; TAK_SEC_IPS=(); TAK_SEC_VMIDS=(); TAK_SEC_NODES=()
  LB_IPS=(); LB_VMIDS=(); LB_NODES=(); TAK_VIP=""
  INFRATAK_REPO=""; INFRATAK_REF=""; INFRATAK_VERSION_STR=""
fi
note ""
ask_ca_subject

# A cluster has a management VM of its own, and may have an observability VM. Single and two
# server builds have neither, and are not asked.
CONSOLE_ALLOW_YAML=""
if [[ "$CLUSTER" == yes ]]; then
  say "2c. Cluster management and monitoring"
  note "The management VM runs infra-TAK's console with its Cluster operations page, the"
  note "runner that carries the operations out, and Nuthatch (is every VM and service up)."
  ask_vm MGMT "the management VM"
  ask_console_access "$(network_of "$GATEWAY" "$NETMASK")"
  note ""
  ask_server_cert_signer
  note ""
  ask_web_cert
  note ""
  ask_cluster_plugins
  note ""
  ask_cluster_user_store
  note ""
  ask_authentik_sso
  note ""
  note "Observability is Grafana over every cluster VM's metrics and logs, and TAK's and"
  note "PostgreSQL's, in one place, kept for weeks (VictoriaMetrics, VictoriaLogs, Tempo). It"
  note "needs a VM of its own: 2 vCPU, 4 GB of memory and a 60 GB disk."
  ask_yn OBSERVABILITY "Observability (Grafana) on its own VM?" "${OBSERVABILITY:-yes}"
  if [[ "$OBSERVABILITY" == yes ]]; then
    ask_vm OBSERVABILITY "the observability VM"
    note ""
    note "The OpenTelemetry Java agent in TAK's JVMs adds each component's heap, garbage"
    note "collection, threads and database pool, and traces of its web requests and database"
    note "calls, to Grafana. It costs some CPU and memory on the members; turning it on or off"
    note "later restarts them one at a time (otel_java_agent in 90-site.yml, then site.yml)."
    ask_yn OTEL_JAVA "OpenTelemetry Java agent in TAK?" "${OTEL_JAVA:-no}"
  else
    OBSERVABILITY_IP=""; OBSERVABILITY_VMID=""; OBSERVABILITY_NODE=""; OTEL_JAVA=no
  fi
else
  MGMT_IP=""; MGMT_VMID=""; MGMT_NODE=""; OBSERVABILITY=no; OBSERVABILITY_IP=""; OBSERVABILITY_VMID=""; OBSERVABILITY_NODE=""; OTEL_JAVA=no
  SERVER_CERT_SIGNER=""; TAK_PLUGINS=no; USER_STORE='file'; AUTHENTIK_SSO=no
  WEB_CERT_MODE=""; WEB_DOMAIN=""; WEB_CERT_FILE=""; WEB_KEY_FILE=""; LAB_DNS=""
fi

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
PG_HA='$PG_HA'
PG_COUNT='$PG_COUNT'
PG_REPLICA_IPS='${PG_REPLICA_IPS[*]}'
PG_REPLICA_VMIDS='${PG_REPLICA_VMIDS[*]}'
PG_REPLICA_NODES='${PG_REPLICA_NODES[*]}'
WITNESS_IP='$WITNESS_IP'
WITNESS_VMID='$WITNESS_VMID'
WITNESS_NODE='$WITNESS_NODE'
PG_VIP='$PG_VIP'
PG_FAILSAFE='${PG_FAILSAFE:-true}'
CONSOLE_ALLOW='${CONSOLE_ALLOW:-}'
SERVER_CERT_SIGNER='${SERVER_CERT_SIGNER:-}'
TAK_PLUGINS='${TAK_PLUGINS:-no}'
USER_STORE='${USER_STORE:-file}'
WEB_CERT_MODE='${WEB_CERT_MODE:-}'
WEB_DOMAIN='${WEB_DOMAIN:-}'
WEB_CERT_FILE='${WEB_CERT_FILE:-}'
WEB_KEY_FILE='${WEB_KEY_FILE:-}'
LAB_DNS='${LAB_DNS:-}'
AUTHENTIK_SSO='${AUTHENTIK_SSO:-no}'
MGMT_IP='$MGMT_IP'
MGMT_VMID='$MGMT_VMID'
MGMT_NODE='$MGMT_NODE'
OBSERVABILITY='$OBSERVABILITY'
OBSERVABILITY_IP='$OBSERVABILITY_IP'
OBSERVABILITY_VMID='$OBSERVABILITY_VMID'
OBSERVABILITY_NODE='$OBSERVABILITY_NODE'
OTEL_JAVA='${OTEL_JAVA:-no}'
TAK_NAME='$TAK_NAME'
CLUSTER='$CLUSTER'
TAK_COUNT='$TAK_COUNT'
TAK_SEC_IPS='${TAK_SEC_IPS[*]}'
TAK_SEC_VMIDS='${TAK_SEC_VMIDS[*]}'
TAK_SEC_NODES='${TAK_SEC_NODES[*]}'
LB_IPS='${LB_IPS[*]}'
LB_VMIDS='${LB_VMIDS[*]}'
LB_NODES='${LB_NODES[*]}'
TAK_VIP='$TAK_VIP'
INFRATAK_REPO='${INFRATAK_REPO:-}'
INFRATAK_REF='${INFRATAK_REF:-}'
INFRATAK_VERSION_STR='${INFRATAK_VERSION_STR:-}'
CA_COUNTRY='${CA_COUNTRY:-}'
CA_STATE='${CA_STATE:-}'
CA_CITY='${CA_CITY:-}'
CA_ORG='${CA_ORG:-}'
CA_OU='${CA_OU:-}'
CA_ROOT_NAME='${CA_ROOT_NAME:-}'
CA_INT_NAME='${CA_INT_NAME:-}'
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

# q: a list of strings as HCL; ids: a list of VM IDs as HCL, or nothing when any was left blank.
q() { local o="" x; for x in "$@"; do o="${o:+$o, }\"$x\""; done; printf '[%s]' "$o"; }
ids() { [[ " $* " == *" - "* ]] || { local IFS=,; printf '[%s]' "$*" | sed 's/,/, /g'; }; }

# Patroni: the other database VMs, the witness and the floating address.
ha_block=""
if [[ "$PG_HA" == patroni ]]; then
  ha_block=$'\n# Patroni HA: the other database VMs, and the address vip-manager keeps on the leader.\n'
  ha_block+="pg_replica_ips   = $(q "${PG_REPLICA_IPS[@]}")"$'\n'
  ha_block+="pg_replica_nodes = $(q "${PG_REPLICA_NODES[@]}")"$'\n'
  [[ -n "$(ids "${PG_REPLICA_VMIDS[@]}")" ]] && ha_block+="pg_replica_vm_ids = $(ids "${PG_REPLICA_VMIDS[@]}")"$'\n'
  ha_block+="pg_address       = \"$PG_VIP\""$'\n'
  if [[ -n "$WITNESS_IP" ]]; then
    ha_block+="pg_witness_ip    = \"$WITNESS_IP\""$'\n'
    ha_block+="pg_witness_node  = \"$WITNESS_NODE\""$'\n'
    ha_block+="pg_witness_vm_id = ${WITNESS_VMID:-null}"$'\n'
  fi
fi

# A cluster's other TAK hosts and its load balancers.
cluster_block=""
if [[ "$CLUSTER" == yes ]]; then
  cluster_block=$'\n# The cluster: the other TAK hosts, and the load balancers with the address they share.\n'
  cluster_block+="tak_secondary_ips   = $(q "${TAK_SEC_IPS[@]}")"$'\n'
  cluster_block+="tak_secondary_nodes = $(q "${TAK_SEC_NODES[@]}")"$'\n'
  [[ -n "$(ids "${TAK_SEC_VMIDS[@]}")" ]] && cluster_block+="tak_secondary_vm_ids = $(ids "${TAK_SEC_VMIDS[@]}")"$'\n'
  cluster_block+="lb_ips              = $(q "${LB_IPS[@]}")"$'\n'
  cluster_block+="lb_nodes            = $(q "${LB_NODES[@]}")"$'\n'
  [[ -n "$(ids "${LB_VMIDS[@]}")" ]] && cluster_block+="lb_vm_ids           = $(ids "${LB_VMIDS[@]}")"$'\n'
  cluster_block+="tak_lb_vip          = \"$TAK_VIP\""$'\n'
fi

# A cluster's management VM and observability VM.
support_block=""
if [[ -n "$MGMT_IP" ]]; then
  support_block=$'\n# The cluster\'s management VM: infra-TAK console, cluster operations runner, Nuthatch.\n'
  support_block+="mgmt_ip    = \"$MGMT_IP\""$'\n'
  support_block+="mgmt_node  = \"$MGMT_NODE\""$'\n'
  support_block+="mgmt_vm_id = ${MGMT_VMID:-null}"$'\n'
fi
if [[ -n "$OBSERVABILITY_IP" ]]; then
  support_block+=$'\n# Observability: Grafana over the cluster\'s metrics, logs and traces.\n'
  support_block+="observability_ip    = \"$OBSERVABILITY_IP\""$'\n'
  support_block+="observability_node  = \"$OBSERVABILITY_NODE\""$'\n'
  support_block+="observability_vm_id = ${OBSERVABILITY_VMID:-null}"$'\n'
fi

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
$cluster_block$ha_block$support_block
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
write_ca_subject
set_site_var tak_service_fqdn "\"$TAK_NAME\""
set_site_var cluster_mode "$([[ "$CLUSTER" == yes ]] && echo true || echo false)"
if [[ "$CLUSTER" == yes ]]; then
  set_site_var infratak_repo "\"$INFRATAK_REPO\""
  set_site_var infratak_version "\"$INFRATAK_REF\""
  set_site_var infratak_version_str "\"$INFRATAK_VERSION_STR\""
else
  unset_site_var infratak_repo; unset_site_var infratak_version; unset_site_var infratak_version_str
fi
[[ -n "$CONSOLE_ALLOW_YAML" ]] && set_site_var cluster_ops_console_allow_from "$CONSOLE_ALLOW_YAML"
[[ -n "${SERVER_CERT_SIGNER:-}" ]] && set_site_var tak_server_cert_signer "$SERVER_CERT_SIGNER"
if [[ "${TAK_PLUGINS:-no}" == yes ]]; then set_site_var tak_cluster_plugins true; else unset_site_var tak_cluster_plugins; fi
if [[ "${USER_STORE:-file}" == directory ]]; then set_site_var cluster_user_store directory; else unset_site_var cluster_user_store; fi
if [[ -n "${WEB_CERT_MODE:-}" ]]; then
  set_site_var web_cert_mode "$WEB_CERT_MODE"
  set_site_var web_domain "\"${WEB_DOMAIN:-}\""
  set_site_var web_cert_file "\"${WEB_CERT_FILE:-}\""
  set_site_var web_key_file "\"${WEB_KEY_FILE:-}\""
  set_site_var lab_dns "$([[ "${LAB_DNS:-}" == yes ]] && echo true || echo false)"
fi
if [[ "${AUTHENTIK_SSO:-no}" == yes ]]; then set_site_var authentik_sso true; else unset_site_var authentik_sso; fi
if [[ "${OTEL_JAVA:-no}" == yes ]]; then set_site_var otel_java_agent true; else unset_site_var otel_java_agent; fi
set_site_var pg_ha "$PG_HA"
if [[ "$PG_HA" == patroni ]]; then
  set_site_var patroni_vip_manager true
  set_site_var patroni_failsafe_mode "${PG_FAILSAFE:-true}"
else
  set_site_var patroni_vip_manager false
fi
[[ "$DB_MODE" == two_server ]] && note "Two server: put takserver-core_*.deb and takserver-database_*.deb in ansible/files/."

say "Still needed before you apply"
note "export TF_VAR_pve_api_token='user@realm!tokenid=<uuid>'"
note "The token needs PVEVMAdmin on /vms and Datastore.AllocateSpace on $DATASTORE."
note "After apply, ansible/inventory-from-outputs.sh proxmox writes the inventory and pg_host"
note "(${PG_VIP:-$PG_IP}) from tofu's outputs."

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

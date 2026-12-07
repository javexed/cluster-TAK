#!/usr/bin/env bash
# Write the Ansible inventory from what the infrastructure layer actually built.
#
#   ./inventory-from-outputs.sh                    # platform from 90-site.yml
#   ./inventory-from-outputs.sh azure              # latest tak-* deployment in $RG
#   ./inventory-from-outputs.sh proxmox            # tofu output in iac/proxmox
#   ./inventory-from-outputs.sh azure --local      # Ansible will run ON the TAK host
#   ./inventory-from-outputs.sh azure --pin        # no privatelink DNS records yet
#
# Writes two files, both gitignored:
#
#   inventory/hosts.yml                      the hosts, with the addresses Azure or
#                                            Proxmox gave them
#   inventory/group_vars/all/91-infra.yml    pg_host, certstore_account and, with --pin,
#                                            private_endpoint_hosts
#
# 91 loads after 90-site.yml, so these win over anything typed there: they are what was
# built, not a choice. Re-run after every deployment - a dynamic host address can change
# on deallocate, and an inventory copied by hand is how it goes stale.
#
# --local   For running Ansible on the TAK host itself, which has no az or tofu: generate
#           here, then copy both files over. Single host only.
# --pin     Pin the private endpoint names to their addresses in /etc/hosts, via the
#           preflight role. For while the privatelink records are pending; drop the flag
#           and re-run once they resolve, and preflight removes the pins.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$HERE/.." && pwd)"
# shellcheck source=../iac/lib/ask.sh
source "$REPO_ROOT/iac/lib/ask.sh"

PLATFORM=""
LOCAL="no"
PIN="no"
for arg in "$@"; do
  case "$arg" in
    azure|proxmox) PLATFORM="$arg" ;;
    --local) LOCAL="yes" ;;
    --pin)   PIN="yes" ;;
    -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) bad "Unknown argument: $arg"; exit 2 ;;
  esac
done

SITE="$HERE/inventory/group_vars/all/90-site.yml"
if [[ -z "$PLATFORM" && -f "$SITE" ]]; then
  PLATFORM="$(sed -n 's/^platform:[[:space:]]*\([a-z]*\).*/\1/p' "$SITE")"
fi
[[ -n "$PLATFORM" ]] || { bad "Which platform? Pass azure or proxmox."; exit 2; }

# local_database in 90-site.yml: PostgreSQL runs on the TAK host, so pg_host is the
# loopback whatever the deployment built - and there is no database endpoint to pin.
LOCAL_DB="no"
if [[ -f "$SITE" ]] && grep -qE '^local_database:[[:space:]]*(true|yes)' "$SITE"; then
  LOCAL_DB="yes"
fi

HOSTS_OUT="$HERE/inventory/hosts.yml"
INFRA_OUT="$HERE/inventory/group_vars/all/91-infra.yml"

# az on Git Bash emits CRLF in tsv.
tsv() { tr -d '\r'; }

case "$PLATFORM" in
azure)
  command -v az >/dev/null || { bad "az is not installed here. Run this where deploy.sh runs."; exit 1; }
  ANSWERS="$REPO_ROOT/iac/azure/.configure.answers"
  # shellcheck source=/dev/null
  [[ -f "$ANSWERS" ]] && source "$ANSWERS"
  RG="${RG:-}"
  [[ -n "$RG" ]] || { bad "RG is not set - run iac/azure/configure.sh, or set it in the environment."; exit 1; }
  [[ -n "${SUBSCRIPTION:-}" ]] && az account set --subscription "$SUBSCRIPTION"

  # The newest SUCCESSFUL deployment. A failed one can still carry outputs from the
  # resources that did build, and an inventory half from one run and half from another
  # is worse than none.
  #
  # One az call for everything, not one per output: each call starts the CLI from scratch,
  # which costs seconds apiece under WSL, and eight of them was a silent minute. Arrays
  # are joined with commas, so each output is one value. A missing array becomes [] rather
  # than null, which join() would refuse - and that refusal would read as "no deployment".
  FIELDS="name, join(',', properties.outputs.hostNames.value || \`[]\`), join(',', properties.outputs.hostPrivateAddresses.value || \`[]\`), properties.outputs.postgresFqdn.value, properties.outputs.pgNetworkModeUsed.value, properties.outputs.pgPrivateEndpointIp.value, properties.outputs.certStorageAccount.value, properties.outputs.filePrivateEndpointIp.value, properties.outputs.dockerPoolBase.value, properties.outputs.coordinatorName.value, properties.outputs.coordinatorPrivateAddress.value"
  read_outputs() {
    # az prints a list as one item per LINE in tsv. Tabs are turned into line breaks too,
    # so a tab-separated row reads the same way. mapfile keeps empty lines, so an empty
    # output holds its place instead of shifting every field after it.
    local -a v=()
    mapfile -t v < <(tsv | tr '\t' '\n')
    DEPLOYMENT="${v[0]:-}" HOSTS_CSV="${v[1]:-}" ADDRS_CSV="${v[2]:-}" PG_HOST="${v[3]:-}"
    PG_MODE="${v[4]:-}" PG_PE_IP="${v[5]:-}" ACCOUNT="${v[6]:-}" FILE_PE_IP="${v[7]:-}"
    DOCKER_POOL="${v[8]:-}" COORD_NAME="${v[9]:-}" COORD_ADDR="${v[10]:-}"
  }
  read_outputs < <(az deployment group list -g "$RG" \
    --query "sort_by([?starts_with(name,'tak-') && properties.provisioningState=='Succeeded'], &properties.timestamp)[-1].[$FIELDS]" \
    -o tsv)
  [[ -n "${DEPLOYMENT:-}" ]] || { bad "No successful tak-* deployment in $RG."; exit 1; }
  # Should the list ever come back without outputs, ask for that one deployment directly.
  if [[ -z "${HOSTS_CSV:-}" ]]; then
    read_outputs < <(az deployment group show -g "$RG" -n "$DEPLOYMENT" --query "[$FIELDS]" -o tsv)
  fi
  note "Read outputs from $DEPLOYMENT."
  IFS=',' read -r -a NAMES <<< "${HOSTS_CSV:-}"
  IFS=',' read -r -a ADDRS <<< "${ADDRS_CSV:-}"
  if [[ "$LOCAL_DB" == "yes" ]]; then
    PG_HOST="127.0.0.1"; PG_MODE="local"; PG_PE_IP=""
    note "local_database is set: pg_host is 127.0.0.1, not the deployed server."
  fi
  ADMIN="${ADMIN_USER:-takadmin}"

  (( ${#NAMES[@]} > 0 )) || { bad "$DEPLOYMENT has no hostNames output."; exit 1; }
  (( ${#NAMES[@]} == ${#ADDRS[@]} )) || { bad "hostNames and hostPrivateAddresses differ in length."; exit 1; }
  if [[ "$LOCAL" == "yes" ]] && (( ${#NAMES[@]} > 1 )); then
    bad "--local is for a single host; this deployment has ${#NAMES[@]}."; exit 1
  fi

  host_entry() {  # name address index
    printf '            %s:\n' "$1"
    if [[ "$LOCAL" == "yes" ]]; then
      printf '              ansible_host: 127.0.0.1\n'
      printf '              ansible_connection: local\n'
    else
      printf '              ansible_host: %s\n' "$2"
    fi
    printf '              overlay_self_ip: %s\n' "$2"
    # Cluster builds give each host its own slice of the Docker overlay network.
    (( ${#NAMES[@]} > 1 )) && printf '              docker_ip_range: 10.80.%d.0/24\n' "$(( $3 + 1 ))"
    return 0
  }

  {
    echo "---"
    echo "# Generated by ansible/inventory-from-outputs.sh from $RG/$DEPLOYMENT."
    echo "# Re-run it rather than editing this file."
    echo "all:"
    echo "  children:"
    echo "    tak_hosts:"
    echo "      children:"
    echo "        tak_primary:"
    echo "          hosts:"
    host_entry "${NAMES[0]}" "${ADDRS[0]}" 0
    echo "        tak_secondary:"
    if (( ${#NAMES[@]} > 1 )); then
      echo "          hosts:"
      for (( i = 1; i < ${#NAMES[@]}; i++ )); do host_entry "${NAMES[$i]}" "${ADDRS[$i]}" "$i"; done
    else
      echo "          hosts: {}"
    fi
    echo "      vars:"
    echo "        ansible_user: $ADMIN"
    echo "        ansible_become: true"
    echo "    # The database is Flexible Server, which Bicep built. Nothing to configure."
    echo "    tak_db:"
    echo "      hosts: {}"
    # A cluster's management VM is the coordinator: the console, cluster operations, Nuthatch.
    if [[ -n "$COORD_NAME" && "$COORD_NAME" != "None" ]]; then
      echo "    management:"
      echo "      hosts:"
      printf '        %s:\n' "$COORD_NAME"
      printf '          ansible_host: %s\n' "$COORD_ADDR"
      echo "      vars:"
      echo "        ansible_user: $ADMIN"
      echo "        ansible_become: true"
    fi
  } > "$HOSTS_OUT.tmp"

  {
    echo "---"
    echo "# Generated by ansible/inventory-from-outputs.sh from $RG/$DEPLOYMENT."
    echo "# Loads after 90-site.yml, so these win: they are what was built."
    echo "pg_host: \"$PG_HOST\""
    echo "certstore_account: \"$ACCOUNT\""
    # Deployments from before the dockerPoolBase output fall back to 10-defaults.yml.
    if [[ -n "$DOCKER_POOL" && "$DOCKER_POOL" != "None" ]]; then
      echo "docker_pool_base: \"$DOCKER_POOL\""
    fi
    # vnetInjection uses a server-specific zone Azure populates itself; only a private
    # endpoint needs a record somebody has to write.
    PINS=""
    if [[ "$PIN" == "yes" ]]; then
      if [[ "$PG_MODE" == "privateEndpoint" && -n "$PG_PE_IP" ]]; then
        PINS+="  $PG_HOST: $PG_PE_IP"$'\n'
      fi
      if [[ -n "$ACCOUNT" && -n "$FILE_PE_IP" ]]; then
        PINS+="  $ACCOUNT.file.core.windows.net: $FILE_PE_IP"$'\n'
      fi
    fi
    if [[ -n "$PINS" ]]; then
      printf "private_endpoint_hosts:\n%s" "$PINS"
    else
      echo "private_endpoint_hosts: {}"
    fi
  } > "$INFRA_OUT.tmp"
  ;;

proxmox)
  TOFU="$(command -v tofu || command -v terraform || true)"
  [[ -n "$TOFU" ]] || { bad "Neither tofu nor terraform is installed here."; exit 1; }
  [[ "$PIN" == "yes" ]] && warn "--pin has no meaning on Proxmox: there are no private endpoints."
  [[ "$LOCAL" == "yes" ]] && { bad "--local is not supported for Proxmox: the inventory has two hosts."; exit 1; }
  TF_DIR="$REPO_ROOT/iac/proxmox"
  { echo "---"; echo "# Generated by ansible/inventory-from-outputs.sh from tofu output."
    "$TOFU" -chdir="$TF_DIR" output -raw ansible_inventory; } > "$HOSTS_OUT.tmp"
  PG_HOST="$("$TOFU" -chdir="$TF_DIR" output -raw postgres_host)"
  DOCKER_POOL="$("$TOFU" -chdir="$TF_DIR" output -raw docker_pool_base)"
  { echo "---"; echo "# Generated by ansible/inventory-from-outputs.sh from tofu output."
    echo "pg_host: \"$PG_HOST\""
    echo "docker_pool_base: \"$DOCKER_POOL\""
    echo "private_endpoint_hosts: {}"; } > "$INFRA_OUT.tmp"
  ;;

*) bad "Unknown platform '$PLATFORM'."; exit 2 ;;
esac

# A hand-written hosts.yml is kept, not overwritten without trace.
if [[ -f "$HOSTS_OUT" ]] && ! grep -q '^# Generated by ansible/inventory-from-outputs.sh' "$HOSTS_OUT"; then
  cp -- "$HOSTS_OUT" "$HOSTS_OUT.bak"
  warn "Kept your hand-written inventory as inventory/hosts.yml.bak."
fi
mv -- "$HOSTS_OUT.tmp" "$HOSTS_OUT"
mv -- "$INFRA_OUT.tmp" "$INFRA_OUT"
good "Wrote inventory/hosts.yml"
good "Wrote inventory/group_vars/all/91-infra.yml"
if [[ "$LOCAL" == "yes" ]]; then
  note "Copy both into the TAK host's checkout before running Ansible there:"
  note "  scp ansible/inventory/hosts.yml $ADMIN@${ADDRS[0]}:infra-TAK-deploy/ansible/inventory/"
  note "  scp ansible/inventory/group_vars/all/91-infra.yml \\"
  note "      $ADMIN@${ADDRS[0]}:infra-TAK-deploy/ansible/inventory/group_vars/all/"
fi

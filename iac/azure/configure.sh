#!/usr/bin/env bash
# Interactive parameter builder for the TAK deployment.
#
#   ./configure.sh                 # ask, write main.generated.bicepparam
#   ./configure.sh --what-if       # ...then run a dry-run deployment
#   ./configure.sh -o my.bicepparam
#
# Answers are written to a .bicepparam file; nothing is deployed unless you ask.
# Re-running offers your previous answers as defaults, so it is safe to iterate.
#
# If the Azure CLI is logged in, the script CHECKS the network you point it at:
# subnet delegation, private-endpoint policy, whether the host address is free,
# and whether a route table is attached. Those are the four things that turn a
# deployment into a 20-minute failure, and all four are readable up front.
set -euo pipefail

OUT="main.generated.bicepparam"
RUN_WHATIF="no"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --what-if) RUN_WHATIF="yes"; shift ;;
    -o) OUT="${2:?-o needs a filename}"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# main.bicep is resolved relative to the parameter file, so the output has to sit beside
# it. Catching that here beats a BCP091 from the compiler.
if [[ "$(dirname -- "$OUT")" != "." ]]; then
  echo "-o must name a file in this directory, next to main.bicep (got: $OUT)" >&2
  exit 2
fi

STATE=".configure.answers"

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Everything here is relative to this directory: the parameter file written, the answers
# file read, main.bicep that the .bicepparam points at, and deploy.sh afterwards. Run
# from anywhere else and each of those lands or looks in the wrong place, so stand here
# rather than hoping the caller did. CONFIGURE_INVOKED_FROM remembers where they were.
CONFIGURE_INVOKED_FROM="${CONFIGURE_INVOKED_FROM:-$PWD}"
cd -- "$HERE"

# shellcheck source=/dev/null
[[ -f "$STATE" ]] && source "$STATE"
# shellcheck source=../lib/ask.sh
source "$HERE/../lib/ask.sh"
ask_trap_int    # Ctrl-C leaves one clean line, not a half-drawn prompt

# shellcheck source=./preflight.sh
source "$HERE/preflight.sh"

say "TAK infrastructure - parameter builder"
say "0. Tooling"
# Not fatal here: a parameter file is worth building on a laptop with no az at all.
# It is fatal in deploy.sh, which cannot do anything without it.
AZ_OK="no"
if az_check; then
  AZ_OK="yes"
  good "Azure CLI is logged in; the network you choose will be checked."
else
  note "Carrying on - answers will not be validated against Azure."
fi

# --- shape -------------------------------------------------------------------

say "1. What are we building?"
ask_choice BUILD "Build shape:" \
  "basic - one TAK host (current direction)" \
  "cluster - three hosts, overlay, Private Link (HA, deferred)"
CLUSTER_MODE="false"; HOST_COUNT=1
[[ "$BUILD" == cluster* ]] && { CLUSTER_MODE="true"; HOST_COUNT=3; }

host_ip_help() {
  note "static  - the address below is reserved on the NIC. Somebody has to have cleared it"
  note "          with whoever owns the subnet first, and 'free right now' is not the same"
  note "          as 'reserved for you' - IPAM can hand it to someone else tomorrow."
  note "dynamic - Azure assigns the next free address in the subnet. Nothing to clear,"
  note "          nothing to collide with, and no number for anyone to get wrong."
  echo
  note "Either way the VM learns its address over Azure's DHCP - you never configure one"
  note "inside the guest. The choice is only whether Azure RESERVES it."
  echo
  note "With dynamic, nothing is left for a human to look up: the private DNS A record is"
  note "created from the address read back off the NIC, cloud-init gets the same value, and"
  note "deploy.sh prints it for the Ansible inventory."
  echo
  note "The catch, and it is the whole decision: a dynamic address is released when the VM"
  note "is DEALLOCATED. A stop/start can come back with a different one, and then the A"
  note "record this deployment created is stale until you deploy again - or, under central"
  note "DNS, until the DNS team processes another request. A host that is never stopped is"
  note "fine. A host that gets shut down out of hours to save money is not."
  echo
  note "The cluster has no choice: three hosts learn the VXLAN peer list from cloud-init,"
  note "which is rendered at deploy time and runs once. An address that moves afterwards"
  note "can never reach it, so the overlay would point at addresses nobody holds."
}

ask_host_ip_mode() {
  if [[ "$HOST_COUNT" != "1" ]]; then
    HOST_ALLOC="static"
    note "Three hosts: addresses are static, because the overlay peer list is baked into"
    note "cloud-init at deploy time and cannot be told about an address that changed."
    return 0
  fi
  ask_explained HOST_ALLOC_CHOICE "How should the host get its address?" host_ip_help \
    "static - reserve the address I give you" \
    "dynamic - let Azure pick the next free one"
  HOST_ALLOC="${HOST_ALLOC_CHOICE%% *}"
}

# .10 -> .11, .12. Only sane inside one /24, which is what the host subnet always is here.
next_ip() {
  local ip="$1" n="$2" last="${1##*.}" base="${1%.*}"
  if (( last + n > 254 )); then echo ""; else echo "$base.$((last + n))"; fi
}

say "2. Where do the resources go?"
pick_subscription SUBSCRIPTION
ask RG           "Resource group for the TAK resources" "${RG:-}"

# The group is asked for before the region on purpose: if it already exists, its own
# location is the answer to the region question, and nobody should have to type it
# twice. A subscription has no default region to read - see region_default.
LOCATION="${LOCATION:-$(region_default "$RG")}"
ask LOCATION     "Region" "$LOCATION"
while ! valid_region "$LOCATION"; do
  bad "$LOCATION is not a region this subscription can deploy to."
  note "az account list-locations --query '[].name' -o tsv lists the ones it can."
  ask LOCATION "Region" ""
done

# Names are <org>-<env>-<project>-<region code>-<resource type>. Asking for the four parts
# separately is harder to get wrong than one string, and the region code comes from the
# region already answered above.
region_code() {
  case "$1" in
    canadacentral) echo CC ;;  canadaeast)   echo CE ;;
    eastus)        echo EUS ;; eastus2)      echo EUS2 ;;
    centralus)     echo CUS ;; westus)       echo WUS ;;
    westus2)       echo WUS2 ;; westus3)     echo WUS3 ;;
    northeurope)   echo NEU ;; westeurope)   echo WEU ;;
    uksouth)       echo UKS ;; ukwest)       echo UKW ;;
    australiaeast) echo AUE ;; southeastasia) echo SEA ;;
    *)             echo "" ;;
  esac
}

ask ORG     "Organisation code" "${ORG:-ORG}"
ask ENV_CODE "Environment code (DEV, TEST, PROD)" "${ENV_CODE:-DEV}"
ask PROJECT "Project code" "${PROJECT:-TAK}"
REGION_CODE="${REGION_CODE:-$(region_code "$LOCATION")}"
[[ -n "$REGION_CODE" ]] || note "No short code known for $LOCATION - give one (CC is canadacentral)."
ask REGION_CODE "Region code" "$REGION_CODE"

NAME_PREFIX="${ORG}-${ENV_CODE}-${PROJECT}-${REGION_CODE}"
if (( ${#NAME_PREFIX} > 24 )); then
  bad "$NAME_PREFIX is ${#NAME_PREFIX} characters; 24 is the limit the template allows."
  note "Every resource appends its own type to this, and the longest derived name has to"
  note "stay inside Flexible Server's 63-character limit. Shorten one of the four parts."
  exit 1
fi
good "Resources will be named $NAME_PREFIX-<type>, e.g. $NAME_PREFIX-VM, $NAME_PREFIX-PG-PE."

CREATE_RG="${CREATE_RG:-no}"
if [[ "$AZ_OK" == "yes" && -n "$SUBSCRIPTION" ]]; then
  if az account set --subscription "$SUBSCRIPTION" 2>/dev/null; then
    good "Subscription is reachable."

    # Does the group exist, and can this identity do what it is about to be asked to do?
    # Both answers come from a server-side validate against a template that declares
    # nothing, so the answer is Azure's rather than a guess and nothing is created
    # either way. Sets RG_EXISTS / RG_CAN_DEPLOY / RG_CAN_CREATE.
    check_rg_access "$RG" "$LOCATION"

    if [[ "$RG_EXISTS" == "yes" ]]; then
      CREATE_RG="no"
    else
      case "$RG_CAN_CREATE" in
        yes)
          ask_yn CREATE_RG "Have deploy.sh create it?" "yes"
          [[ "$CREATE_RG" == "yes" ]] && \
            note "deploy.sh will show the name, region and subscription and ask first." ;;
        no)
          CREATE_RG="no"
          note "Not offering to create it - the subscription has already said no. Carry on"
          note "answering; the parameter file is worth having for when the group arrives." ;;
        *)
          ask_yn CREATE_RG "Have deploy.sh create it?" "no" ;;
      esac
    fi
  else
    bad "Cannot select subscription $SUBSCRIPTION - check the id and your access."
  fi
fi

# --- network -----------------------------------------------------------------

say "3. Network and private DNS"

# Asked FIRST, before any subnet, because it decides whether the database can be put in a
# subnet at all. vnetInjection needs a <server>.private.postgres.database.azure.com zone
# linked to the VNet before the server starts; under central DNS that zone is not ours to
# link. Asking afterwards meant asking for a delegated DB subnet and then not using it.
# Private DNS is the question that most often gets answered wrong, and getting it wrong
# fails the deployment outright rather than degrading, so it comes with an explanation.
dns_owner_help() {
  say "How to decide who owns private DNS"
  note "The question is really: is anything ALREADY linking private DNS zones to this"
  note "VNet? A VNet can be linked to only ONE zone of a given name, so a second"
  note "privatelink.vault.azure.net linked to the same VNet does not win or merge - it"
  note "fails the deployment."
  echo
  note "central - a platform or network team owns the privatelink zones. This"
  note "          deployment creates none; deploy.sh prints the private endpoint"
  note "          addresses and you hand them over as A records. Slower, never clashes."
  note "here    - this subscription owns its own DNS and nothing else links zones to"
  note "          this VNet: greenfield, a lab, a standalone estate. The endpoints"
  note "          register themselves and there is no manual queue."
  echo
  note "How to tell, rather than guess:"
  note "  az network private-dns zone list -o table"
  note "  az network private-dns link vnet list -g <rg> -z privatelink.vault.azure.net -o table"
  note "Zones named privatelink.* already linked to your VNet means central. Nothing"
  note "linked anywhere means here is safe."
  echo
  note "If you cannot find out: answer central. Being wrong that way costs you a manual"
  note "record request. Being wrong the other way costs a failed deployment, and the"
  note "error names a zone conflict rather than this decision."
  echo
  note "This also decides how PostgreSQL attaches. vnetInjection needs a zone linked to"
  note "the VNet before the server starts, so under central DNS the database goes behind a"
  note "private endpoint instead - one A record to request rather than a zone to link."
}

ask_explained DNSMODE "Who owns private DNS?" dns_owner_help \
  "central - zones are managed elsewhere; request records by hand" \
  "here - this deployment creates and links the zones"
CREATE_ZONES="false"
[[ "$DNSMODE" == here* ]] && CREATE_ZONES="true"
if [[ "$CREATE_ZONES" == "false" ]]; then
  note "No privatelink zones are created. A VNet can be linked to only ONE zone of a given"
  note "name, so creating duplicates of central zones and linking them would fail outright."
  note "deploy.sh prints the endpoint addresses to hand the DNS team."
fi

ask_choice NETMODE "How should this attach to the network?" \
  "existing - subnets somebody else already owns (spoke)" \
  "new - create a VNet and subnets in this resource group"

USE_EXISTING="no"
[[ "$NETMODE" == existing* ]] && USE_EXISTING="yes"

if [[ "$USE_EXISTING" == "yes" ]]; then
  note "Give the VNet, then the subnet names inside it."
  ask NET_RG    "Resource group holding the VNet" "${NET_RG:-}"
  ask VNET_NAME "VNet name" "${VNET_NAME:-}"
  ask HOST_SUBNET "Subnet for the TAK host" "${HOST_SUBNET:-}"

  VNET_ID="/subscriptions/$SUBSCRIPTION/resourceGroups/$NET_RG/providers/Microsoft.Network/virtualNetworks/$VNET_NAME"
  HOST_SUBNET_ID="$VNET_ID/subnets/$HOST_SUBNET"
  DB_SUBNET=""; DB_SUBNET_ID=""

  # The mode IS the question. Ask it, then ask for the subnet that mode needs - a
  # delegated one for the server itself, or an endpoint one for a NIC. Earlier versions of
  # this tried to infer the mode from whether a DNS zone could be found and asked for
  # subnets either way, which asked for one it then discarded and never asked for the one
  # that mattered.
  #
  # PERMANENT at create: there is no conversion between the two, either way.
  ask_choice PG_NET "How should the database attach to the network?" \
    "private endpoint - a NIC in a subnet, reached by one DNS record" \
    "vnet integration - the server itself lives in a delegated subnet"

  DB_SUBNET=""; DB_SUBNET_ID=""; PE_SUBNET="${PE_SUBNET:-}"; PE_SUBNET_ID=""
  PG_ZONE_ID="${PG_ZONE_ID:-}"

  if [[ "$PG_NET" == vnet* ]]; then
    PG_MODE="vnetInjection"
    note "The subnet must be delegated to Microsoft.DBforPostgreSQL/flexibleServers. It"
    note "may hold other flexible servers, but nothing else."
    ask DB_SUBNET "Subnet for PostgreSQL, delegated to flexibleServers" "${DB_SUBNET:-}"
    DB_SUBNET_ID="$VNET_ID/subnets/$DB_SUBNET"

    # Integration also needs a private DNS zone linked to the VNet BEFORE the server
    # starts. Under central DNS this deployment creates none, and a zone one of the other
    # teams made is no use: Azure names these zones after the SERVER, with the record at
    # the apex, so their zone resolves their name and not ours. So there is nothing to
    # discover and nothing to offer - just say who has to do what, and ask once.
    if [[ "$CREATE_ZONES" != "true" && -z "$PG_ZONE_ID" ]]; then
      PG_SERVER="${NAME_PREFIX,,}-pg"
      bad "VNet integration needs a private DNS zone that this deployment cannot create."
      note "The DNS team has to create ONE of these and link it to $VNET_NAME, before the"
      note "server is created - nothing checks it later, the deployment just fails:"
      note "  private.postgres.database.azure.com                      (shared, record per server)"
      note "  $PG_SERVER.private.postgres.database.azure.com"
      note "Then set pgPrivateDnsZoneId in the generated file to its resource id."
      PG_FALLBACK=""
      ask_yn PG_FALLBACK "Use a private endpoint instead?" "yes"
      if [[ "$PG_FALLBACK" == "yes" ]]; then
        PG_MODE="privateEndpoint"
        DB_SUBNET=""; DB_SUBNET_ID=""
      else
        note "Keeping VNet integration. Without the zone id set, main.bicep falls back to a"
        note "private endpoint on its own rather than failing."
      fi
    elif [[ -n "$PG_ZONE_ID" ]]; then
      good "Using the zone already recorded: ${PG_ZONE_ID##*/}"
    fi
  else
    PG_MODE="privateEndpoint"
  fi

  if [[ "$PG_MODE" == "privateEndpoint" ]]; then
    note "Private endpoints are NICs - at most three of them - and need a subnet with"
    note "privateEndpointNetworkPolicies disabled. Blank puts them with the host, which is"
    note "usually right on a single-box build."
    ask PE_SUBNET "Subnet for the private endpoints (blank = the host subnet)" "$PE_SUBNET"
    [[ -n "$PE_SUBNET" ]] && PE_SUBNET_ID="$VNET_ID/subnets/$PE_SUBNET"
  fi

  # Only what was actually named. The role decides which checks apply, so the pe entry is
  # separate from host even though both hold endpoints.
  SUBNET_CHECKS=("host:$HOST_SUBNET")
  [[ -n "$DB_SUBNET" ]] && SUBNET_CHECKS+=("db:$DB_SUBNET")
  [[ -n "$PE_SUBNET" ]] && SUBNET_CHECKS+=("pe:$PE_SUBNET")

  if [[ "$AZ_OK" == "yes" ]]; then
    say "   Checking the subnets..."
    for pair in "${SUBNET_CHECKS[@]}"; do
      role="${pair%%:*}"; sn="${pair#*:}"
      if ! info="$(az network vnet subnet show -g "$NET_RG" --vnet-name "$VNET_NAME" -n "$sn" \
            --query '{prefix:addressPrefix, del:delegations[].serviceName, pe:privateEndpointNetworkPolicies, rt:routeTable.id, nsg:networkSecurityGroup.id}' \
            -o json 2>/dev/null)"; then
        bad "$sn: cannot read it. Wrong name, or no permission on the VNet."
        continue
      fi
      # Every `|| true` here is load-bearing. A subnet with no route table answers with
      # `"rt": null`, grep finds nothing and exits 1, and under `set -o pipefail` that
      # ends the script - so the warning written for exactly that case could never be
      # reached. Absent is an answer, not an error.
      prefix=$(echo "$info" | grep -o '"prefix": *"[^"]*"' | cut -d'"' -f4 || true)
      del=$(echo    "$info" | grep -o 'flexibleServers' | head -1 || true)
      pe=$(echo     "$info" | grep -o '"pe": *"[^"]*"' | cut -d'"' -f4 || true)
      rt=$(echo     "$info" | grep -o '"rt": *"[^"]*"' | cut -d'"' -f4 || true)
      nsg=$(echo    "$info" | grep -o '"nsg": *"[^"]*"' | cut -d'"' -f4 || true)
      good "$sn is $prefix"
      # Kept, not just printed: it is what makes the host address answerable below.
      [[ "$role" == "host" ]] && HOST_SUBNET_PREFIX="$prefix"
      [[ -n "$rt"  ]] && note "    route table attached - egress is the platform's" \
                      || warn "   no route table: this subnet egresses straight to the internet"
      [[ -n "$nsg" ]] && note "    NSG attached - rules for 8089/8443/8446 and 22/5001 must be requested there" \
                      || warn "   no NSG on $sn"
      if [[ "$role" == "db" ]]; then
        # Verifies the mode already chosen; it does not choose it. Inferring the mode from
        # the delegation meant a subnet that happened to be delegated silently overrode
        # the answer, and a subnet that was not silently downgraded it.
        if [[ -n "$del" ]]; then
          good "    delegated to Microsoft.DBforPostgreSQL/flexibleServers"
        else
          bad "    NOT delegated to flexibleServers, so the server cannot go in it"
          note "    Delegation is the subnet owner's to add, and the subnet must hold"
          note "    nothing but flexible servers:"
          note "      az network vnet subnet update -g $NET_RG --vnet-name $VNET_NAME -n $sn \\"
          note "        --delegations Microsoft.DBforPostgreSQL/flexibleServers"
          PG_DOWNGRADE=""
          ask_yn PG_DOWNGRADE "Use a private endpoint instead?" "yes"
          if [[ "$PG_DOWNGRADE" == "yes" ]]; then
            PG_MODE="privateEndpoint"
            DB_SUBNET=""; DB_SUBNET_ID=""
            note "    Switched to a private endpoint. It will go in $HOST_SUBNET."
          fi
        fi
      elif [[ "$role" == "host" && -n "$PE_SUBNET" ]]; then
        # Endpoints are going somewhere else, so this subnet only has to hold a NIC.
        :
      else
        if [[ "$pe" == "Disabled" ]]; then
          good "    privateEndpointNetworkPolicies disabled - can hold private endpoints"
        else
          bad "    privateEndpointNetworkPolicies is '$pe' - endpoint creation WILL fail"
          note "    Fix: az network vnet subnet update -g $NET_RG --vnet-name $VNET_NAME -n $sn \\"
          note "           --disable-private-endpoint-network-policies true"
        fi
      fi
    done
  elif [[ -n "$DB_SUBNET" ]]; then
    # No az to check with, so ask. A "no" here is the same downgrade the check above does.
    ask_yn DB_DELEGATED "Is $DB_SUBNET delegated to Microsoft.DBforPostgreSQL/flexibleServers?" "yes"
    if [[ "$DB_DELEGATED" != "yes" ]]; then
      warn "Then the server cannot go in it - using a private endpoint instead."
      PG_MODE="privateEndpoint"
      DB_SUBNET=""; DB_SUBNET_ID=""
    fi
  fi

  ask_host_ip_mode
  if [[ "$HOST_ALLOC" == "static" ]]; then
    # .configure.answers is reused across runs, and an address from a DIFFERENT network is
    # the single most confusing thing it can offer back: 192.168.1.70 is right for a VNet
    # this template creates and meaningless in somebody else's 10.x spoke. So a remembered
    # answer only survives if it is actually inside the subnet just inspected.
    if [[ -n "${HOST_SUBNET_PREFIX:-}" && -n "${HOST_IP:-}" ]] && ! ip_in_cidr "$HOST_IP" "$HOST_SUBNET_PREFIX"; then
      note "Ignoring the remembered $HOST_IP - it is not inside $HOST_SUBNET_PREFIX."
      HOST_IP=""
    fi
    if [[ -z "${HOST_IP:-}" && -n "${HOST_SUBNET_PREFIX:-}" ]]; then
      HOST_IP="$(subnet_host "$HOST_SUBNET_PREFIX" 10)"
    fi
    ask HOST_IP "Static address for the TAK host" "${HOST_IP:-}"
    while :; do
      if ! valid_ip "$HOST_IP"; then
        bad "That is not an IPv4 address."
      elif [[ -n "${HOST_SUBNET_PREFIX:-}" ]] && ! ip_in_cidr "$HOST_IP" "$HOST_SUBNET_PREFIX"; then
        bad "$HOST_IP is not inside $HOST_SUBNET_PREFIX, so the NIC cannot take it."
        note "Pick an address in $HOST_SUBNET_PREFIX. Azure reserves the first four and the last."
      else
        break
      fi
      ask HOST_IP "Static address for the TAK host" ""
    done
    if [[ "$AZ_OK" == "yes" ]]; then
      avail="$(az network vnet check-ip-address -g "$NET_RG" -n "$VNET_NAME" --ip-address "$HOST_IP" \
               --query available -o tsv 2>/dev/null || echo unknown)"
      case "$avail" in
        true)  good "$HOST_IP is free." ;;
        false) bad  "$HOST_IP is already in use." ;;
        *)     warn "Could not check whether $HOST_IP is free." ;;
      esac
    fi
  else
    note "No address to pick, and nothing to clear with IPAM. deploy.sh prints the address"
    note "Azure assigned once the deployment finishes."
  fi
else
  ask VNET_PREFIX  "VNet address space" "${VNET_PREFIX:-192.168.1.0/24}"
  while ! valid_cidr "$VNET_PREFIX"; do note "Expected CIDR, e.g. 192.168.1.0/24."; ask VNET_PREFIX "VNet address space" ""; done
  ask HOSTS_PREFIX "Host subnet" "${HOSTS_PREFIX:-192.168.1.64/27}"
  ask PG_PREFIX    "Database subnet (delegated)" "${PG_PREFIX:-192.168.1.96/28}"
  ask PE_PREFIX    "Private endpoint subnet" "${PE_PREFIX:-192.168.1.112/28}"
  ask_host_ip_mode
  if [[ "$HOST_ALLOC" == "static" ]]; then
    HOST_IP="${HOST_IP:-$(subnet_host "$HOSTS_PREFIX" 6)}"
    ask HOST_IP    "Static address for the first TAK host" "${HOST_IP:-192.168.1.70}"
    while :; do
      if ! valid_ip "$HOST_IP"; then
        bad "That is not an IPv4 address."
      elif ! ip_in_cidr "$HOST_IP" "$HOSTS_PREFIX"; then
        bad "$HOST_IP is not inside the host subnet $HOSTS_PREFIX."
        note "Azure reserves the first four addresses of every subnet and the last one."
      else
        break
      fi
      ask HOST_IP "Static address for the first TAK host" ""
    done
  else
    note "No address to pick. deploy.sh prints what Azure assigned."
  fi
  PG_MODE="vnetInjection"
  warn "Clear the whole VNet range with IPAM before deploying. Resizing a subnet that has"
  warn "resources in it is the expensive kind of mistake."
fi

HOST_IP="${HOST_IP:-}"
IP2=""; IP3=""
[[ "$HOST_ALLOC" == "static" ]] && { IP2="$(next_ip "$HOST_IP" 1)"; IP3="$(next_ip "$HOST_IP" 2)"; }
if [[ "$HOST_COUNT" == "3" ]]; then
  # Three hosts are always static, so IP2/IP3 are populated by here. The host subnet is
  # what they have to fit inside, and next_ip only knows about the last octet - so .70 in
  # a /27 that ends at .95 looks fine to it and is not.
  HOST_CIDR="${HOST_SUBNET_PREFIX:-${HOSTS_PREFIX:-}}"
  if [[ -z "$IP2" || -z "$IP3" ]]; then
    bad "$HOST_IP leaves no room for two more consecutive addresses."
    exit 1
  fi
  if [[ -n "$HOST_CIDR" ]]; then
    for ip in "$IP2" "$IP3"; do
      if ! ip_in_cidr "$ip" "$HOST_CIDR"; then
        bad "A three-host build needs $HOST_IP, $IP2 and $IP3, and $ip is outside $HOST_CIDR."
        note "Move the first host lower in the subnet, or widen it."
        exit 1
      fi
    done
  fi
fi

# --- front door ---------------------------------------------------------------

say "4. How do field devices reach it?"
ask_choice INGRESS "Device path:" \
  "direct - devices can route to this subnet" \
  "privatelink - devices arrive through a Private Link Service"
ENABLE_PLS="false"; ENABLE_LB="false"
if [[ "$INGRESS" == privatelink* ]]; then
  ENABLE_PLS="true"; ENABLE_LB="true"
  note "A Private Link Service needs a Standard load balancer frontend, so the internal LB"
  note "is built too, even for one host."
fi
[[ "$CLUSTER_MODE" == "true" ]] && ENABLE_LB="true"

say "5. Service name"

# The host part is <project>-<env>, already answered above. The domain is the one thing
# nothing can derive, so it is asked for rather than defaulted - a wrong default here
# ends up in a certificate SAN and in every enrolment package.
#
# The tenant's own default domain is shown as a hint when az can see it: it names the
# right organisation even though .onmicrosoft.com is almost never the right zone.
if [[ -z "${DNS_DOMAIN:-}" && "$AZ_OK" == "yes" ]]; then
  TENANT_DOMAIN="$(az account show --query tenantDefaultDomain -o tsv 2>/dev/null || true)"
  if [[ -n "$TENANT_DOMAIN" && "$TENANT_DOMAIN" != "None" ]]; then
    note "This tenant is $TENANT_DOMAIN. The zone is normally a domain you own publicly"
    note "instead, so that a publicly trusted certificate stays an option."
  fi
fi
ask DNS_DOMAIN "DNS domain the service lives under" "${DNS_DOMAIN:-}"
while [[ "$DNS_DOMAIN" != *.* ]]; do
  note "Expected a domain, e.g. example.com."
  ask DNS_DOMAIN "DNS domain the service lives under" ""
done
FQDN="${FQDN:-${PROJECT,,}-${ENV_CODE,,}.${DNS_DOMAIN}}"
ask FQDN "Service name devices connect to (also the certificate SAN)" "$FQDN"
say "5b. TAK CA"
ask_ca_subject

# --- database -------------------------------------------------------------------

say "6. Database"
ask PG_VERSION "PostgreSQL major version (18 for TAK 5.8)" "${PG_VERSION:-18}"

pg_size_help() {
  note "On Premium SSD you buy IOPS BY BUYING STORAGE. The size sets the provisioned rate:"
  note "    64 GiB -> 240 IOPS      256 GiB -> 1,100      1 TiB -> 5,000"
  note "   128 GiB -> 500 IOPS      512 GiB -> 2,300"
  note "The SKU caps it separately - a D4ds_v5 tops out at 6,400 - so on anything under"
  note "512 GiB the DISK is the limit, not the server."
  echo
  note "STORAGE ONLY GROWS. Azure does not support shrinking it, ever. Oversizing is a"
  note "permanent bill; undersizing is a resize you can do online. So undersize on purpose."
  echo
  note "At 95% full, or under 5 GiB free, the server switches itself to READ-ONLY. TAK"
  note "retention is off out of the box - nothing is ever deleted - so that is a when and"
  note "not an if. autoGrow is on, and a storage alert is still worth setting."
  echo
  note "Burstable is a CPU-CREDIT tier: baseline CPU most of the time, credits spent to go"
  note "above it. Run hot for long and the credits run out and the server can stop"
  note "answering. Microsoft documents it as not for production, not qualifying for 24/7"
  note "support, and possibly without root cause analysis. It also supports NEITHER high"
  note "availability NOR the built-in PgBouncer."
  echo
  note "Starting points, not measurements - real TAK load depends on client count, data"
  note "feeds and whether retention ever gets turned on:"
  note "            tier             SKU                storage         HA             backups"
  note "   DEV      Burstable        Standard_B2ms      64 GiB  (240)   Disabled       7 days"
  note "   QA       GeneralPurpose   Standard_D2ds_v5   128 GiB (500)   Disabled       7 days"
  note "   PROD     GeneralPurpose   Standard_D4ds_v5   512 GiB (2300)  ZoneRedundant  35 days"
  echo
  note "QA on Burstable is a trap worth naming: it is where you measure, and a number taken"
  note "after the credits ran out is not a number."
  echo
  note "One thing the check below cannot do: tell you whether a SKU is sold with a given"
  note "server version. The catalogue lists SKUs per tier and versions separately, with"
  note "nothing joining them, so it checks what IS knowable - that the region sells the"
  note "tier, the SKU and the version, and that the tier carries the SKU."
  echo
  note "Which leaves SkuNotAvailable possible at create time anyway. It is also what Azure"
  note "returns when a region is temporarily out of a size, which no catalogue describes -"
  note "so that refusal is not necessarily permanent, and retrying is a fair first move."
}

# Sized from the environment code answered in section 2, because that is the one thing that
# actually predicts the answer. Every value stays editable.
PG_SIZE_DEV="dev - Burstable B2ms, 64 GiB, no HA, 7-day backups"
PG_SIZE_QA="qa - General Purpose D2ds_v5, 128 GiB, no HA, 7-day backups"
PG_SIZE_PROD="prod - General Purpose D4ds_v5, 512 GiB, zone-redundant HA, 35-day backups"
# ask_choice offers the variable's current value as the default, so pre-setting it IS how
# a default is expressed. An answer already in .configure.answers wins over the suggestion.
case "${ENV_CODE^^}" in
  PROD|PRD)                        PG_SIZE="${PG_SIZE:-$PG_SIZE_PROD}" ;;
  QA|TEST|TST|UAT|STAGE|STG)       PG_SIZE="${PG_SIZE:-$PG_SIZE_QA}" ;;
  *)                               PG_SIZE="${PG_SIZE:-$PG_SIZE_DEV}" ;;
esac
# Asked in a loop because the answer can turn out not to exist. A region sells tiers,
# versions and SKUs as a nested catalogue, not three independent lists: canadacentral
# lists Standard_B2ms and lists PostgreSQL 18 and does not offer the pair. ARM only says
# so during the create, after the VM, the disk and the storage account are already built.
while :; do
  note "The suggestion below follows ${ENV_CODE^^}. Override it freely - but read '?' first if"
  note "the storage number looks arbitrary, because it is the one answer you cannot walk back."
  ask_explained PG_SIZE "Database size" pg_size_help \
    "$PG_SIZE_DEV" \
    "$PG_SIZE_QA" \
    "$PG_SIZE_PROD" \
    "custom - type each value"

  case "${PG_SIZE%% *}" in
    dev)  PG_SKU="Standard_B2ms";    PG_TIER="Burstable";      PG_STORAGE=64;  PG_HA_MODE="Disabled";      PG_BACKUP=7 ;;
    qa)   PG_SKU="Standard_D2ds_v5"; PG_TIER="GeneralPurpose"; PG_STORAGE=128; PG_HA_MODE="Disabled";      PG_BACKUP=7 ;;
    prod) PG_SKU="Standard_D4ds_v5"; PG_TIER="GeneralPurpose"; PG_STORAGE=512; PG_HA_MODE="ZoneRedundant"; PG_BACKUP=35 ;;
    *)
      ask PG_SKU "SKU name (Standard_B2ms, Standard_D2ds_v5, Standard_D4ds_v5, ...)" "${PG_SKU:-Standard_D4ds_v5}"
      ask_choice PG_TIER_CHOICE "Tier - must match the SKU:" \
        "GeneralPurpose - balanced, what production wants" \
        "Burstable - credit-based, DEV and QA only, no HA and no PgBouncer" \
        "MemoryOptimized - more RAM per vCore"
      PG_TIER="${PG_TIER_CHOICE%% *}"
      ask PG_STORAGE "Storage GiB - 32/64/128/256/512/1024/2048/4096, GROWS ONLY" "${PG_STORAGE:-512}"
      # A case rather than grep against a here-string of values. The here-string carried
      # its own indentation into the data, so the moment this block was re-indented every
      # size except the first stopped matching and the prompt rejected valid answers.
      while :; do
        case "$PG_STORAGE" in
          32|64|128|256|512|1024|2048|4096) break ;;
        esac
        bad "$PG_STORAGE is not an allowed Premium SSD size."
        ask PG_STORAGE "Storage GiB - 32/64/128/256/512/1024/2048/4096" ""
      done
      ask_choice PG_HA "Database high availability:" \
        "Disabled - cheapest; managed maintenance is a short outage" \
        "ZoneRedundant - doubles compute cost; maintenance becomes a failover" \
        "SameZone - standby in the same zone"
      PG_HA_MODE="${PG_HA%% *}"
      ask PG_BACKUP "Backup retention days (7-35)" "${PG_BACKUP:-35}"
      while (( PG_BACKUP < 7 || PG_BACKUP > 35 )) 2>/dev/null; do
        bad "Azure allows 7 to 35 days."
        ask PG_BACKUP "Backup retention days (7-35)" ""
      done
      ;;
  esac

  # Fail here, in a second, rather than twenty minutes into a deployment. See
  # pg_sku_available: rc 2 is "could not tell", which must not read as a refusal.
  PG_SKU_RC=0
  pg_sku_available "$LOCATION" "$PG_TIER" "$PG_SKU" "$PG_VERSION" || PG_SKU_RC=$?
  case "$PG_SKU_RC" in
    0) if [[ "$PG_SKU_REASON" == "tier-only" ]]; then
         # The catalogue carries SKUs per tier and versions separately, with nothing
         # joining them, so claiming the three were checked together would overstate it.
         good "$LOCATION offers $PG_SKU on the $PG_TIER tier."
         note "Its catalogue does not pair tiers with server versions, so PostgreSQL"
         note "$PG_VERSION on $PG_TIER was NOT verified - only that both exist here."
       else
         good "$LOCATION offers $PG_SKU ($PG_TIER) on PostgreSQL $PG_VERSION."
       fi
       break ;;
    2) # Not a refusal: the query did not answer. pg_sku_report says which kind of
       # not-answering it was, because "no az" and "the response shape moved" need
       # different things from you.
       pg_sku_report "$LOCATION" "$PG_TIER" "$PG_SKU" "$PG_VERSION"
       break ;;
    *) pg_sku_report "$LOCATION" "$PG_TIER" "$PG_SKU" "$PG_VERSION"
       echo
       # Move the default off the answer that just failed. Clearing it outright would
       # fall back to the FIRST option, which is the dev one - so declining and pressing
       # enter would re-pick the refusal it just reported.
       case "${PG_SIZE%% *}" in
         dev) PG_SIZE="$PG_SIZE_QA" ;;
         qa)  PG_SIZE="$PG_SIZE_PROD" ;;
         *)   PG_SIZE="$PG_SIZE_QA" ;;
       esac
       PG_RETRY=""
       ask_yn PG_RETRY "Choose a different database size?" "yes"
       if [[ "$PG_RETRY" != "yes" ]]; then
         warn "Keeping $PG_SKU on $PG_VERSION. The deployment will fail at the database"
         warn "with SkuNotAvailable, after the rest of the estate has been built."
         break
       fi
       ;;
  esac
done

# Burstable has no standby to fail over to, and asking for one fails the deployment rather
# than being ignored. main.bicep forces this too; saying it here means nobody has to read a
# validation error to find out.
if [[ "$PG_TIER" == "Burstable" && "$PG_HA_MODE" != "Disabled" ]]; then
  warn "Burstable does not support high availability - HA set to Disabled."
  PG_HA_MODE="Disabled"
fi
good "Database: $PG_TIER $PG_SKU, ${PG_STORAGE} GiB, HA $PG_HA_MODE, ${PG_BACKUP}-day backups."
if [[ "$PG_TIER" == "Burstable" ]]; then
  note "Burstable is not a production tier - no 24/7 support entitlement, and sustained CPU"
  note "exhausts the credits. Watch 'CPU Credits Remaining' if you keep it."
fi
# Composed from the answers above - <org><project>admin - rather than being a constant.
# Flexible Server also rejects a handful of logins outright, late, with a validation
# error that does not name the parameter: azure_superuser, azure_pg_admin, admin,
# administrator, root, guest, public, and anything starting pg_. The password must not
# contain the login either, which is the other reason to know it before deploy time.
PG_ADMIN="${PG_ADMIN:-${ORG,,}${PROJECT,,}admin}"
ask PG_ADMIN "Database administrator login" "$PG_ADMIN"
while :; do
  case "${PG_ADMIN,,}" in
    azure_superuser|azure_pg_admin|admin|administrator|root|guest|public|pg_*)
      bad "$PG_ADMIN is a login Flexible Server reserves - it fails at server creation." ;;
    "")
      bad "The administrator login cannot be empty." ;;
    *)
      break ;;
  esac
  ask PG_ADMIN "Database administrator login" ""
done

# --- host -------------------------------------------------------------------

say "6b. Secrets and backup"

# Both of these were hardcoded true, and on a single-box build nothing reads either of
# them. Each costs a private endpoint (about USD 7-8 a month) and, where private DNS is
# central, a record request - so they are worth a question rather than an assumption.
key_vault_help() {
  say "How to decide about Key Vault"
  note "What writes to it today: deploy.sh, once, storing the database password as"
  note "tak-pg-admin after a successful deployment."
  note "What reads from it: on a cluster, each host's managed identity fetches the"
  note "cluster SSH key - that is what lets any host bootstrap the others. On a single"
  note "box, nothing."
  echo
  note "Ansible reads its secrets from ansible/inventory/group_vars/all/99-vault.yml, which"
  note "./provision.sh secrets creates. So on a single box the Key Vault holds a second copy"
  note "of a secret that is read from somewhere else."
  echo
  note "yes - you want the database password, console password and PKI keypair in a"
  note "      managed store: RBAC, audit and rotation, which an ansible-vault file on"
  note "      somebody's laptop has none of. Costs one private endpoint."
  note "no  - 99-vault.yml is the single secret store. One place to look, one thing to"
  note "      protect. deploy.sh skips the Key Vault write by itself."
  echo
  note "Required either way on a cluster build, so this question is not asked there."
}

if [[ "$CLUSTER_MODE" == "true" ]]; then
  ENABLE_KV="true"
  note "Key Vault: required by the cluster build - the hosts fetch the cluster SSH key"
  note "from it, so no host has to be special."
else
  ask_explained KV_CHOICE "Create a Key Vault for the database and PKI secrets?" key_vault_help \
    "no - keep secrets in the ansible-vault file only (nothing reads the vault here)" \
    "yes - managed store with RBAC, audit and rotation (adds a private endpoint)"
  ENABLE_KV="false"
  [[ "$KV_CHOICE" == yes* ]] && ENABLE_KV="true"
fi

blob_help() {
  say "How to decide about the blob endpoint"
  note "The storage account is created either way: it holds the takcerts file share,"
  note "which Ansible mounts over /opt/tak/certs/files. That share is not optional - it"
  note "is the off-box copy of the CA and server keypair, and infra-TAK's own deploy path"
  note "runs rm -rf on that directory before regenerating."
  echo
  note "The blob endpoint is a SECOND private endpoint on the same account, intended for"
  note "backing up CA material as blobs. Nothing in this repo uses it - no role, no"
  note "playbook, no script. It is a hook for a backup job that does not exist yet."
  echo
  note "yes - you have, or are about to write, something that puts CA backups in blob"
  note "      storage from inside the VNet."
  note "no  - the file share is the off-box copy. Saves an endpoint and a DNS record."
}

ask_explained BLOB_CHOICE "Create the blob private endpoint as well?" blob_help \
  "no - the takcerts file share is the off-box copy (nothing here uses blob)" \
  "yes - I have a backup job that writes CA material to blob storage"
ENABLE_BLOB="false"
[[ "$BLOB_CHOICE" == yes* ]] && ENABLE_BLOB="true"

# A cluster runs its operations on the coordinator, with the infra-TAK console's Cluster
# operations page there (ansible/cluster-ops.yml). The default is the management prefix the
# NSG rules use (mgmtSourcePrefix below).
CONSOLE_ALLOW_YAML=""
if [[ "$CLUSTER_MODE" == true ]]; then
  say "6c. Cluster operations"
  note "The coordinator is the cluster's management VM: cluster operations and infra-TAK's"
  note "console for them run there, with Nuthatch watching the hosts. Application monitoring"
  note "on Azure is Application Insights, not Grafana, so there is no observability VM to ask about."
  ask_console_access "10.0.0.0/8"
  note ""
  ask_server_cert_signer
  note ""
  ask_cluster_plugins
  note ""
  ask_cluster_user_store
  note ""
  ask_infratak_source
else
  SERVER_CERT_SIGNER=""; TAK_PLUGINS=no; USER_STORE='file'
  INFRATAK_REPO=""; INFRATAK_REF=""; INFRATAK_VERSION_STR=""
fi

say "7. Host"

vm_size_help() {
  note "This is the one sizing answer you CAN walk back. Resizing is deallocate, resize,"
  note "start - a few minutes down, no data moved, nothing recreated. Database storage and"
  note "the data disk only ever grow; the VM goes both ways. So start small on purpose."
  echo
  note "What the host actually runs: TAK Server's JVM, Docker, Caddy and the infra-TAK"
  note "console. The database is NOT on this box - it is the managed server - which is why"
  note "this is smaller than a TAK sizing guide assuming Postgres alongside."
  echo
  note "            size               vCPU/RAM      uncached disk      for"
  note "   DEV      Standard_D2s_v5    2 / 8 GiB     3,750 /  85 MBps   a handful of devices, build and test"
  note "   QA       Standard_D8s_v5    8 / 32 GiB   12,800 / 290 MBps   measure on what prod runs"
  note "   PROD     Standard_D8s_v5    8 / 32 GiB   12,800 / 290 MBps   ~200 devices"
  echo
  note "D2s_v5 is the smallest size that still meets the constraints below, and it is the"
  note "DEV default. What you give up: TAK's JVM plus Docker plus Caddy in 8 GiB leaves"
  note "very little for the page cache, so do not read performance numbers off it - under"
  note "real device load it will swap before it saturates anything. Set the JVM heap"
  note "deliberately rather than letting it default to a quarter of RAM."
  note "Standard_D4s_v5 (4 / 16 GiB) is the step up if the box feels tight, and resizing is"
  note "a reboot, so starting here costs nothing but a few minutes if you were wrong."
  echo
  note "Constraints this template puts on the answer, all met by the D*s_v5 family:"
  note "  - Generation 2, because TrustedLaunch needs secure boot and a vTPM;"
  note "  - Premium SSD v2 support, for the data disk;"
  note "  - accelerated networking."
  note "Avoid the B-series here. Credit-based CPU under a JVM is the same trap as Burstable"
  note "under the database, with less warning when the credits run out."
  echo
  note "The uncached column is the VM's own disk ceiling. The data disk defaults to 3,000"
  note "IOPS and 125 MB/s - the amount Premium SSD v2 includes free - and both can be raised"
  note "on the live disk if the VM is resized. Only its capacity is permanent."
}

# Sized from the environment code answered in section 2, the same way the database is.
VM_SIZE_DEV="dev - Standard_D2s_v5 (2 vCPU, 8 GiB)"
VM_SIZE_QA="qa - Standard_D8s_v5 (8 vCPU, 32 GiB)"
VM_SIZE_PROD="prod - Standard_D8s_v5 (8 vCPU, 32 GiB)"
# VM_CHOICE carries the label; VM_SIZE stays the SKU, because that is what the parameter
# file and .configure.answers already hold.
case "${ENV_CODE^^}" in
  PROD|PRD)                  VM_CHOICE="${VM_CHOICE:-$VM_SIZE_PROD}" ;;
  QA|TEST|TST|UAT|STAGE|STG) VM_CHOICE="${VM_CHOICE:-$VM_SIZE_QA}" ;;
  *)                         VM_CHOICE="${VM_CHOICE:-$VM_SIZE_DEV}" ;;
esac
note "The suggestion below follows ${ENV_CODE^^}. Unlike the storage answers, this one is"
note "reversible - resizing a VM is a reboot."
ask_explained VM_CHOICE "VM size" vm_size_help \
  "$VM_SIZE_DEV" \
  "dev-plus - Standard_D4s_v5 (4 vCPU, 16 GiB)" \
  "$VM_SIZE_QA" \
  "$VM_SIZE_PROD" \
  "custom - type the SKU"

case "${VM_CHOICE%% *}" in
  dev)      VM_SIZE="Standard_D2s_v5" ;;
  dev-plus) VM_SIZE="Standard_D4s_v5" ;;
  qa)   VM_SIZE="Standard_D8s_v5" ;;
  prod) VM_SIZE="Standard_D8s_v5" ;;
  *)    ask VM_SIZE "VM size (Standard_D4s_v5, Standard_D8s_v5, ...)" "${VM_SIZE:-Standard_D8s_v5}" ;;
esac
# The VM login. It was only ever the template's default, so the one name nobody is asked
# about was the one that ends up in every ssh command. Azure refuses admin,
# administrator, root, test, user and guest on a Linux VM, at create time.
ADMIN_USER="${ADMIN_USER:-${PROJECT,,}admin}"
ask ADMIN_USER "Admin user on the VMs" "$ADMIN_USER"
while :; do
  case "${ADMIN_USER,,}" in
    admin|administrator|root|test|user|guest|"")
      bad "$ADMIN_USER is a username Azure refuses on a Linux VM." ;;
    *)
      break ;;
  esac
  ask ADMIN_USER "Admin user on the VMs" ""
done

# $HOME-relative, not a hardcoded path - but it used to name id_ed25519.pub and nothing
# else, which is wrong for anyone whose key is an ecdsa or rsa one. Offer the first key
# that actually exists, and fall back to the conventional name so the prompt is never
# blank.
if [[ -z "${SSH_KEY_FILE:-}" ]]; then
  for cand in "$HOME"/.ssh/id_ed25519.pub "$HOME"/.ssh/id_ecdsa.pub "$HOME"/.ssh/id_rsa.pub; do
    [[ -f "$cand" ]] && { SSH_KEY_FILE="$cand"; break; }
  done
  SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/.ssh/id_ed25519.pub}"
fi
ask SSH_KEY_FILE "Path to the admin SSH public key" "$SSH_KEY_FILE"
while [[ ! -f "$SSH_KEY_FILE" ]]; do
  bad "No such file: $SSH_KEY_FILE"
  ask SSH_KEY_FILE "Path to the admin SSH public key" ""
done
SSH_KEY="$(tr -d '\n' < "$SSH_KEY_FILE")"
case "$SSH_KEY" in
  ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*) good "Key looks well-formed." ;;
  *) bad "That does not look like an SSH public key - did you point at the private key?"; exit 1 ;;
esac

ask DOCKER_POOL "Docker address pool base (must be clear in IPAM, everywhere the host reaches)" \
  "${DOCKER_POOL:-10.41.0.0/16}"
while ! valid_cidr "$DOCKER_POOL"; do note "Expected CIDR."; ask DOCKER_POOL "Docker address pool base" ""; done

say "8. Egress"
if [[ "$USE_EXISTING" == "yes" ]]; then
  EGRESS="none"
  note "Routing belongs to whoever owns the VNet; egressMode is 'none' and no route table is made."
else
  # natGateway first on purpose. Azure retired default outbound access for new VNets on
  # 30 September 2025: a VM in a subnet created after that, with no public IP, no NAT gateway
  # and no load balancer outbound rule, has NO path to the internet. Not a slow one - none.
  # The install needs apt and the TAK download, so 'none' here is a non-working build unless
  # something outside this template provides egress.
  ask_choice EGRESS_CHOICE "Outbound path:" \
    "natGateway - NAT gateway in this VNet (the working default for a standalone build)" \
    "onprem - forced tunnel to your on-prem egress" \
    "firewall - Azure Firewall in this VNet" \
    "none - no egress created here"
  EGRESS="${EGRESS_CHOICE%% *}"
  if [[ "$EGRESS" == "none" ]]; then
    warn "A VNet created now gets no default outbound access - Azure retired it in"
    warn "September 2025. With no NAT gateway the host cannot reach apt or the TAK"
    warn "download, and the Ansible run fails on the first package."
    note "Only answer none if something outside this template carries egress (peering to a"
    note "hub that NATs, for instance)."
  fi
  ONPREM_NEXTHOP=""
  if [[ "$EGRESS" == "onprem" ]]; then
    note "Leave the next hop EMPTY if the firewalls are on-prem over ExpressRoute"
    note "(nextHopType VirtualNetworkGateway). Set it to the trust-side address if they are"
    note "a firewall appliance in Azure (nextHopType VirtualAppliance, needs hub peering)."
    ask ONPREM_NEXTHOP "Next hop address (blank for the gateway)" "${ONPREM_NEXTHOP:-}"
  fi
fi

# --- write --------------------------------------------------------------------

cat > "$STATE" <<STATEEOF
# Answers from the last ./configure.sh run. Delete to start clean.
SUBSCRIPTION='$SUBSCRIPTION'
RG='$RG'
CREATE_RG='${CREATE_RG:-no}'
LOCATION='$LOCATION'
ORG='$ORG'
ENV_CODE='$ENV_CODE'
PROJECT='$PROJECT'
REGION_CODE='$REGION_CODE'
NAME_PREFIX='$NAME_PREFIX'
BUILD='$BUILD'
NETMODE='$NETMODE'
NET_RG='${NET_RG:-}'
VNET_NAME='${VNET_NAME:-}'
HOST_SUBNET='${HOST_SUBNET:-}'
DB_SUBNET='${DB_SUBNET:-}'
PE_SUBNET='${PE_SUBNET:-}'
PG_ZONE_ID='${PG_ZONE_ID:-}'
VNET_PREFIX='${VNET_PREFIX:-}'
HOSTS_PREFIX='${HOSTS_PREFIX:-}'
PG_PREFIX='${PG_PREFIX:-}'
PE_PREFIX='${PE_PREFIX:-}'
HOST_IP='$HOST_IP'
HOST_ALLOC='$HOST_ALLOC'
HOST_ALLOC_CHOICE='${HOST_ALLOC_CHOICE:-}'
INGRESS='$INGRESS'
DNS_DOMAIN='$DNS_DOMAIN'
FQDN='$FQDN'
DNSMODE='$DNSMODE'
PG_VERSION='$PG_VERSION'
PG_SIZE='$PG_SIZE'
PG_SKU='$PG_SKU'
PG_TIER='$PG_TIER'
PG_STORAGE='$PG_STORAGE'
PG_BACKUP='$PG_BACKUP'
PG_HA='${PG_HA:-}'
PG_HA_MODE='$PG_HA_MODE'
PG_ADMIN='$PG_ADMIN'
KV_CHOICE='${KV_CHOICE:-}'
BLOB_CHOICE='${BLOB_CHOICE:-}'
VM_CHOICE='${VM_CHOICE:-}'
VM_SIZE='$VM_SIZE'
ADMIN_USER='$ADMIN_USER'
SSH_KEY_FILE='$SSH_KEY_FILE'
DOCKER_POOL='$DOCKER_POOL'
EGRESS_CHOICE='${EGRESS_CHOICE:-}'
ONPREM_NEXTHOP='${ONPREM_NEXTHOP:-}'
CONSOLE_ALLOW='${CONSOLE_ALLOW:-}'
INFRATAK_REPO='${INFRATAK_REPO:-}'
INFRATAK_REF='${INFRATAK_REF:-}'
INFRATAK_VERSION_STR='${INFRATAK_VERSION_STR:-}'
SERVER_CERT_SIGNER='${SERVER_CERT_SIGNER:-}'
TAK_PLUGINS='${TAK_PLUGINS:-no}'
USER_STORE='${USER_STORE:-file}'
CA_COUNTRY='${CA_COUNTRY:-}'
CA_STATE='${CA_STATE:-}'
CA_CITY='${CA_CITY:-}'
CA_ORG='${CA_ORG:-}'
CA_OU='${CA_OU:-}'
CA_ROOT_NAME='${CA_ROOT_NAME:-}'
CA_INT_NAME='${CA_INT_NAME:-}'
STATEEOF
chmod 600 "$STATE"

{
  echo "using 'main.bicep'"
  echo
  echo "// Generated by configure.sh on $(date -u '+%Y-%m-%d %H:%MZ'). Edit freely - this is"
  echo "// a normal parameter file. Re-running configure.sh overwrites it."
  echo
  echo "param location = '$LOCATION'"
  echo "param namePrefix = '$NAME_PREFIX'"
  echo "param clusterMode = $CLUSTER_MODE"
  echo
  if [[ "$USE_EXISTING" == "yes" ]]; then
    echo "// Subnets owned elsewhere: no VNet, subnets, NSGs or route table are created."
    echo "// The deploying identity needs Microsoft.Network/virtualNetworks/subnets/join/action"
    echo "// on both of them."
    echo "param existingHostSubnetId = '$HOST_SUBNET_ID'"
    if [[ -n "$DB_SUBNET_ID" ]]; then
      echo "param existingDbSubnetId = '$DB_SUBNET_ID'"
    else
      echo "// No existingDbSubnetId: the database is behind a private endpoint, so there is"
      echo "// no delegated subnet for it to live in."
    fi
    if [[ -n "$PE_SUBNET_ID" ]]; then
      echo "param existingPeSubnetId = '$PE_SUBNET_ID'"
    else
      echo "param existingPeSubnetId = ''   // empty = share the host subnet"
    fi
  else
    echo "param vnetAddressPrefix = '$VNET_PREFIX'"
    echo "param hostsSubnetPrefix = '$HOSTS_PREFIX'"
    echo "param pgSubnetPrefix = '$PG_PREFIX'"
    echo "param peSubnetPrefix = '$PE_PREFIX'"
  fi
  echo
  if [[ "$HOST_COUNT" == "1" ]]; then
    if [[ "$HOST_ALLOC" == "dynamic" ]]; then
      echo "// Azure assigns the address; the A record and cloud-init read it off the NIC."
      echo "// Released on deallocate, so a stop/start can come back on a different one."
      echo "param hostIpAllocation = 'dynamic'"
      echo "param hostCount = 1"
      echo "// hostPrivateIps deliberately not set - it would be read by nothing and would"
      echo "// read as the address the host has, which under dynamic allocation it does not."
    else
      echo "param hostIpAllocation = 'static'"
      echo "param hostPrivateIps = [ '$HOST_IP' ]"
    fi
    echo "param zones = [ '1' ]"
    echo "param enableCoordinator = false"
    echo "param enableServicesHost = false"
    echo "param enableAuthentikDb = false"
  else
    echo "// Three hosts across three zones, consecutive from the address you gave."
    echo "param hostPrivateIps = [ '$HOST_IP', '$IP2', '$IP3' ]"
    echo "param zones = [ '1', '2', '3' ]"
    echo "// The cluster's management VM: the console, cluster operations and Nuthatch. Every"
    echo "// cluster has one; Ansible refuses cluster_mode without it."
    echo "param enableCoordinator = true"
  fi
  echo
  echo "param enablePrivateLink = $ENABLE_PLS"
  echo "param enableLoadBalancer = $ENABLE_LB"
  echo
  echo "param privateZoneName = '$FQDN'"
  echo "param dnsRecordName = '@'"
  echo "param createPrivateDnsZone = $CREATE_ZONES"
  echo "param createPrivateDnsZones = $CREATE_ZONES"
  if [[ "$CREATE_ZONES" == "false" ]]; then
    echo "// Set these if the platform team hands over zone ids; the endpoints then register"
    echo "// themselves and no manual records are needed."
    echo "param vaultDnsZoneId = ''"
    echo "param fileDnsZoneId = ''"
    echo "param blobDnsZoneId = ''"
  fi
  echo
  echo "// PERMANENT at server creation - there is no conversion between the two modes."
  echo "param pgNetworkMode = '$PG_MODE'"
  # Only in injection mode. The two modes need DIFFERENTLY NAMED zones - injection wants
  # <server>.private.postgres.database.azure.com, an endpoint wants
  # privatelink.postgres.database.azure.com - and one parameter carries whichever the
  # chosen mode needs. Writing an injection zone id alongside privateEndpoint would put
  # the endpoint's A record in a zone nothing resolves against.
  if [[ -n "${PG_ZONE_ID:-}" && "$PG_MODE" == "vnetInjection" ]]; then
    echo "// An existing zone, reused rather than created: it must already be linked to the"
    echo "// VNet, because injection needs it resolvable before the server starts."
    echo "param pgPrivateDnsZoneId = '$PG_ZONE_ID'"
  elif [[ -n "${PG_ZONE_ID:-}" ]]; then
    echo "// A zone id was given, but the subnet is not delegated to flexibleServers, so the"
    echo "// database fell back to a private endpoint. That needs a privatelink.postgres"
    echo "// zone, not the injection zone named above, so it is deliberately not set here -"
    echo "// deploy.sh prints the endpoint address to request as an A record instead."
  fi
  echo "param postgresVersion = '$PG_VERSION'"
  echo "param pgHighAvailabilityMode = '$PG_HA_MODE'"
  echo "param pgSkuName = '$PG_SKU'"
  echo "param pgSkuTier = '$PG_TIER'"
  echo "param pgStorageSizeGb = $PG_STORAGE"
  echo "param pgBackupRetentionDays = $PG_BACKUP"
  echo "param pgAdminUsername = '$PG_ADMIN'"
  echo "// Read from the environment: a password passed as --parameters is visible in the"
  echo "// process list. deploy.sh refuses to deploy without it."
  echo "param pgAdminPassword = readEnvironmentVariable('TAK_PG_ADMIN_PASSWORD', '')"
  echo
  echo "param vmSize = '$VM_SIZE'"
  echo "param adminUsername = '$ADMIN_USER'"
  echo "param adminPublicKey = '$SSH_KEY'"
  echo
  echo "// Docker's defaults are 172.17.0.0/12. Any on-prem destination inside the pool is"
  echo "// silently unreachable from the host - the bridge route beats the default route."
  echo "param dockerPoolBase = '$DOCKER_POOL'"
  echo
  echo "param egressMode = '$EGRESS'"
  [[ "$EGRESS" == "onprem" ]] && echo "param onPremEgressNextHopIp = '${ONPREM_NEXTHOP:-}'"
  echo
  echo "// Only used for NSG rules, which are not created when the subnets belong to someone"
  echo "// else. Request 8089/8443/8446 from devices and 22/5001 from management on theirs."
  echo "param clientSourcePrefix = '10.0.0.0/8'"
  echo "param mgmtSourcePrefix = '10.0.0.0/8'"
  echo
  echo "param enableKeyVault = $ENABLE_KV"
  echo "param enableBlobEndpoint = $ENABLE_BLOB"
  echo "param enableAppInsights = false"
} > "$OUT"

say "Wrote $OUT"
# The Bicep's clusterMode and Ansible's cluster_mode must agree, and the name devices use is
# the certificate's.
set_site_var cluster_mode "$CLUSTER_MODE"
set_site_var tak_service_fqdn "\"$FQDN\""
write_ca_subject
if [[ "$CLUSTER_MODE" == true ]]; then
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
# Whatever preflight found: a standalone binary, or az's own managed copy.
read -r -a BICEP_CMD <<<"$(bicep_cmd)" || true
if (( ${#BICEP_CMD[@]} )); then
  # The two CLIs disagree about how the file is named. The standalone binary takes it
  # positionally; `az bicep build-params` requires --file and answers a positional
  # argument with "the following arguments are required: --file/-f".
  #
  # --stdout, which both accept, is deliberate over --outfile /dev/null: az on Windows is
  # a native binary, so /dev/null reaches it as a literal path rather than as the null
  # device, and discarding output is the shell's job anyway.
  if [[ "${BICEP_CMD[0]}" == "az" ]]; then
    BICEP_ARGS=(build-params --file "$OUT" --stdout)
  else
    BICEP_ARGS=(build-params "$OUT" --stdout)
  fi
  if "${BICEP_CMD[@]}" "${BICEP_ARGS[@]}" >/dev/null 2>/tmp/bicep.err; then
    good "It compiles."
  else
    bad "It does not compile:"; sed 's/^/    /' /tmp/bicep.err >&2; exit 1
  fi
fi

say "Next"

# The top-level ./configure.sh cd's here before handing over, so whoever reads these
# notes is standing where they started rather than here, and a bare ./deploy.sh does not
# exist from there. CONFIGURE_INVOKED_FROM is set by that script; $PWD covers being run
# directly.
RUN_FROM="${CONFIGURE_INVOKED_FROM:-$PWD}"
CMD_CD=""
if [[ "$RUN_FROM" != "$HERE" ]]; then
  REL="$(realpath --relative-to="$RUN_FROM" "$HERE" 2>/dev/null || true)"
  CMD_CD="cd ${REL:-$HERE} && "
fi

note "Dry run:   ${CMD_CD}./deploy.sh --what-if --params $OUT"
note "Deploy:    ${CMD_CD}./deploy.sh --params $OUT"
note "           It asks for the database password and waits until you have saved it."
note "           TAK_PG_ADMIN_PASSWORD in the environment skips the question, which is"
note "           the only form that works unattended."
[[ "$CREATE_ZONES" == "false" ]] && \
  note "Afterwards: hand the endpoint addresses deploy.sh prints to the DNS team,"
[[ "$CREATE_ZONES" == "false" ]] && \
  if [[ "$HOST_ALLOC" == "dynamic" ]]; then
  note "            plus an A record for $FQDN pointing at the host address deploy.sh"
  note "            prints - with dynamic allocation it is not known until then."
  else
  note "            plus an A record for $FQDN pointing at $HOST_IP."
  fi

# Everything deploy.sh needs has just been answered, so offer to run it rather than
# printing a command to retype from a directory you may not be in.
#
# Exactly one what-if runs on every path through here, which is the constraint that makes
# the question below a single choice rather than two in some order. deploy.sh runs a
# what-if before every create and waits for a yes in front of the list, so "deploy" does
# not skip the dry run - it is the dry run, followed by the decision.
#
# --what-if is the exception: asking for it explicitly makes the dry run the whole errand,
# so it runs and the script stops without asking anything.
run_what_if() {
  say "Running what-if"
  "$HERE/deploy.sh" --what-if --params "$OUT" || \
    warn "The what-if failed. Read it above before deploying."
}

# A dry run is read in order to decide, so the decision is offered straight after it -
# whether the dry run came from --what-if or from the menu below.
offer_deploy() {
  echo
  RUN_DEPLOY=""
  ask_yn RUN_DEPLOY "Deploy those changes now?" "no"
  if [[ "$RUN_DEPLOY" == "yes" ]]; then
    say "Handing over to deploy.sh"
    note "It runs the what-if once more and asks again before creating anything."
    exec "$HERE/deploy.sh" --params "$OUT"
  fi
  note "Not deployed. When ready: ./deploy.sh --params $OUT"
}

if [[ "$RUN_WHATIF" == "yes" ]]; then
  run_what_if
  offer_deploy
  exit 0
fi

# ONE question, because there was only ever one decision. Two yes/no questions meant an
# order, and any order read as the wrong one: ask about the dry run first and saying yes to
# both ran the same what-if twice; ask about deploying first and declining it to reach the
# dry run reads backwards, which is what it was.
#
# Worth knowing before choosing: deploying is not the unsafe answer. deploy.sh runs its own
# what-if, prints the same list, and waits for a yes before it creates anything. The
# difference between these two is whether you stop after reading the list or carry on.
echo
ask_choice NEXT_STEP "What now?" \
  "dry run - show what would be created, change nothing" \
  "deploy - show the same list, then ask before creating anything" \
  "nothing - I will run it myself"

case "${NEXT_STEP%% *}" in
  dry)
    run_what_if
    offer_deploy ;;
  deploy)
    # The password is not asked for here. deploy.sh asks, and will not deploy until it is
    # confirmed saved - one script owns the question, so it cannot be asked twice or lost
    # between two.
    say "Handing over to deploy.sh"
    note "It validates, shows the changes, and asks before creating anything."
    # exec: deploy.sh owns the terminal and its exit code from here on. There is nothing
    # left for this script to do, and nothing it should add after a deployment fails.
    exec "$HERE/deploy.sh" --params "$OUT" ;;
  *)
    note "Nothing run. The two commands are above." ;;
esac

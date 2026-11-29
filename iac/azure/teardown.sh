#!/usr/bin/env bash
# Delete what this deployment created, so the next run starts clean.
#
#   ./teardown.sh                 # print the plan and stop - the default
#   ./teardown.sh --yes           # delete, after typing the resource group name
#   ./teardown.sh --group         # delete the whole resource group instead
#   ./teardown.sh --keep-storage  # leave the certificate storage account alone
#
# WHY THIS IS NOT A FLAG ON deploy.sh: --destroy next to --what-if on a line you type
# twenty times a week is one keystroke from a deleted estate. It is a separate script,
# it prints before it acts, and it will not act without the group name typed out.
#
# WHAT IT SELECTS. Resources in the group tagged workload=tak-server, which main.bicep
# puts on everything it creates. That tag is why this can be safe: the subnets, the VNet
# and anybody else's database are not tagged by us and so cannot be selected. Resources
# Azure creates implicitly - the OS disk, mainly - carry no tags, so they are matched by
# name prefix within the group as a second pass.
#
# WHAT IT NEVER TOUCHES. Anything outside the resource group, by id check rather than by
# intent: a subnet join does not make the subnet ours, and the DB subnet in particular
# belongs to another team and holds another database.
set -euo pipefail

# Beside this script, not in the current directory. configure.sh writes the answers next
# to itself, so ./iac/azure/teardown.sh from the repo root found nothing and reported a
# missing SUBSCRIPTION - which reads like configure.sh was never run.
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd -- "$HERE"
if [[ -f .configure.answers ]]; then
  # shellcheck source=/dev/null
  source .configure.answers
fi

SUBSCRIPTION="${SUBSCRIPTION:-}"
RG="${RG:-}"
ASSUME_YES="no"
WHOLE_GROUP="no"
KEEP_STORAGE="no"
CONFIRMED=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y)       ASSUME_YES="yes" ;;
    --group)        WHOLE_GROUP="yes" ;;
    --keep-storage) KEEP_STORAGE="yes" ;;
    # For a pipeline: the group name that would otherwise be typed at the prompt.
    --confirm)      shift; CONFIRMED="${1:?--confirm needs the resource group name}" ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

for v in SUBSCRIPTION RG; do
  [[ -n "${!v}" ]] || { echo "$v is not set - run ./configure.sh, or set it in the environment." >&2; exit 2; }
done

# shellcheck source=../lib/ask.sh
source "$HERE/../lib/ask.sh"
# shellcheck source=./preflight.sh
source "$HERE/preflight.sh"

az_check --need-login || exit 1
az account set --subscription "$SUBSCRIPTION"

RG_ID="/subscriptions/$SUBSCRIPTION/resourceGroups/$RG"

if ! az group show -n "$RG" --output none 2>/dev/null; then
  good "$RG does not exist. Nothing to clean up."
  exit 0
fi

say "Resources in $RG"

# type<TAB>name<TAB>id, tagged ones first. --query on tags.workload rather than on the
# name, because the name prefix is also what the other team's resources might use.
#
# One listing, split locally, and a failure is fatal: with `|| true` a throttled or expired
# call left "theirs" empty, and --group then deleted the whole group, other teams included.
#
# Within the tak-server workload, the deployment tag (namePrefix) separates this
# deployment from another TAK deployment in the same group. Resources from before that tag
# existed have none and still count as ours.
if ! all_rows="$(az resource list -g "$RG" \
     --query "[].[type,name,id,tags.workload,tags.deployment]" -o tsv)"; then
  bad "Could not list the resources in $RG. Nothing deleted."
  exit 1
fi
MY_DEPLOYMENT="${NAME_PREFIX:-}"
ours="$(awk -F'\t' -v d="$MY_DEPLOYMENT" \
  '$4=="tak-server" && (d=="" || $5=="" || $5=="None" || $5==d) {print $1"\t"$2"\t"$3}' <<<"$all_rows")"
theirs="$(awk -F'\t' -v d="$MY_DEPLOYMENT" \
  '!($4=="tak-server" && (d=="" || $5=="" || $5=="None" || $5==d)) && $1!="" {print $1"\t"$2"\t"$3}' <<<"$all_rows")"

# Implicitly created and therefore untagged: the OS disk Azure makes for the VM. Matched
# by prefix, and only among the untagged, so a tagged resource is never counted twice.
PREFIX="${ORG:-}-${ENV_CODE:-}-${PROJECT:-}"
orphans=""
if [[ -n "$theirs" && "$PREFIX" != "--" ]]; then
  orphans="$(awk -F'\t' -v p="${PREFIX}-" 'index($2, p) == 1' <<<"$theirs" || true)"
  theirs="$(awk -F'\t' -v p="${PREFIX}-" 'index($2, p) != 1' <<<"$theirs" || true)"
fi

if [[ -z "$ours" && -z "$orphans" ]]; then
  good "Nothing here is tagged workload=tak-server, and nothing matches $PREFIX-."
  [[ -n "$theirs" ]] && { note "The group is not empty, but none of it is ours:"; awk '{printf "    %s  %s\n", $2, $1}' <<<"$theirs"; }
  exit 0
fi

# Deletion order. Azure refuses a resource another one still references, so this is not
# cosmetic: the VM holds the NIC and the disks, the NIC holds the public IP, a private
# endpoint holds its own NIC, and a private DNS zone cannot go while a link remains.
order_of() {
  case "$1" in
    Microsoft.Compute/virtualMachines)             echo 10 ;;
    Microsoft.Network/privateEndpoints)            echo 20 ;;
    Microsoft.Network/networkInterfaces)           echo 30 ;;
    Microsoft.Compute/disks)                       echo 40 ;;
    # The Private Link Service references the load balancer's frontend.
    Microsoft.Network/privateLinkServices)         echo 45 ;;
    Microsoft.Network/loadBalancers)               echo 50 ;;
    Microsoft.DBforPostgreSQL/flexibleServers)     echo 80 ;;
    Microsoft.Storage/storageAccounts)             echo 85 ;;
    Microsoft.KeyVault/vaults)                     echo 88 ;;
    # Links before zones: a zone cannot go while a link remains.
    Microsoft.Network/privateDnsZones/virtualNetworkLinks) echo 89 ;;
    Microsoft.Network/privateDnsZones*)            echo 90 ;;
    # The VNet before what its subnets reference - NAT gateway, NSG, route table - and
    # the NAT gateway before its public IP.
    Microsoft.Network/virtualNetworks)             echo 92 ;;
    Microsoft.Network/natGateways)                 echo 93 ;;
    Microsoft.Network/publicIPAddresses)           echo 94 ;;
    Microsoft.Network/networkSecurityGroups)       echo 95 ;;
    Microsoft.Network/routeTables)                 echo 96 ;;
    *)                                             echo 50 ;;
  esac
}

plan=""
while IFS=$'\t' read -r type name id; do
  [[ -n "$type" ]] || continue
  # The guard that makes the tag safe to trust: a tag can be copied onto a resource
  # elsewhere, an id cannot be faked into this group.
  [[ "$id" == "$RG_ID/"* ]] || { warn "skipping $name - outside $RG"; continue; }
  if [[ "$KEEP_STORAGE" == "yes" && "$type" == "Microsoft.Storage/storageAccounts" ]]; then
    note "keeping $name (--keep-storage)"
    continue
  fi
  plan+="$(order_of "$type")	$type	$name	$id"$'\n'
done <<<"$ours"$'\n'"$orphans"

plan="$(sort -n <<<"$plan" | sed '/^$/d')"
if [[ -z "$plan" ]]; then
  good "Nothing left to delete once the exclusions above are applied."
  exit 0
fi
count="$(grep -c '' <<<"$plan")"

note "To delete, in this order:"
awk -F'\t' '{printf "    %-46s %s\n", $3, $2}' <<<"$plan"
if [[ -n "$theirs" ]]; then
  echo
  note "Left alone - not tagged by this deployment:"
  awk -F'\t' '{printf "    %-46s %s\n", $2, $1}' <<<"$theirs"
fi

# Things that outlive their own deletion, and so decide whether the next run is actually
# clean. Said before the confirmation, not after.
say "What this does not undo"
note "- The database is gone with its data. Point-in-time restore goes with the server;"
note "  there is no recycle bin for Flexible Server."
note "- The certificate share goes with the storage account. If the TAK CA only exists"
note "  there, that is the CA. --keep-storage leaves it, and a rebuild reuses it."
note "- A Key Vault is SOFT deleted and its name stays reserved, so a rebuild fails on the"
note "  name unless it is purged. This purges it, which destroys the secrets outright -"
note "  unless purge protection is on (keyVaultPurgeProtection, the default). Then nobody"
note "  can purge it, and the name stays reserved for 90 days: rebuild with another"
note "  namePrefix, or recover the vault (az keyvault recover) before redeploying."
note "- DNS records somebody created by hand for the endpoint addresses stay behind,"
note "  pointing at addresses that will be reassigned. Ask for them to be removed."
note "- Nothing outside $RG is touched: not the VNet, not the subnets, not another"
note "  team's database in the delegated subnet."

if [[ "$ASSUME_YES" != "yes" ]]; then
  echo
  say "This was a dry run. Nothing has been deleted."
  note "To go ahead: ./teardown.sh --yes"
  exit 0
fi

# Typed in full, every time. --yes alone is not enough: the group name is the one thing
# that distinguishes "clear my dev estate" from "clear the wrong subscription's".
if [[ -z "$CONFIRMED" ]]; then
  if [[ ! -t 0 ]]; then
    bad "No terminal to confirm on. Pass --confirm $RG if you mean it."
    exit 2
  fi
  echo
  ask CONFIRMED "Type the resource group name to delete $count resources" ""
fi
if [[ "$CONFIRMED" != "$RG" ]]; then
  bad "That is not $RG. Nothing deleted."
  exit 2
fi

if [[ "$WHOLE_GROUP" == "yes" ]]; then
  if [[ -n "$theirs" ]]; then
    bad "Refusing --group: $RG holds resources this deployment did not create."
    note "Deleting the group would take them too. Run without --group."
    exit 2
  fi
  say "Deleting the resource group $RG"
  az group delete -n "$RG" --yes
  good "$RG deleted."
  exit 0
fi

say "Deleting $count resources"
failed=0
while IFS=$'\t' read -r _ type name id; do
  [[ -n "$id" ]] || continue
  printf '  %-46s ' "$name"
  case "$type" in
    Microsoft.KeyVault/vaults)
      # Soft delete is on by default and cannot be turned off, so a plain delete leaves
      # the name reserved and the next deployment fails on it.
      # With purge protection on, purge always fails - that is the point of it - so ask
      # first and report it as what it is rather than as a failure.
      pp="$(az keyvault show --name "$name" --resource-group "$RG" \
            --query properties.enablePurgeProtection -o tsv 2>/dev/null || true)"
      if ! az keyvault delete --name "$name" --resource-group "$RG" --output none 2>/dev/null; then
        printf '\033[31mFAILED\033[0m\n'; failed=$((failed+1))
      elif [[ "$pp" == "true" ]]; then
        printf '\033[33mdeleted, NOT purged (purge protection - name reserved 90 days)\033[0m\n'
      elif az keyvault purge --name "$name" --output none 2>/dev/null; then
        printf '\033[32mdeleted and purged\033[0m\n'
      else
        printf '\033[31mdeleted, purge FAILED\033[0m\n'; failed=$((failed+1))
      fi
      ;;
    *)
      if az resource delete --ids "$id" --output none 2>/dev/null; then
        printf '\033[32mdeleted\033[0m\n'
      else
        printf '\033[31mFAILED\033[0m\n'; failed=$((failed+1))
      fi
      ;;
  esac
done <<<"$plan"

echo
if (( failed )); then
  bad "$failed of $count could not be deleted."
  note "Usually something still references it. Run this again - the order is right, but a"
  note "resource Azure is still unwinding can refuse once and succeed a minute later."
  note "Anything that keeps refusing: az resource show --ids <id> --query properties"
  exit 1
fi

good "All $count deleted. $RG is empty of this deployment."
note "Next: ./deploy.sh --what-if --params main.generated.bicepparam"

#!/usr/bin/env bash
# Deploy the TAK infrastructure.
#
#   ./deploy.sh [--standalone|--cluster] [--what-if] [--create-rg|--no-create-rg] [--yes]
#               [--params FILE]
#   ./deploy.sh --destroy [...]   hands straight over to ./teardown.sh
#
# Every real deployment runs a what-if first, prints it, and waits for a yes. --what-if
# on its own prints the same thing and stops; --yes deploys without asking, which is the
# only form that works unattended.
#
# ./configure.sh builds a parameter file interactively, checking the subnets it is
# pointed at; pass the result with --params.
#
# --standalone builds its own VNet, its own DNS zones and a NAT gateway, referencing nothing
# outside the resource group. That is the parameter set for proving the build before putting
# it on a shared spoke, and it can be deleted and rebuilt without asking another team.
#
# Defaults to the basic single-box build into an existing spoke. Nothing network-side is
# created there: the subnets already exist in somebody else's resource group and the
# deploying identity needs Microsoft.Network/virtualNetworks/subnets/join/action on both
# of them.
#
# The database password comes from the environment, because the Key Vault that would hold
# it is created by this same deployment:
#
#   ./deploy.sh --what-if
#   TAK_PG_ADMIN_PASSWORD='...' ./deploy.sh
#
# A password passed as --parameters would sit in the process list for anyone on the box to
# read. A typed password is not deployed until you confirm you have saved it; after a
# successful deployment it also goes into the Key Vault, when the parameter file created
# one and you can reach it. The ansible-vault file is NOT written here: it belongs where
# the playbooks run, which is often not this machine - ../../provision.sh secrets.
set -euo pipefail

# Everything this script reaches for - the answers file, main.bicep, the parameter files -
# sits beside it. Run from anywhere else and each of those lands or looks in the wrong
# place: from the repo root it found no answers and reported a missing SUBSCRIPTION, which
# reads like configure.sh was never run, and it silently fell back to the EXAMPLE
# parameter file because the real one was not in the current directory either.
#
# So stand here rather than hoping the caller did, and remember where they were, because a
# --params they typed is relative to that and not to this.
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
INVOKED_FROM="$PWD"
cd -- "$HERE"

# configure.sh leaves its answers here; env vars still win.
if [[ -f .configure.answers ]]; then
  # shellcheck source=/dev/null
  source .configure.answers
fi

# No defaults for these two on purpose: a wrong subscription id deploys a working estate
# into somebody else's account. ./configure.sh asks and records both in .configure.answers.
SUBSCRIPTION="${SUBSCRIPTION:-}"
RG="${RG:-}"
LOCATION="${LOCATION:-canadacentral}"
# Prefer what configure.sh wrote. The old default was the EXAMPLE file, and running
# --what-if with no --params planned twelve resources against a subscription of all zeros
# without complaining, because what-if does not resolve cross-subscription references - it
# validates the template, not whether the ids exist. It read as a clean plan for the wrong
# estate. The example is still the fallback, but a real one wins.
if [[ -f main.generated.bicepparam ]]; then
  PARAMS="main.generated.bicepparam"
else
  PARAMS="main.basic.example.bicepparam"
fi
MODE="create"
# Whether to create the resource group when it is missing. configure.sh asks and records
# the answer here; --create-rg / --no-create-rg override it either way.
CREATE_RG="${CREATE_RG:-no}"
ASSUME_YES="no"
PARAMS_EXPLICIT="no"

while [[ $# -gt 0 ]]; do
  arg="$1"
  case "$arg" in
    # Deleting lives in its own script rather than behind a flag here: --destroy next to
    # --what-if on a line typed twenty times a week is one keystroke from a deleted
    # estate. This exists so that "the deploy script" is still the one thing to remember.
    --destroy)   shift; exec "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/teardown.sh" "$@" ;;
    --standalone) PARAMS="main.standalone.example.bicepparam" ;;
    --cluster)   PARAMS="main.cluster.example.bicepparam" ;;
    --params)    shift; PARAMS="${1:?--params needs a filename}"; PARAMS_EXPLICIT="yes" ;;
    --what-if)   MODE="what-if" ;;
    --create-rg)    CREATE_RG="yes" ;;
    --no-create-rg) CREATE_RG="no" ;;
    --yes|-y)       ASSUME_YES="yes" ;;
    # Retired with the ansible-vault write. Accepted so an old command line still runs.
    --vault|--no-vault) echo "note: $arg is ignored - the vault is now written by provision.sh secrets" >&2 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
  shift
done

# A --params the caller typed is relative to where they typed it, not to here.
if [[ "$PARAMS_EXPLICIT" == "yes" && "$PARAMS" != /* && ! -f "$PARAMS" && -f "$INVOKED_FROM/$PARAMS" ]]; then
  PARAMS="$INVOKED_FROM/$PARAMS"
fi
[[ -f "$PARAMS" ]] || { echo "no such parameter file: $PARAMS" >&2; exit 2; }

# The example files are de-identified, so the ids in them are PLACEHOLDERS rather than
# merely unfamiliar. Two different problems, handled differently.
#
# An all-zero subscription cannot work and what-if will NOT catch it: it plans happily
# against ids it never resolves, so the wrong estate reads as a clean plan. Refuse.
if grep -q '00000000-0000-0000-0000-000000000000' "$PARAMS" 2>/dev/null; then
  echo "$PARAMS still points at the example's placeholder subscription:" >&2
  grep -n '00000000-0000-0000-0000-000000000000' "$PARAMS" >&2
  echo >&2
  echo "That is the de-identified example, not a configuration. Run ./configure.sh to" >&2
  echo "build main.generated.bicepparam, or copy the example and fill in the real ids." >&2
  echo "Refusing rather than warning: a what-if against an all-zero subscription looks" >&2
  echo "clean, because what-if does not resolve ids outside this subscription." >&2
  exit 2
fi

# An ORG- name prefix, by contrast, deploys perfectly well - it just names every resource
# after nobody. The standalone example is meant to be runnable as-is, so this is a warning
# and not a refusal, and the what-if below shows the names before anything is created.
if grep -qE "^param namePrefix = 'ORG-" "$PARAMS" 2>/dev/null; then
  echo "Note: $PARAMS still has the example name prefix, so resources will be named" >&2
  echo "      ORG-DEV-TAK-CC-*. Set namePrefix, or use ./configure.sh, to name them yours." >&2
fi

for v in SUBSCRIPTION RG; do
  [[ -n "${!v}" ]] || { echo "$v is not set - run ./configure.sh, or set it in the environment." >&2; exit 2; }
done

# shellcheck source=../lib/ask.sh
source "$HERE/../lib/ask.sh"
# shellcheck source=./preflight.sh
source "$HERE/preflight.sh"

# Fatal here, unlike in configure.sh: without az and a current login there is nothing
# this script can do, and finding out from `az account set` means reading a stack trace
# instead of a sentence.
az_check --need-login || exit 1

az account set --subscription "$SUBSCRIPTION"

# The group has to exist before anything else is worth trying, and `az deployment group`
# fails on a missing one with a ResourceGroupNotFound that reads like a template problem.
# Creating is off unless asked for: groups are often pre-created for you under a platform
# team's naming and policy, and it needs Contributor on the subscription rather than on
# the group.
ensure_rg "$RG" "$LOCATION" "$CREATE_RG" "$ASSUME_YES" || exit 1

# The administrator password: the environment, or the person at the keyboard.
#
# It used to be the environment or nothing, which made running deploy.sh directly - what
# you do after hand-editing a parameter file - a matter of reading an error to find out it
# wanted an environment variable.
PW_SOURCE="environment"
if [[ "$MODE" == "create" && -z "${TAK_PG_ADMIN_PASSWORD:-}" ]]; then
  if [[ -t 0 ]]; then
    PW_SOURCE="typed"
    echo
    note "The database administrator password is needed now. It is passed to Azure in the"
    note "environment, never on this script's command line, where the process list would"
    note "show it to anyone on this machine."
    note "If the server already exists, give its CURRENT password: a different one here"
    note "resets it, and anything already using the old one stops connecting."
    while :; do
      _ask_read_secret TAK_PG_ADMIN_PASSWORD "Password for ${PG_ADMIN:-the database admin}: "
      if ! valid_pg_password "$TAK_PG_ADMIN_PASSWORD" "${PG_ADMIN:-}"; then
        bad "Flexible Server will reject that, at server creation, twenty minutes in."
        note "8-128 characters, three of lower/upper/digit/symbol, and it must not contain"
        note "the administrator login."
        continue
      fi
      _ask_read_secret _PW_AGAIN "Again: "
      [[ "$TAK_PG_ADMIN_PASSWORD" == "$_PW_AGAIN" ]] && { unset _PW_AGAIN; break; }
      unset _PW_AGAIN
      bad "Those do not match."
    done
  else
    bad "No database password, and no terminal to ask on."
    note "Set it in the environment, or run this attached to a terminal:"
    note "  TAK_PG_ADMIN_PASSWORD='...' $0 --params $PARAMS"
    exit 2
  fi
fi
export TAK_PG_ADMIN_PASSWORD="${TAK_PG_ADMIN_PASSWORD:-}"

# Before the deployment, deliberately. Azure never shows the admin password back, and a
# password typed here exists nowhere else - so it is not deployed until you say it is
# saved. This used to offer to write it into 99-vault.yml instead, which only worked when
# this machine also ran the playbooks with ansible-vault installed. From Git Bash on
# Windows it could never work, and it failed as a warning, leaving the password recorded
# nowhere. A question you have to answer cannot fail quietly.
if [[ "$MODE" == "create" && "$PW_SOURCE" == "typed" ]]; then
  echo
  warn "Save this password now - in your password manager, as the database admin for $RG."
  note "Azure will not show it again. The playbooks need it later: ./provision.sh secrets"
  note "asks for it when it creates the vault, on the machine where Ansible runs."
  SAVED=""
  ask_yn SAVED "Saved it?" "no"
  if [[ "$SAVED" != "yes" ]]; then
    bad "Not deploying until it is saved somewhere. Nothing has been changed."
    exit 1
  fi
fi

# A .bicepparam names its own template in its `using` statement, and az refuses
# --template-file alongside one ("Only a .bicep template is allowed with a .bicepparam
# file"). A plain JSON parameter file still needs both, and needs the @ prefix.
if [[ "$PARAMS" == *.bicepparam ]]; then
  ARGS=(--parameters "$PARAMS")
else
  ARGS=(--template-file main.bicep --parameters "@$PARAMS")
fi
DEPLOYMENT="tak-$(date +%Y%m%d-%H%M%S)"

echo "Validating $PARAMS into $RG..."
az deployment group validate \
  --resource-group "$RG" \
  "${ARGS[@]}" \
  --output none

if [[ "$MODE" == "what-if" ]]; then
  az deployment group what-if \
    --resource-group "$RG" \
    "${ARGS[@]}"
  exit 0
fi

# Nothing is created without showing the change first. A what-if is the only honest
# answer to "what is about to happen", and a minute spent on it is nothing against a
# twenty-minute deployment - so it runs before every create, not only when asked for.
#
# The resource group is the one thing that may already have been created by now:
# ensure_rg asks separately and earlier, because a what-if cannot run without a group to
# run it against. Saying no here leaves an empty group behind, which costs nothing.
echo
echo "What-if: the changes this would make to $RG"
if ! az deployment group what-if --resource-group "$RG" "${ARGS[@]}"; then
  bad "The what-if failed, so nothing was deployed."
  note "A what-if that cannot run is not a green light - it is the same template and the"
  note "same permissions the deployment would use, so fix what it reports first."
  exit 1
fi

echo
if [[ "$ASSUME_YES" == "yes" ]]; then
  note "--yes given: deploying the changes above without asking."
elif [[ ! -t 0 ]]; then
  bad "Not attached to a terminal, so the what-if above cannot be confirmed."
  note "Re-run with --yes if this is a pipeline and the change above is the intended one."
  exit 1
else
  _ask_read reply "Deploy these changes to $RG? (yes/no) [no]: "
  case "${reply,,}" in
    y|yes) ;;
    *) bad "Not deploying. Nothing has been changed."; exit 1 ;;
  esac
fi

az deployment group create \
  --resource-group "$RG" \
  --name "$DEPLOYMENT" \
  "${ARGS[@]}" \
  --output table

# A second copy in the Key Vault the deployment created, when there is one and this
# machine can reach it. Needs Key Vault Secrets Officer on the vault; the template assigns
# nobody, so this is the step that tells you whether you have it. Not fatal either way:
# the deployment has succeeded, and the password was confirmed saved before it ran.
#
# A bare command substitution would take the whole script down under set -e on any az
# failure - at the point where the deployment has already succeeded.
VAULT="$(az deployment group show --resource-group "$RG" --name "$DEPLOYMENT" \
  --query 'properties.outputs.keyVaultName.value' -o tsv 2>/dev/null)" || VAULT=""
if [[ -n "$VAULT" && -n "$TAK_PG_ADMIN_PASSWORD" ]]; then
  # --file from a process substitution, not --value: argv is readable by every user on
  # this machine through ps and /proc.
  if az keyvault secret set --vault-name "$VAULT" --name tak-pg-admin \
       --file <(printf '%s' "$TAK_PG_ADMIN_PASSWORD") --encoding utf-8 \
       --output none 2>/dev/null; then
    good "Also stored the database password in $VAULT as tak-pg-admin."
  else
    warn "Could not also store it in $VAULT - Key Vault Secrets Officer, or the vault's"
    warn "private endpoint is unreachable from here. Your saved copy is the record."
  fi
fi

# The host's own address first: with hostIpAllocation = 'dynamic' nobody chose it, and the
# Ansible inventory and any manual DNS request both need it.
echo
echo "Hosts:"
az deployment group show --resource-group "$RG" --name "$DEPLOYMENT" \
  --query "properties.outputs.{names:hostNames.value,addresses:hostPrivateAddresses.value,allocation:hostIpAllocationUsed.value,serviceName:takServiceFqdn.value}" \
  -o yaml

# The addresses the DNS owner needs, since we create no privatelink zones.
echo
echo "Private endpoint addresses for the DNS request:"
az deployment group show --resource-group "$RG" \
  --name "$DEPLOYMENT" \
  --query "properties.outputs.{file:filePrivateEndpointIp.value,blob:blobPrivateEndpointIp.value,vault:keyVaultPrivateEndpointIp.value,postgres:pgPrivateEndpointIp.value,account:certStorageAccount.value,pgServer:postgresFqdn.value,vaultName:keyVaultName.value,pgMode:pgNetworkModeUsed.value}" \
  -o yaml

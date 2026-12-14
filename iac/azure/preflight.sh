# shellcheck shell=bash
# Azure tooling checks. Sourced by configure.sh and deploy.sh, not executed.
#
# Both callers source lib/ask.sh first; do it here too so this file stands on its own.
#
# Nothing here talks to Azure except `az account` - these are questions about the
# machine you are standing on, and they are all cheap.

# Floors, not preferences. .bicepparam files (which is what configure.sh writes, and what
# `using` makes self-describing) are only understood from these versions on; below them az
# fails with a message about the parameter file being malformed rather than too old.
# shellcheck source=../lib/ask.sh
declare -F good >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/ask.sh"

AZ_MIN="2.53.0"
BICEP_MIN="0.22.6"

ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -1)" == "$1" ]]; }
ver_of() { grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$1" | head -1; }

# az_version -> prints the Azure CLI version, or nothing if az is missing.
az_version() {
  command -v az >/dev/null 2>&1 || return 0
  ver_of "$(az version --query '"azure-cli"' -o tsv 2>/dev/null)"
}

# bicep_cmd -> prints the command that compiles bicep, or nothing.
# A standalone binary wins if present; otherwise az's own private copy.
bicep_cmd() {
  if command -v bicep >/dev/null 2>&1; then echo "bicep"
  elif command -v az >/dev/null 2>&1 && az bicep version >/dev/null 2>&1; then echo "az bicep"
  fi
}

bicep_version() {
  local cmd; cmd="$(bicep_cmd)"
  [[ -n "$cmd" ]] || return 0
  ver_of "$($cmd version 2>/dev/null)"
}

# az_check [--need-login] -> 0 if the toolchain can deploy, 1 if something is missing.
#
# Prints what is wrong and how to fix it. Callers decide whether that is fatal:
# configure.sh carries on without validation, deploy.sh stops.
az_check() {
  local need_login="no" ok=0 v
  [[ "${1:-}" == "--need-login" ]] && need_login="yes"

  if ! command -v az >/dev/null 2>&1; then
    bad "Azure CLI (az) is not installed."
    note "Ubuntu/Debian: curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash"
    note "Others:        https://learn.microsoft.com/cli/azure/install-azure-cli"
    note "az is needed to deploy at all. The standalone bicep binary only compiles;"
    note "it cannot submit a deployment."
    return 1
  fi

  v="$(az_version)"
  if [[ -z "$v" ]]; then
    warn "Could not read the Azure CLI version."
  elif ver_ge "$v" "$AZ_MIN"; then
    good "Azure CLI $v (need >= $AZ_MIN)."
  else
    bad "Azure CLI $v is too old - .bicepparam files need >= $AZ_MIN."
    note "Upgrade: az upgrade   (or your package manager)"
    ok=1
  fi

  # az ships bicep as a managed sidecar and installs it on first use, but that reaches
  # GitHub releases - behind a proxy it is better to find out now than mid-deployment.
  v="$(bicep_version)"
  if [[ -z "$v" ]]; then
    warn "Bicep is not installed yet."
    if az bicep install >/dev/null 2>&1; then
      v="$(bicep_version)"
      good "Installed Bicep ${v:-(version unknown)}."
    else
      bad "az bicep install failed - it downloads from GitHub, so check the proxy."
      note "Offline: install the binary from https://github.com/Azure/bicep/releases"
      note "and put it on PATH, or set AZURE_BICEP_USE_BINARY_FROM_PATH=true."
      return 1
    fi
  fi
  if [[ -n "$v" ]]; then
    if ver_ge "$v" "$BICEP_MIN"; then
      good "Bicep $v via '$(bicep_cmd)' (need >= $BICEP_MIN)."
    else
      bad "Bicep $v is too old - the 'using' statement needs >= $BICEP_MIN."
      note "Upgrade: az bicep upgrade"
      ok=1
    fi
  fi

  if ! az account show >/dev/null 2>&1; then
    if [[ "$need_login" == "yes" ]]; then
      bad "Azure CLI is not logged in."
      note "az login            (or: az login --use-device-code on a headless box)"
      return 1
    fi
    warn "Azure CLI is not logged in - answers will not be validated against Azure."
    return 1
  fi

  return "$ok"
}

# pick_subscription VAR -> offer the subscriptions this login can see, by name.
#
# Nobody remembers a subscription GUID, and a mistyped one fails late with a permissions
# error that reads like a permissions problem. Pasting a GUID still works.
pick_subscription() {
  local var="$1" line reply i cur
  cur="${!var:-}"
  local -a ids=() labels=()

  if ! command -v az >/dev/null 2>&1 || ! az account show >/dev/null 2>&1; then
    ask "$var" "Subscription id" "$cur"
    return
  fi

  while IFS=$'\t' read -r id name default; do
    [[ -n "$id" ]] || continue
    ids+=("$id")
    labels+=("$name  ($id)${default:+  [az default]}")
  done < <(az account list --all --query \
    "sort_by([?state=='Enabled'], &name)[].[id, name, isDefault && 'yes' || '']" \
    -o tsv 2>/dev/null)

  if (( ${#ids[@]} == 0 )); then
    warn "This login sees no enabled subscriptions."
    ask "$var" "Subscription id" "$cur"
    return
  fi

  if (( ${#ids[@]} == 1 )); then
    printf -v "$var" '%s' "${ids[0]}"
    good "One subscription: ${labels[0]}"
    return
  fi

  echo "Subscriptions this login can see:"
  for i in "${!ids[@]}"; do printf '  %d) %s\n' "$((i+1))" "${labels[$i]}"; done
  while true; do
    _ask_read reply "Choose 1-${#ids[@]}, or paste an id${cur:+ [$cur]}: "
    if [[ -z "$reply" && -n "$cur" ]]; then printf -v "$var" '%s' "$cur"; return; fi
    if [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= ${#ids[@]} )); then
      printf -v "$var" '%s' "${ids[$((reply-1))]}"; return
    fi
    # A GUID the list did not show is legitimate: cross-tenant, or newly granted.
    if [[ "$reply" =~ ^[0-9a-fA-F-]{36}$ ]]; then printf -v "$var" '%s' "$reply"; return; fi
    note "Enter a number between 1 and ${#ids[@]}, or a subscription id."
  done
}

# rg_location NAME -> prints the resource group's location, or nothing if it does not
# exist (or cannot be read, which from here is indistinguishable and equally blocking).
rg_location() {
  # `|| true`: a missing group is an expected answer, not an error. Without it the failing
  # substitution takes the caller down under `set -e`.
  az group show -n "$1" --query location -o tsv 2>/dev/null || true
}

# ensure_rg NAME LOCATION CREATE ASSUME_YES -> 0 if the group is there to deploy into.
#
# Called by deploy.sh. Creating a resource group needs Contributor at *subscription*
# scope, which is a different grant from Contributor on the group - so this is a likely
# place to be refused, and the refusal is worth reading rather than guessing at.
ensure_rg() {
  local name="$1" want_loc="$2" create="$3" assume_yes="${4:-no}" have_loc reply

  have_loc="$(rg_location "$name")"
  if [[ -n "$have_loc" ]]; then
    good "Resource group $name exists ($have_loc)."
    # Only the group's own metadata lives in its region; resources go where the
    # parameter file says. Worth saying out loud, because the mismatch looks alarming.
    [[ "$have_loc" == "$want_loc" ]] || \
      note "Resources still deploy to $want_loc - a group's location is only its metadata."
    return 0
  fi

  if [[ "$create" != "yes" ]]; then
    bad "Resource group $name does not exist."
    note "Create it:  ./deploy.sh --create-rg   (needs Contributor on the subscription)"
    note "Or ask whoever owns the subscription to create it under your own naming and"
    note "policy, which is how pre-created groups normally arrive."
    return 1
  fi

  # Explicit intent, but say what is about to be made and where. A resource group is
  # cheap to create and awkward to explain afterwards if it lands in the wrong
  # subscription - and the subscription is the part nobody checks.
  say "About to create a resource group"
  note "Name:         $name"
  note "Region:       $want_loc"
  note "Subscription: $(az account show --query 'name' -o tsv 2>/dev/null) ($(az account show --query 'id' -o tsv 2>/dev/null))"
  if [[ "$assume_yes" != "yes" && -t 0 ]]; then
    _ask_read reply "Create it? (yes/no) [no]: "
    case "${reply,,}" in
      y|yes) ;;
      *) bad "Not creating it. Nothing has been deployed."; return 1 ;;
    esac
  fi

  if az group create --name "$name" --location "$want_loc" --output none 2>/tmp/rgcreate.err; then
    good "Created $name in $want_loc."
    return 0
  fi

  bad "Could not create $name:"
  sed 's/^/    /' /tmp/rgcreate.err >&2
  note "AuthorizationFailed here means Contributor on the subscription, not the group."
  note "RequestDisallowedByPolicy means an Azure Policy wants the group made for you."
  return 1
}

# --- region ------------------------------------------------------------------

# region_default [RG] -> the best available guess at a region.
#
# A subscription has no default region. There is no such property on it, so nothing can be
# read from the subscription itself; what exists is three weaker sources, in this order:
#
#   1. the resource group's own location, when the group already exists. The strongest
#      signal there is - somebody already decided where this estate lives.
#   2. `az configure --defaults location=...`, if whoever runs this set one.
#   3. canadacentral, which is a constant and admits it.
region_default() {
  local rg="${1:-}" loc=""

  if [[ -n "$rg" ]]; then
    loc="$(rg_location "$rg")"
    [[ -n "$loc" ]] && { printf '%s\n' "$loc"; return 0; }
  fi

  # `az config get` exits non-zero when the key is unset, which is not an error here.
  loc="$(az config get defaults.location --query value -o tsv 2>/dev/null || true)"
  [[ -n "$loc" ]] && { printf '%s\n' "$loc"; return 0; }

  printf '%s\n' "canadacentral"
}

# valid_region NAME -> 0 if this subscription can deploy there.
#
# The list is subscription-specific: which regions you may use depends on the offer type,
# so this is a real check and not just a spell-checker. If the list cannot be read we
# return 0 - an unverifiable answer is not a wrong answer, and blocking on it would make
# the script useless offline.
valid_region() {
  local want="$1" list
  list="$(az account list-locations --query "[].name" -o tsv 2>/dev/null || true)"
  [[ -n "$list" ]] || return 0
  grep -qxF -- "$want" <<<"$list"
}

# --- permissions -------------------------------------------------------------
#
# Two different grants get confused here, and the error messages do not help:
#
#   * deploying INTO a resource group needs Contributor (or equivalent) on the GROUP
#   * CREATING a resource group needs Contributor on the SUBSCRIPTION
#
# Having the first says nothing about having the second. Both checks below are real
# server-side validates against a template that declares nothing, so Azure evaluates the
# request the way it will evaluate the deployment - including policy - and creates
# nothing either way. A validate is not a complete authorization check: it catches the
# denials that actually happen (AuthorizationFailed, RequestDisallowedByPolicy) and a
# pass is strong evidence rather than a guarantee.

# current_principal -> what az is signed in as, in the form `az role assignment` wants
# for --assignee: a UPN for a user, an application id for a service principal.
current_principal() {
  az account show --query user.name -o tsv 2>/dev/null || true
}

# roles_at SCOPE -> role names the signed-in principal holds at or above SCOPE.
#
# Informational only. Reading role assignments itself needs
# Microsoft.Authorization/*/read, so an empty answer means "cannot see" at least as often
# as it means "none" - which is exactly why the decisions below come from a validate
# instead of from this.
roles_at() {
  local scope="$1" who
  who="$(current_principal)"
  [[ -n "$who" ]] || return 0
  az role assignment list --assignee "$who" --scope "$scope" --include-inherited \
    --query "[].roleDefinitionName" -o tsv 2>/dev/null | sort -u | paste -sd', ' - || true
}

# _probe_template SCOPE_KIND [RG_NAME RG_LOCATION] -> writes a throwaway ARM template and
# prints its path. The subscription-scope one declares the resource group itself, because
# "can I create this group" is not answerable without naming the thing being created.
_probe_template() {
  local kind="$1" f
  f="$(mktemp -t tak-probe-XXXXXX.json)"
  if [[ "$kind" == "group" ]]; then
    cat > "$f" <<'JSON'
{
  "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "resources": []
}
JSON
  else
    cat > "$f" <<'JSON'
{
  "$schema": "https://schema.management.azure.com/schemas/2018-05-01/subscriptionDeploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "rgName":     { "type": "string" },
    "rgLocation": { "type": "string" }
  },
  "resources": [
    {
      "type": "Microsoft.Resources/resourceGroups",
      "apiVersion": "2021-04-01",
      "name": "[parameters('rgName')]",
      "location": "[parameters('rgLocation')]"
    }
  ]
}
JSON
  fi
  printf '%s\n' "$f"
}

PROBE_ERR=""

# can_deploy_into RG -> 0 if a deployment into that group would be allowed.
can_deploy_into() {
  local rg="$1" t rc=0
  t="$(_probe_template group)"
  PROBE_ERR="$(az deployment group validate --resource-group "$rg" \
    --name "tak-permission-probe" --template-file "$t" -o none 2>&1)" || rc=$?
  rm -f -- "$t"
  return "$rc"
}

# can_create_rg NAME LOCATION -> 0 if creating that group would be allowed.
can_create_rg() {
  local name="$1" loc="$2" t rc=0
  t="$(_probe_template subscription)"
  PROBE_ERR="$(az deployment sub validate --location "$loc" \
    --name "tak-permission-probe" --template-file "$t" \
    --parameters "rgName=$name" "rgLocation=$loc" -o none 2>&1)" || rc=$?
  rm -f -- "$t"
  return "$rc"
}

# explain_denial -> turn the last PROBE_ERR into the sentence that names the fix.
explain_denial() {
  case "$PROBE_ERR" in
    *AuthorizationFailed*)
      note "AuthorizationFailed - the grant is missing, not wrong. Creating a group needs"
      note "Contributor on the SUBSCRIPTION; deploying into one needs it on the GROUP." ;;
    *RequestDisallowedByPolicy*|*disallowed*by*policy*)
      note "An Azure Policy refuses it. Policy usually means the group is meant to be"
      note "created for you, under a naming and tagging standard - ask for it." ;;
    *SubscriptionNotFound*|*not*found*)
      note "The subscription itself cannot be read. Check the id and that the login has" 
      note "any role on it at all." ;;
    *)
      [[ -n "$PROBE_ERR" ]] && printf '%s\n' "$PROBE_ERR" | sed 's/^/    /' >&2 ;;
  esac
}

# check_rg_access NAME LOCATION -> report what this identity can actually do, and set
# RG_EXISTS / RG_CAN_DEPLOY / RG_CAN_CREATE for the caller. Never returns non-zero:
# configure.sh is here to tell you things, not to stop you answering the rest.
check_rg_access() {
  local name="$1" loc="$2" roles

  RG_EXISTS="no"; RG_CAN_DEPLOY="unknown"; RG_CAN_CREATE="unknown"
  [[ -n "$(current_principal)" ]] || { warn "Not signed in - skipping the access checks."; return 0; }

  note "Signed in as: $(current_principal)"

  local rg_loc
  rg_loc="$(rg_location "$name")"
  if [[ -n "$rg_loc" ]]; then
    RG_EXISTS="yes"
    good "Resource group $name exists ($rg_loc)."
    [[ "$rg_loc" == "$loc" ]] || \
      note "Resources deploy to $loc regardless - a group's location is only its metadata."

    roles="$(roles_at "/subscriptions/$(az account show --query id -o tsv 2>/dev/null)/resourceGroups/$name")"
    [[ -n "$roles" ]] && note "Roles on the group: $roles"

    if can_deploy_into "$name"; then
      RG_CAN_DEPLOY="yes"
      good "This identity can deploy into $name."
    else
      RG_CAN_DEPLOY="no"
      bad "A deployment into $name would be refused."
      explain_denial
    fi
  else
    warn "Resource group $name does not exist."
    roles="$(roles_at "/subscriptions/$(az account show --query id -o tsv 2>/dev/null)")"
    [[ -n "$roles" ]] && note "Roles on the subscription: $roles"

    if can_create_rg "$name" "$loc"; then
      RG_CAN_CREATE="yes"
      good "This identity can create $name in $loc."
    else
      RG_CAN_CREATE="no"
      bad "Creating $name would be refused."
      explain_denial
      note "Groups are often pre-created for you under a platform team's own naming and"
      note "policy, so this is an expected answer rather than a misconfiguration."
    fi
  fi

  # The one right that matters and cannot be checked here: joining somebody else's subnet
  # (Microsoft.Network/virtualNetworks/subnets/join/action). It is only provable against
  # the real template, which is what ./deploy.sh --what-if does.
  return 0
}

# --- database SKU availability --------------------------------------------------------
#
# Neither `what-if` nor `az deployment group validate` checks whether a region sells the
# SKU you asked for: they validate the template, not the catalogue. So SkuNotAvailable
# arrives from ARM, during the create, after the rest of the estate is already built.
#
# Tier, version and SKU are not independent. A region can list Standard_B2ms, and list
# PostgreSQL 18, and still not offer the two together - which reads like both being
# present, and is not.
#
# THE HARD PART IS THE RESPONSE SHAPE, not the question. list-skus has returned at least
# three different nestings across API versions: editions -> versions -> supportedServerSkus,
# editions -> versions -> supportedVcores, and a capabilitySets form where the versions sit
# at the TOP level and the editions carry supportedServerSkus of their own. A query written
# for one shape returns an empty list against the others, and empty is NOT "not offered" -
# reading it that way is how this check once announced that canadacentral does not sell
# GeneralPurpose at all. So: try the known shapes, and when none of them enumerates
# anything, say so and let the deployment proceed.

# pg_catalogue LOCATION -> the raw catalogue, fetched once per location.
_PG_CAT_LOC=""
_PG_CAT_JSON=""
pg_catalogue() {
  if [[ "$_PG_CAT_LOC" != "$1" ]]; then
    _PG_CAT_LOC="$1"
    _PG_CAT_JSON="$(az postgres flexible-server list-skus -l "$1" -o json 2>/dev/null || true)"
  fi
  printf '%s' "$_PG_CAT_JSON"
}

# pg_names LOCATION -> every "name" in the catalogue, at any depth, one per line.
#
# Depth-independent on purpose: it answers "does this region sell this name at all",
# which is the one question no nesting change can break. It cannot answer whether two
# names are offered TOGETHER - that is what pg_skus_for is for.
pg_names() {
  pg_catalogue "$1" \
    | grep -o '"name"[[:space:]]*:[[:space:]]*"[^"]*"' \
    | sed 's/.*"\([^"]*\)"$/\1/' | sort -u
}

pg_name_present() { pg_names "$1" | grep -qxF -- "$2"; }

# pg_query LOCATION JMESPATH -> the values, or nothing.
pg_query() {
  az postgres flexible-server list-skus -l "$1" --query "$2" -o tsv 2>/dev/null \
    | tr '\t' '\n' | sed '/^$/d' | sort -u
}

# pg_skus_for LOCATION TIER VERSION -> the SKUs offered for that tier AND that version.
#
#   0  a known shape paired the tier with the version. The output is authoritative EVEN
#      WHEN EMPTY: an empty intersection is the answer "not offered together".
#   3  the catalogue does not pair them at all; the output is the SKUs the TIER carries,
#      and the version went unchecked.
#   1  no known shape enumerated anything. Says nothing about what is offered.
#
# That distinction is the whole point of this function. Collapsing the two is the bug that
# made an unreadable catalogue look like an empty one.
pg_skus_for() {
  local loc="$1" tier="$2" ver="$3" out q
  for q in \
    "[].supportedServerEditions[?name=='$tier'][].supportedServerVersions[?name=='$ver'][].supportedServerSkus[].name" \
    "[].supportedServerEditions[?name=='$tier'][].supportedServerVersions[?name=='$ver'][].supportedSkus[].name" \
    "[].supportedServerEditions[?name=='$tier'][].supportedServerVersions[?name=='$ver'][].supportedVcores[].name"
  do
    out="$(pg_query "$loc" "$q")"
    [[ -n "$out" ]] && { printf '%s\n' "$out"; return 0; }
  done
  # The capabilitySets shape canadacentral actually returns: ONE top-level capability whose
  # supportedServerVersions carry their own SKU lists, and whose supportedServerEditions
  # carry theirs. Neither list alone answers the question - the intersection does, and an
  # empty intersection is a real answer rather than a failure to read.
  local byver bytier
  byver="$(pg_query "$loc" "[].supportedServerVersions[?name=='$ver'][].supportedSkus[].name")"
  bytier="$(pg_query "$loc" "[].supportedServerEditions[?name=='$tier'][].supportedServerSkus[].name")"
  if [[ -n "$byver" && -n "$bytier" ]]; then
    comm -12 <(printf '%s\n' "$byver") <(printf '%s\n' "$bytier")
    return 0
  fi
  # The shape observed in practice, and the reason this function exists in three parts.
  # One top-level capability object. supportedServerEditions and supportedServerVersions
  # are SIBLINGS under it, not nested. The editions carry supportedServerSkus. A version
  # carries only:
  #
  #     name: '18'
  #     reason: null                 null means no restriction
  #     status: null                 null means available
  #     supportedFeatures: []
  #     supportedVersionsToUpgrade: []
  #
  # No SKU list - so the catalogue never pairs a tier or a SKU with a server version, and
  # no query against it can. Four queries were written against guessed nestings before the
  # object was dumped, and each empty result read as evidence of absence; that is the
  # mistake rc 3 exists to prevent. Answer on what IS enumerable - does this tier carry
  # this SKU - and tell the caller the version pairing went unchecked. Degrading to a
  # weaker true answer beats inventing a refusal.
  if [[ -n "$bytier" ]]; then
    printf '%s\n' "$bytier"
    return 3
  fi
  return 1
}


# pg_sku_available LOCATION TIER SKU VERSION
#
#   0  the region offers that tier, that version and that SKU together
#   1  it does not - and PG_SKU_REASON says which part is missing
#   2  could not tell
#
# 2 is deliberately distinct from 1 and must never be treated as a refusal. A check that
# cannot see anything is not evidence of absence, and blocking on a query that failed for
# its own reasons is worse than the twenty minutes it was meant to save. 1 is only
# returned on positive evidence: a name the catalogue does not contain anywhere, or a
# non-empty list of what IS offered that does not include the answer.
PG_SKU_REASON=""
pg_sku_available() {
  local loc="$1" tier="$2" sku="$3" ver="$4" offered
  PG_SKU_REASON=""
  command -v az >/dev/null 2>&1 || { PG_SKU_REASON="no-az"; return 2; }
  [[ -n "$(pg_catalogue "$loc")" ]] || { PG_SKU_REASON="no-catalogue"; return 2; }
  [[ -n "$(pg_names "$loc")" ]]    || { PG_SKU_REASON="no-names"; return 2; }

  # Absent from the whole document, at any depth: solid evidence, whatever the nesting.
  pg_name_present "$loc" "$sku"  || { PG_SKU_REASON="sku-absent"; return 1; }
  pg_name_present "$loc" "$ver"  || { PG_SKU_REASON="version-absent"; return 1; }
  pg_name_present "$loc" "$tier" || { PG_SKU_REASON="tier-absent"; return 1; }

  # Note the rc, not the emptiness: an empty list from a shape that WAS recognised means
  # the tier and the version are each sold and not sold together, which is a refusal.
  local paired=0
  offered="$(pg_skus_for "$loc" "$tier" "$ver")" || paired=$?
  case "$paired" in
    1) # All three names are sold here; whether together could not be read.
       PG_SKU_REASON="shape-unknown"
       return 2 ;;
    3) # The catalogue lists SKUs per tier and versions separately, with nothing joining
       # them - the shape canadacentral returns. The tier/SKU half is still worth having.
       if grep -qxF -- "$sku" <<<"$offered"; then
         PG_SKU_REASON="tier-only"
         return 0
       fi
       PG_SKU_REASON="tier-sku"
       return 1 ;;
  esac
  if [[ -n "$offered" ]] && grep -qxF -- "$sku" <<<"$offered"; then
    PG_SKU_REASON="ok"
    return 0
  fi
  PG_SKU_REASON="combination"
  return 1
}

# pg_sku_report LOCATION TIER SKU VERSION - say what is wrong, and what is on offer.
# Only worth calling after pg_sku_available has returned 1 or 2.
pg_sku_report() {
  local loc="$1" tier="$2" sku="$3" ver="$4" offered versions tiers
  case "$PG_SKU_REASON" in
    sku-absent)
      bad "$loc does not sell $sku at all, on any tier or version."
      note "SKUs it does sell: $(pg_names "$loc" | grep '^Standard_' | tr '\n' ' ')"
      ;;
    version-absent)
      bad "$loc does not offer PostgreSQL $ver."
      note "Versions it offers: $(pg_names "$loc" | grep -E '^[0-9]+$' | sort -n | tr '\n' ' ')"
      ;;
    tier-absent)
      bad "$loc does not offer the $tier tier."
      note "Tiers it offers: $(pg_names "$loc" | grep -E '^(Burstable|GeneralPurpose|MemoryOptimized)$' | tr '\n' ' ')"
      ;;
    combination)
      offered="$(pg_skus_for "$loc" "$tier" "$ver" | tr '\n' ' ')"
      bad "$loc sells $sku, and offers PostgreSQL $ver, but not the pair on $tier."
      if [[ -n "${offered// /}" ]]; then
        note "$tier on $ver offers: $offered"
      else
        note "$tier offers no SKU at all on PostgreSQL $ver here - the tier and the version"
        note "are each available, just never together. Change one of the two."
      fi
      ;;
    tier-sku)
      bad "$loc sells $sku, but not on the $tier tier."
      note "$tier carries: $(pg_skus_for "$loc" "$tier" "$ver" | tr '\n' ' ')"
      note "Either change the tier to the one that carries $sku, or pick a SKU from that"
      note "list. Tier and SKU must agree - ARM refuses the mismatch at create time."
      ;;
    shape-unknown)
      warn "Could not tell whether $loc offers $sku ($tier) with PostgreSQL $ver."
      note "All three are sold here; whether they are sold TOGETHER could not be read from"
      note "the catalogue, whose response shape has changed between API versions. This is"
      note "NOT a refusal - the deployment may well succeed."
      note "To settle it, and to let this check be fixed:"
      note "  az postgres flexible-server list-skus -l $loc -o json > skus.json"
      ;;
    *)
      warn "Could not check the database SKU ($PG_SKU_REASON)."
      ;;
  esac

  # Only where it adds something: the absent-name cases have already listed whichever of
  # the three they are about, and repeating it reads like two different answers.
  case "$PG_SKU_REASON" in
    combination|shape-unknown)
      versions="$(pg_names "$loc" | grep -E '^[0-9]+$' | sort -n | tr '\n' ' ')"
      tiers="$(pg_names "$loc" | grep -E '^(Burstable|GeneralPurpose|MemoryOptimized)$' | tr '\\n' ' ')"
      [[ -n "$versions" ]] && note "Versions in $loc: $versions"
      [[ -n "$tiers" ]]    && note "Tiers in $loc: $tiers"
      ;;
  esac
  return 0
}

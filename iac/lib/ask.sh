# shellcheck shell=bash
# Shared prompt helpers for the configure scripts. Sourced, not executed.
#
# Every ask* function takes a VARIABLE NAME, not a value, and writes the answer back into
# it. That is what lets a caller pre-seed answers from a saved state file and have them
# offered as defaults.

say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
note() { printf '  %s\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*" >&2; }
bad()  { printf '  \033[31m✗ %s\033[0m\n' "$*" >&2; }
good() { printf '  \033[32m✓ %s\033[0m\n' "$*"; }

# ask_trap_int - install it in every script that prompts, so Ctrl-C says something and
# leaves one clean line instead of a half-drawn prompt.
ask_trap_int() { trap 'printf "\n"; bad "Cancelled. Nothing has been written."; exit 130' INT; }

# _ask_read VAR "prompt" - read one line, or END THE SCRIPT.
#
# Every validation loop here re-prompts until the answer is acceptable, so a read that
# cannot succeed must not return: with stdin at end of input (no terminal, a redirect
# that ran out, Ctrl-D) the loop would spin, printing its complaint thousands of times a
# second. That floods the terminal so completely it looks like a hang - which is how this
# was found. Exiting is the only correct answer to "no more input".
_ask_read() {
  local __var="$1" __prompt="$2" __rc=0 __line
  read -r -p "$__prompt" __line || __rc=$?
  if (( __rc != 0 )); then
    printf '\n'
    if (( __rc > 128 )); then
      bad "Interrupted. Nothing has been written."
      exit "$__rc"
    fi
    bad "End of input, with the question above unanswered."
    note "Run this attached to a terminal, or pipe exactly one line per question."
    exit 1
  fi
  printf -v "$__var" '%s' "$__line"
}

# _ask_read_secret VAR "prompt" - _ask_read with the echo off.
#
# Same end-of-input and signal contract as _ask_read: a password prompt is the worst
# place to spin on EOF, and the one place where a stray Ctrl-C must not leave a terminal
# with echo disabled - which is why the newline and the restore happen on every path.
_ask_read_secret() {
  local var="$1" prompt="$2" val rc=0
  printf '%s' "$prompt" >&2
  IFS= read -rs val || rc=$?
  printf '\n' >&2
  if (( rc > 128 )); then exit "$rc"; fi
  if (( rc != 0 )); then
    bad "End of input, with the question above unanswered."
    exit 1
  fi
  printf -v "$var" '%s' "$val"
}

# valid_pg_password PASSWORD LOGIN -> 0 if Flexible Server will accept it.
#
# 8-128 characters, three of four character classes, and it must not contain the
# administrator login. Azure enforces all three, at server creation, twenty minutes into
# a deployment, with a message that does not say which rule was broken.
valid_pg_password() {
  local pw="$1" login="${2:-}" classes=0
  (( ${#pw} >= 8 && ${#pw} <= 128 )) || return 1
  [[ "$pw" == *[a-z]* ]] && (( classes++ ))
  [[ "$pw" == *[A-Z]* ]] && (( classes++ ))
  [[ "$pw" == *[0-9]* ]] && (( classes++ ))
  [[ "$pw" == *[^a-zA-Z0-9]* ]] && (( classes++ ))
  (( classes >= 3 )) || return 1
  if [[ -n "$login" ]]; then
    local pw_l="${pw,,}" login_l="${login,,}"
    [[ "$pw_l" == *"$login_l"* ]] && return 1
  fi
  return 0
}

# ask VAR "prompt" "default"
ask() {
  local var="$1" prompt="$2" def="${3:-}" cur ans
  cur="${!var:-$def}"
  if [[ -n "$cur" ]]; then
    _ask_read ans "$prompt [$cur]: "
    ans="${ans:-$cur}"
  else
    _ask_read ans "$prompt: "
  fi
  printf -v "$var" '%s' "$ans"
}

# ask_yn VAR "prompt" "yes|no"
ask_yn() {
  local var="$1" prompt="$2" def="${3:-yes}" ans reply
  ans="${!var:-$def}"
  while true; do
    _ask_read reply "$prompt (yes/no) [$ans]: "
    reply="${reply:-$ans}"
    case "${reply,,}" in
      y|yes) printf -v "$var" '%s' "yes"; return ;;
      n|no)  printf -v "$var" '%s' "no";  return ;;
      *) note "Answer yes or no." ;;
    esac
  done
}

# ask_choice VAR "prompt" opt1 opt2 ...
# ask_explained VAR "prompt" HELP_FN option...
#
# ask_choice with one extra option that explains the choice instead of making it. The
# help function prints, then the question comes round again. Somebody answering these
# questions for the first time should not have to abandon the script and go and read a
# document to answer a question the script is asking them.
ask_explained() {
  local var="$1" prompt="$2" help_fn="$3"; shift 3
  while true; do
    ask_choice "$var" "$prompt" "$@" "? - how do I decide?"
    # Not a choice, a request for the explanation: print it and ask again. Clearing the
    # variable matters - otherwise ask_choice offers '?' back as the default.
    [[ "${!var}" == '?'* ]] || return 0
    printf '\n'
    "$help_fn"
    printf '\n'
    printf -v "$var" '%s' ""
  done
}

ask_choice() {
  local var="$1" prompt="$2"; shift 2
  local opts=("$@") i reply cur="${!var:-${1:-}}"
  echo "$prompt"
  for i in "${!opts[@]}"; do printf '  %d) %s\n' "$((i+1))" "${opts[$i]}"; done
  while true; do
    _ask_read reply "Choose 1-${#opts[@]} [$cur]: "
    if [[ -z "$reply" ]]; then printf -v "$var" '%s' "$cur"; return; fi
    if [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= ${#opts[@]} )); then
      printf -v "$var" '%s' "${opts[$((reply-1))]}"; return
    fi
    note "Enter a number between 1 and ${#opts[@]}."
  done
}
valid_cidr() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; }
valid_ip()   { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

# An address that is valid but not in the subnet it is being put in fails late, in the
# middle of a deployment, with a message about the NIC rather than about the number. These
# make it answerable at the prompt instead.
ip2int() {
  local a b c d; IFS=. read -r a b c d <<<"$1"
  printf '%s\n' "$(( (a << 24) | (b << 16) | (c << 8) | d ))"
}
int2ip() {
  local i="$1"
  printf '%s.%s.%s.%s\n' "$(( (i >> 24) & 255 ))" "$(( (i >> 16) & 255 ))" "$(( (i >> 8) & 255 ))" "$(( i & 255 ))"
}
# ip_in_cidr ADDRESS CIDR
ip_in_cidr() {
  local ip="$1" net="${2%/*}" bits="${2#*/}" mask
  valid_ip "$ip" || return 1
  valid_ip "$net" || return 1
  [[ "$bits" =~ ^[0-9]+$ ]] || return 1
  (( bits <= 32 )) || return 1
  mask=$(( bits == 0 ? 0 : ((0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF) ))
  (( ($(ip2int "$ip") & mask) == ($(ip2int "$net") & mask) ))
}
# subnet_host CIDR OFFSET - an address inside CIDR, OFFSET from its base.
#
# Azure reserves the FIRST FOUR addresses of every subnet (network, gateway, and two for
# DNS) and the last one, so an offset below 4 is never assignable. Returns empty when the
# offset falls outside the subnet.
subnet_host() {
  local net="${1%/*}" bits="${1#*/}" off="${2:-10}" base size
  valid_ip "$net" || return 0
  [[ "$bits" =~ ^[0-9]+$ ]] || return 0
  base="$(ip2int "$net")"
  size=$(( 1 << (32 - bits) ))
  (( off >= 4 && off < size - 1 )) || return 0
  int2ip "$(( base + off ))"
}

# Set `platform:` in the shared Ansible variables, so choosing a platform here is also
# the thing that tells Ansible which roles apply. REPO_ROOT must be set by the caller.
set_ansible_platform() {
  local p="$1" f="$REPO_ROOT/ansible/inventory/group_vars/all/90-site.yml"
  # First run: only the example exists. Seed the site file, so the platform answer has
  # somewhere to live rather than being silently dropped.
  if [[ ! -f "$f" && -f "$f.example" ]]; then
    cp -- "$f.example" "$f"
    good "Created ansible/inventory/group_vars/all/90-site.yml from the example."
  fi
  [[ -f "$f" ]] || return 0
  if grep -q '^platform:' "$f"; then
    sed -i "s/^platform: .*/platform: $p/" "$f"
    good "ansible/inventory/group_vars/all/90-site.yml: platform: $p"
  fi
}

# set_site_var KEY VALUE
#
# Set one top-level key in 90-site.yml: replace the line, uncomment a commented-out
# example of it, or append it. Seeds the file from the example first, as
# set_ansible_platform does.
set_site_var() {
  local root="${REPO_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}"
  local k="$1" v="$2" f="$root/ansible/inventory/group_vars/all/90-site.yml"
  [[ -f "$f" || ! -f "$f.example" ]] || cp -- "$f.example" "$f"
  [[ -f "$f" ]] || { warn "No 90-site.yml to write $k to."; return 0; }
  if grep -qE "^#? ?$k:" "$f"; then
    # The value goes into a sed replacement: escape what sed reads there (a CIDR has a '/').
    local ve; ve="$(printf '%s' "$v" | sed 's/[\\/&]/\\&/g')"
    sed -i -E "0,/^#? ?$k:.*/s//$k: $ve/" "$f"
  else
    printf '\n%s: %s\n' "$k" "$v" >> "$f"
  fi
  good "ansible/inventory/group_vars/all/90-site.yml: $k: $v"
}

# unset_site_var KEY - comment a key out of 90-site.yml, so 10-defaults.yml's value applies again.
unset_site_var() {
  local root="${REPO_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}"
  local k="$1" f="$root/ansible/inventory/group_vars/all/90-site.yml"
  [[ -f "$f" ]] && grep -qE "^$k:" "$f" || return 0
  sed -i -E "s/^$k:/# $k:/" "$f"
  good "ansible/inventory/group_vars/all/90-site.yml: $k back to the default"
}

# site_var KEY - the value of a top-level key in 90-site.yml, or nothing.
site_var() {
  local root="${REPO_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}"
  sed -nE "s/^$1:[[:space:]]*//p" "$root/ansible/inventory/group_vars/all/90-site.yml" 2>/dev/null | head -1
}

# network_of ADDRESS BITS - the network an address is in, as a CIDR.
network_of() {
  local bits="$2" mask
  mask=$(( bits == 0 ? 0 : ((0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF) ))
  printf '%s/%s\n' "$(int2ip "$(( $(ip2int "$1") & mask ))")" "$bits"
}

# ask_server_cert_signer
#
# Which CA signs a cluster's server certificates (tak_server_cert_signer). The default is
# infra-TAK's own, the intermediate. Sets SERVER_CERT_SIGNER (root or intermediate) for the
# caller to save and to write with
#   set_site_var tak_server_cert_signer "$SERVER_CERT_SIGNER"
# A running cluster changes it with the ca-signer cluster operation, not here.
server_cert_signer_help() {
  note "ATAK checks TAK Server's certificate against its own truststore only. Every enrolled"
  note "device trusts the root CA, and the intermediate CA it was enrolled under."
  note ""
  note "intermediate - infra-TAK's default. When the intermediate CA is rotated, every device"
  note "               is refused until it re-enrols."
  note "root         - devices stay connected through an intermediate rotation and have 30"
  note "               days to re-enrol before the old CA is revoked."
}
ask_server_cert_signer() {
  local choice cur="intermediate - infra-TAK's default"
  [[ "${SERVER_CERT_SIGNER:-}" == root ]] && cur="root - devices stay connected through a CA rotation"
  choice="$cur"
  ask_explained choice "Which CA signs the TAK Server certificates?" server_cert_signer_help \
    "intermediate - infra-TAK's default" "root - devices stay connected through a CA rotation"
  SERVER_CERT_SIGNER="${choice%% *}"
}

# ask_cluster_user_store
#
# Where the cluster's TAK users are: the members' user files (infra-TAK's default without
# Authentik), or Authentik on the management VM (cluster-ldap.yml, once Authentik is deployed
# from the console). Sets USER_STORE (file/directory).
ask_cluster_user_store() {
  local USER_FROM_AK
  note "TAK users can be Authentik's (made in TAK Portal, groups from Authentik) once you deploy"
  note "Authentik on the management VM; then run cluster-ldap.yml. Or the members' user files,"
  note "managed with the cluster operations. With Authentik, devices that reconnect while the"
  note "management VM is down get no TAK groups until they reconnect after it is back."
  USER_FROM_AK="$([[ "${USER_STORE:-file}" == directory ]] && echo yes || echo no)"
  ask_yn USER_FROM_AK "TAK users from Authentik (on the management VM)?" "$USER_FROM_AK"
  USER_STORE="$([[ "$USER_FROM_AK" == yes ]] && echo directory || echo file)"
}

# ask_authentik_sso
#
# Sign-in through Authentik across the cluster's tools (cluster-sso.yml, once Authentik is
# deployed from the console): TAK Server's login page, Grafana and Nuthatch. Off by default, as
# upstream; recommended. Needs the console's names (WEB_CERT_MODE other than self-signed): the
# browser goes to authentik.<domain> and back. Sets AUTHENTIK_SSO (yes/no).
ask_authentik_sso() {
  if [[ -z "${WEB_CERT_MODE:-}" || "$WEB_CERT_MODE" == self-signed ]]; then
    AUTHENTIK_SSO=no
    return
  fi
  note "Recommended: sign in through Authentik to TAK Server's web pages, Grafana and Nuthatch,"
  note "as the console and TAK Portal already do. One account per person instead of shared admin"
  note "passwords; a user disabled in Authentik is out of all of them at once; Authentik's groups"
  note "decide who is an admin where. Off by default because it adds a dependency: deploy"
  note "Authentik from the console, then run cluster-sso.yml. Each tool keeps its own admin login"
  note "for when Authentik is down. TAK Server's part needs TAK users from Authentik too."
  ask_yn AUTHENTIK_SSO "Sign in through Authentik across the tools? (recommended)" "${AUTHENTIK_SSO:-no}"
}

# ask_cluster_plugins
#
# TAK Server plugins in a cluster: TAK's plugin manager on the primary (tak_cluster_plugins).
# Off is infra-TAK's and TAK's cluster as they come. Sets TAK_PLUGINS (yes/no).
ask_cluster_plugins() {
  note "TAK Server plugins (jars in /opt/tak/lib) run in TAK's plugin manager. In a cluster it"
  note "runs on the primary, started after the rest of TAK; it needs a small relay, as TAK's"
  note "plugin manager only looks for the cluster on 127.0.0.1. No plugins: answer no."
  ask_yn TAK_PLUGINS "Run TAK Server plugins on the cluster?" "${TAK_PLUGINS:-no}"
}

# ask_ca_subject
#
# The subject of the TAK CA infra-TAK makes (the one 8089 and every client certificate chain
# to). It cannot change without re-enrolling every device, so it is asked, not left at the
# example's ORG placeholders. Defaults: the answers saved last time, then 90-site.yml's values.
# Sets CA_COUNTRY, CA_STATE, CA_CITY, CA_ORG, CA_OU, CA_ROOT_NAME and CA_INT_NAME for the
# caller to save and to write with write_ca_subject.
_ca_field() {
  local var="$1" prompt="$2" key="$3" re="$4" hint="$5" def
  def="${!var:-$(site_var "$key" | tr -d '"')}"
  ask "$var" "$prompt" "$def"
  while [[ ! "${!var}" =~ $re ]]; do note "$hint"; ask "$var" "$prompt" ""; done
}
ask_ca_subject() {
  local words='^[A-Za-z0-9][A-Za-z0-9 ._-]{0,63}$' name='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
  local wh="Letters, digits, spaces, '.', '_' and '-'." nh="Letters, digits, '.', '_' and '-'; no spaces."
  note "The TAK CA signs every device's certificate. Its names are in every certificate and"
  note "cannot change later without enrolling every device again."
  _ca_field CA_COUNTRY "Country (two letters)" tak_cert_country '^[A-Z]{2}$' "Two capital letters, as CA or US."
  _ca_field CA_STATE "State or province" tak_cert_state "$words" "$wh"
  _ca_field CA_CITY "City" tak_cert_city "$words" "$wh"
  _ca_field CA_ORG "Organisation" tak_cert_org "$words" "$wh"
  _ca_field CA_OU "Organisational unit" tak_cert_ou "$words" "$wh"
  # The example's names follow the organisation: offer that, not ORG-..., when it changed.
  local up="${CA_ORG^^}"; up="${up// /-}"
  [[ "$(site_var tak_root_ca_name)" == '"ORG-TAK-ROOT-CA-01"' && -z "${CA_ROOT_NAME:-}" ]] && CA_ROOT_NAME="$up-TAK-ROOT-CA-01"
  [[ "$(site_var tak_int_ca_name)" == '"ORG-TAK-INT-CA-01"' && -z "${CA_INT_NAME:-}" ]] && CA_INT_NAME="$up-TAK-INT-CA-01"
  _ca_field CA_ROOT_NAME "Root CA name" tak_root_ca_name "$name" "$nh"
  _ca_field CA_INT_NAME "Intermediate CA name" tak_int_ca_name "$name" "$nh"
  while [[ "$CA_INT_NAME" == "$CA_ROOT_NAME" || ! "$CA_INT_NAME" =~ $name ]]; do
    note "Not the root's name. $nh"; ask CA_INT_NAME "Intermediate CA name" ""
  done
}
write_ca_subject() {
  set_site_var tak_cert_country "\"$CA_COUNTRY\""; set_site_var tak_cert_state "\"$CA_STATE\""
  set_site_var tak_cert_city "\"$CA_CITY\""; set_site_var tak_cert_org "\"$CA_ORG\""
  set_site_var tak_cert_ou "\"$CA_OU\""; set_site_var tak_root_ca_name "\"$CA_ROOT_NAME\""
  set_site_var tak_int_ca_name "\"$CA_INT_NAME\""
}

# ask_web_cert
#
# The certificate a cluster's web pages and enrolment port (8446) present. The management VM's
# infra-TAK console holds it (its Caddy), and the web-cert cluster operation puts Let's Encrypt or
# an uploaded one on every member's 8446. Sets WEB_CERT_MODE (self-signed, internal, custom, fqdn),
# WEB_DOMAIN, WEB_CERT_FILE and WEB_KEY_FILE for the caller to save and to write with set_site_var.
web_cert_help() {
  note "Phones enrol on 8446, and browsers open the console and WebTAK. What they are shown:"
  note ""
  note "self-signed    - infra-TAK's default. Nothing to set up. Browsers warn, and phones must"
  note "                 accept TAK Server's own certificate when they enrol."
  note "lab CA         - the console makes its own CA, and Caddy issues and renews every web"
  note "                 certificate from it. Install its root once on each computer and phone"
  note "                 (download it on the console's Caddy page). Nothing is asked of the"
  note "                 internet. 8446 keeps TAK Server's own certificate. A lab, a closed network."
  note "your own files - a certificate and key you already have (your PKI, or bought), naming the"
  note "                 base domain's pages and the cluster's name (a wildcard can do both). It goes"
  note "                 on every member's 8446 too. Before it expires, upload the next one on the"
  note "                 Caddy page: the members follow by themselves."
  note "Let's Encrypt  - free, trusted everywhere, renewed by itself. The names must resolve in"
  note "                 public DNS: infratak.<base domain> to the management VM, the cluster's"
  note "                 name to the load balancers, and both must be reachable from the internet"
  note "                 on 80 and 443 (the load balancers pass them on to the management VM)."
  note ""
  note "8089 (CoT) is never affected: it uses the TAK CA. Let's Encrypt for names only your own"
  note "DNS knows (a DNS challenge) is not offered yet."
}
ask_web_cert() {
  local choice
  local w_self="self-signed - infra-TAK's default"
  local w_lab="lab CA - the console's own CA; devices install its root"
  local w_own="your own files - a certificate and key you have"
  local w_le="Let's Encrypt - public names, 80 and 443 reachable"
  case "${WEB_CERT_MODE:-}" in
    internal) choice="$w_lab" ;;
    custom)   choice="$w_own" ;;
    fqdn)     choice="$w_le" ;;
    *)        choice="$w_self" ;;
  esac
  ask_explained choice "Certificate for the web pages and enrolment (8446)?" web_cert_help \
    "$w_self" "$w_lab" "$w_own" "$w_le"
  case "$choice" in
    "$w_lab") WEB_CERT_MODE=internal ;;
    "$w_own") WEB_CERT_MODE=custom ;;
    "$w_le")  WEB_CERT_MODE=fqdn ;;
    *)        WEB_CERT_MODE=self-signed; WEB_DOMAIN=""; WEB_CERT_FILE=""; WEB_KEY_FILE=""; LAB_DNS=no; return ;;
  esac
  note "The console's pages are named under a base domain: infratak.<base domain> and the like."
  while true; do
    ask WEB_DOMAIN "Base domain for the console's pages" "${WEB_DOMAIN:-}"
    WEB_DOMAIN="${WEB_DOMAIN,,}"
    [[ "$WEB_DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] && break
    note "A domain name, such as tak.example.com or lab.home.arpa."
  done
  ask_lab_dns
  if [[ "$WEB_CERT_MODE" != custom ]]; then
    WEB_CERT_FILE=""; WEB_KEY_FILE=""
    return
  fi
  while true; do
    ask WEB_CERT_FILE "The certificate, full chain (PEM), on this machine" "${WEB_CERT_FILE:-}"
    openssl x509 -in "$WEB_CERT_FILE" -noout 2>/dev/null && break
    note "Not a PEM certificate: $WEB_CERT_FILE"
  done
  while true; do
    ask WEB_KEY_FILE "Its private key (PEM), on this machine" "${WEB_KEY_FILE:-}"
    if [[ "$(openssl x509 -in "$WEB_CERT_FILE" -noout -pubkey 2>/dev/null)" == \
          "$(openssl pkey -in "$WEB_KEY_FILE" -pubout 2>/dev/null)" ]]; then
      break
    fi
    note "Not the key of that certificate: $WEB_KEY_FILE"
  done
}

# ask_lab_dns
#
# Whether the network's DNS knows the names under WEB_DOMAIN and the cluster's name. If not, the
# management VM answers for them, to itself and the observability VM only (roles/lab_dns). Let's
# Encrypt needs them in public DNS. Sets LAB_DNS (yes or no).
ask_lab_dns() {
  if [[ "$WEB_CERT_MODE" == fqdn ]]; then
    LAB_DNS=no
    return
  fi
  note "The VMs look these names up too (Authentik, for one, checks its own). Your computers"
  note "can use workstation.yml (ansible/README.md) instead of DNS."
  ask_yn LAB_DNS "Your DNS has no records for $WEB_DOMAIN: the management VM answers for it?" "${LAB_DNS:-no}"
}

# ask_infratak_source
#
# Where a cluster's infra-TAK comes from. A cluster needs one with cluster support: Guard Dog
# standing down on the managed-externally marker (gd_tak_managed_externally), so the cluster
# guard alone starts and judges each member. (The Cluster operations page is this repository's
# own site, cluster_ops_site.) The release 10-defaults.yml pins does not have it yet, so this
# asks for a repository and a branch or tag, and checks them now with a shallow clone rather
# than halfway through the build: the same check as roles/infratak and
# tasks/infratak_upgrade_host.yml.
# Sets INFRATAK_REPO, INFRATAK_REF and INFRATAK_VERSION_STR for the caller to save and to
# write with
#   set_site_var infratak_repo "\"$INFRATAK_REPO\""   (and infratak_version, infratak_version_str)
# A single server keeps the pinned release: the caller does not ask, and unsets the three.
# Offered when there is no earlier answer: the public branch with the marker on a current
# infra-TAK (the change offered upstream), without the old fork's Guard Dog cluster features.
INFRATAK_CLUSTER_REPO_DEFAULT="https://github.com/javexed/infra-TAK.git"
INFRATAK_CLUSTER_REF_DEFAULT="upstream/tak-managed-externally-dev"
ask_infratak_source() {
  local root="${REPO_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}"
  local defaults="$root/ansible/inventory/group_vars/all/10-defaults.yml" tmp version keep
  local pinned_repo pinned_ref
  pinned_repo="$(sed -nE 's/^infratak_repo:[[:space:]]*"?([^"]*)"?.*/\1/p' "$defaults" 2>/dev/null || true)"
  pinned_ref="$(sed -nE 's/^infratak_version:[[:space:]]*"?([^"]*)"?.*/\1/p' "$defaults" 2>/dev/null || true)"
  note "A cluster needs infra-TAK with cluster support: Guard Dog standing down on the"
  note "managed-externally marker, so the cluster guard runs each member. The pinned release"
  note "($pinned_ref) does not have it yet: give a repository and branch or tag that does."
  note "Offered: $INFRATAK_CLUSTER_REF_DEFAULT of $INFRATAK_CLUSTER_REPO_DEFAULT."
  while true; do
    ask INFRATAK_REPO "infra-TAK repository (git URL)" "${INFRATAK_REPO:-$INFRATAK_CLUSTER_REPO_DEFAULT}"
    ask INFRATAK_REF "Branch or tag" "${INFRATAK_REF:-$INFRATAK_CLUSTER_REF_DEFAULT}"
    tmp="$(mktemp -d)"
    if ! git clone --quiet --depth 1 --branch "$INFRATAK_REF" -- "$INFRATAK_REPO" "$tmp/infra-TAK" 2>/dev/null; then
      rm -rf -- "$tmp"
      bad "Could not clone $INFRATAK_REF from $INFRATAK_REPO."
      keep=no
      ask_yn keep "Use it anyway, unchecked? (Ansible checks it on the hosts.)" no
      [[ "$keep" == yes ]] || continue
      ask INFRATAK_VERSION_STR "Its version, as app.py's VERSION says (such as 10.4.13-alpha)" "${INFRATAK_VERSION_STR:-}"
      return 0
    fi
    version="$(sed -nE 's/^VERSION[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$tmp/infra-TAK/app.py" | head -1)"
    if grep -q gd_tak_managed_externally "$tmp/infra-TAK/scripts/guarddog/_gd-tak-lib.sh" 2>/dev/null; then
      # The old fork's Guard Dog would start and watch the members itself: the guard then waits
      # (roles/tak_cluster_guard, detect.yml) until infratak-upgrade.yml moves to a build without it.
      if [[ -f "$tmp/infra-TAK/scripts/guarddog/tak-cluster-watch.sh" ]]; then
        note "It still has the old fork's Guard Dog cluster features: the cluster guard waits until"
        note "infratak-upgrade.yml moves the members to a build without them."
      fi
      rm -rf -- "$tmp"
      INFRATAK_VERSION_STR="$version"
      good "infra-TAK ${version:-of unknown version}, with cluster support."
      return 0
    fi
    rm -rf -- "$tmp"
    bad "infra-TAK ${version:-of unknown version} at $INFRATAK_REF has no cluster support."
  done
}

# ask_console_access DEFAULT_CIDR
#
# A cluster's management VM runs the infra-TAK console with its Cluster operations page
# (ansible/cluster-ops.yml). infra-TAK's start.sh opens the console's port to everyone; this
# asks who may reach it. Sets CONSOLE_ALLOW (comma-separated CIDRs, or "any") for the
# caller's saved answers, and CONSOLE_ALLOW_YAML for the caller to write with
#   set_site_var cluster_ops_console_allow_from "$CONSOLE_ALLOW_YAML"   ([] = start.sh's rule)
console_access_help() {
  note "management network - port 5001 only from the networks you give (comma-separated"
  note "                     CIDRs): where the people who run cluster operations sit, or"
  note "                     their jump host. The page can patch, restart and change the"
  note "                     whole cluster, behind the console's admin password."
  note "anywhere           - infra-TAK's own rule: 5001 open to every address that can"
  note "                     reach the VM. Fine when the VM's network is itself closed."
}
ask_console_access() {
  local def="$1" choice cidrs c ok list
  local ca_mgmt="management network - only from the networks you give"
  local ca_any="anywhere - infra-TAK's default"
  [[ "${CONSOLE_ALLOW:-}" == any ]] && choice="$ca_any" || choice="$ca_mgmt"
  ask_explained choice "Who may reach the management VM's infra-TAK console (port 5001)?" \
    console_access_help "$ca_mgmt" "$ca_any"
  if [[ "$choice" == "$ca_any" ]]; then
    CONSOLE_ALLOW=any
    CONSOLE_ALLOW_YAML="[]"
    return
  fi
  [[ "${CONSOLE_ALLOW:-any}" == any ]] && CONSOLE_ALLOW="$def"
  while true; do
    ask CONSOLE_ALLOW "Management network(s), comma-separated CIDRs" "$CONSOLE_ALLOW"
    CONSOLE_ALLOW="${CONSOLE_ALLOW// /}"
    ok=yes; cidrs=""
    IFS=, read -r -a list <<<"$CONSOLE_ALLOW"
    for c in "${list[@]}"; do
      valid_cidr "$c" || { note "Not a CIDR: $c"; ok=no; }
      cidrs+="${cidrs:+, }'$c'"
    done
    [[ "$ok" == yes && -n "$cidrs" ]] && break
    CONSOLE_ALLOW="$def"
  done
  # shellcheck disable=SC2034  # the caller's to read
  CONSOLE_ALLOW_YAML="[$cidrs]"
}

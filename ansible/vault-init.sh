#!/usr/bin/env bash
# Create the ansible-vault file the playbooks read, by asking for each secret.
#
#   ./vault-init.sh [PG_ADMIN_USER]      # run from ansible/, where the playbooks run
#
# Called by ../provision.sh secrets, on whichever machine runs Ansible - the vault lives
# there and nowhere else. Nothing is written in the clear: the answers go into a file in
# a private temporary directory, are encrypted into place, and the temporary file is
# removed whether or not that worked.
set -euo pipefail

VAULT="inventory/group_vars/all/99-vault.yml"
PG_USER_DEFAULT="${1:-}"
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
command -v ansible-vault >/dev/null || { echo "ansible-vault is not installed here." >&2; exit 1; }
[[ -e "$VAULT" ]] && { echo "$VAULT already exists - use ansible-vault edit." >&2; exit 1; }

TMP="$(mktemp -d)"
chmod 700 "$TMP"
trap 'rm -rf -- "$TMP"' EXIT

# secret VAR "prompt" MINLEN [optional]
secret() {
  local var="$1" prompt="$2" min="$3" optional="${4:-}" a b
  while :; do
    read -rsp "  $prompt: " a; echo
    if [[ -z "$a" && -n "$optional" ]]; then printf -v "$var" '%s' ""; return; fi
    if (( ${#a} < min )); then echo "  At least $min characters."; continue; fi
    read -rsp "  Again: " b; echo
    [[ "$a" == "$b" ]] && { printf -v "$var" '%s' "$a"; return; }
    echo "  Those do not match."
  done
}
# A generated password: 24 characters with at least one of each class, which satisfies
# every policy it meets - Flexible Server (three of four classes), the console (12+) and
# TAK's own webadmin rule (15+, all four). The symbols avoid quotes, backslash, $, & and
# angle brackets, so the value survives YAML, a shell and CoreConfig's XML unescaped.
generate() {
  local lower upper digit sym rest
  lower=$(LC_ALL=C tr -dc 'a-z' </dev/urandom | head -c 1)
  upper=$(LC_ALL=C tr -dc 'A-Z' </dev/urandom | head -c 1)
  digit=$(LC_ALL=C tr -dc '0-9' </dev/urandom | head -c 1)
  sym=$(LC_ALL=C tr -dc '_.@+=-' </dev/urandom | head -c 1)
  rest=$(LC_ALL=C tr -dc 'A-Za-z0-9_.@+=-' </dev/urandom | head -c 20)
  # Shuffle the class characters into the rest in pure bash. shuf is GNU-only - on macOS
  # it does not exist, and inside $(...) set -e does not apply, so the old pipeline
  # silently produced a one-character "password". The characters themselves come from
  # /dev/urandom; $RANDOM only decides their order.
  local pool="$upper$digit$sym$rest" out="" i
  while (( ${#pool} > 0 )); do
    i=$(( RANDOM % ${#pool} ))
    out+="${pool:i:1}"
    pool="${pool:0:i}${pool:i+1}"
  done
  # A letter first: a value starting with - reads as an option to az and most CLIs.
  printf '%s%s' "$lower" "$out"
}
# secret_or_generate VAR "prompt" MINLEN - Enter generates one.
secret_or_generate() {
  local var="$1" prompt="$2" min="$3" a b
  while :; do
    read -rsp "  $prompt - Enter to generate: " a; echo
    if [[ -z "$a" ]]; then
      a="$(generate)"
      # Never store a short value if generation failed part-way.
      if (( ${#a} < 24 )); then echo "  Password generation failed (got ${#a} characters)." >&2; exit 1; fi
      printf -v "$var" '%s' "$a"; echo "    generated"; return
    fi
    if (( ${#a} < min )); then echo "  At least $min characters."; continue; fi
    read -rsp "  Again: " b; echo
    [[ "$a" == "$b" ]] && { printf -v "$var" '%s' "$a"; return; }
    echo "  Those do not match."
  done
}
# YAML single-quoted scalar: the only escape is '' for '.
q() { printf "'%s'" "${1//\'/\'\'}"; }

echo
echo "Vault password - asked for on every playbook run after preflight. Save it."
secret VAULT_PW "Vault password" 8
echo
echo "Database administrator - the login, and the password the server has or will have."
echo "Type the current one, or generate one and then set it on the server - reading it"
echo "back with the ansible-vault view command printed at the end:"
echo "  az postgres flexible-server update -g <rg> -n <server> --admin-password '<new>'"
read -rp "  Admin login [${PG_USER_DEFAULT:-}]: " PG_USER
PG_USER="${PG_USER:-$PG_USER_DEFAULT}"
[[ -n "$PG_USER" ]] || { echo "  The admin login is required." >&2; exit 1; }
secret_or_generate PG_PW "Admin password" 8
echo
echo "New passwords - generating is the better default; nobody needs to remember them:"
secret_or_generate CONSOLE_PW "infra-TAK console admin (12+ characters)" 12
secret_or_generate PG_APP_PW "TAK's own database user (martiuser)" 8
secret_or_generate WEBADMIN_PW "TAK webadmin (15+, upper, lower, digit, symbol)" 15
echo
echo "Certificate share key - Enter to leave it for later. On Azure:"
echo "  az storage account keys list -g <rg> -n <account> --query [0].value -o tsv"
secret CERTSTORE_KEY "Storage account key" 1 optional

# The rest only a cluster or a Patroni database reads. Generated without asking: the two
# logins among them (Nuthatch, Grafana) are read back from the vault like the console's.
gen24() {
  local a; a="$(generate)"
  (( ${#a} >= 24 )) || { echo "  Password generation failed (got ${#a} characters)." >&2; exit 1; }
  printf -v "$1" '%s' "$a"
}
for v in REPL_PW REWIND_PW PATRONI_PW NUTHATCH_PW GRAFANA_PW OTEL_PG_PW; do gen24 "$v"; done
echo "  Generated the Patroni, Nuthatch, Grafana and collector passwords."

umask 077
{
  echo "---"
  echo "# Created by vault-init.sh. Edit with: ansible-vault edit $VAULT"
  echo "console_admin_password: $(q "$CONSOLE_PW")"
  echo "pg_admin_user: $(q "$PG_USER")"
  echo "pg_admin_password: $(q "$PG_PW")"
  echo "pg_app_password: $(q "$PG_APP_PW")"
  echo "certstore_key: $(q "$CERTSTORE_KEY")"
  echo "tak_webadmin_password: $(q "$WEBADMIN_PW")"
  echo "authentik_db_password: ''"
  echo "appinsights_connection_string: ''"
  echo "pg_replication_password: $(q "$REPL_PW")"
  echo "pg_rewind_password: $(q "$REWIND_PW")"
  echo "patroni_restapi_password: $(q "$PATRONI_PW")"
  echo "nuthatch_admin_password: $(q "$NUTHATCH_PW")"
  echo "grafana_admin_password: $(q "$GRAFANA_PW")"
  echo "otel_postgres_password: $(q "$OTEL_PG_PW")"
} > "$TMP/vault.yml"
printf '%s' "$VAULT_PW" > "$TMP/pw"
unset VAULT_PW PG_PW CONSOLE_PW PG_APP_PW WEBADMIN_PW CERTSTORE_KEY \
  REPL_PW REWIND_PW PATRONI_PW NUTHATCH_PW GRAFANA_PW OTEL_PG_PW

# The password typed here, and no other: one set in the environment as well (a password file
# kept for later runs) is a second vault ID, and ansible-vault refuses to choose between them.
env -u ANSIBLE_VAULT_PASSWORD_FILE -u ANSIBLE_VAULT_IDENTITY_LIST \
  ansible-vault encrypt --vault-password-file "$TMP/pw" --output "$VAULT" "$TMP/vault.yml" >/dev/null
echo
echo "  Wrote $VAULT, encrypted."
echo "  To read a password back - the console login, or the database admin to set on the"
echo "  server - from ansible/:"
echo "    ANSIBLE_CONFIG=\$PWD/ansible.cfg ansible-vault view $VAULT"

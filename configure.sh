#!/usr/bin/env bash
# Pick a platform and configure a deployment.
#
#   ./configure.sh                 # ask which platform, then hand over to it
#   ./configure.sh azure           # skip the question
#   ./configure.sh proxmox --what-if
#
# Platforms are discovered, not hardcoded: every iac/<name>/platform.conf declares one.
# Adding a target means adding a directory with a platform.conf and a configure.sh in
# it; this file does not change.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export REPO_ROOT
# shellcheck source=iac/lib/ask.sh
source "$REPO_ROOT/iac/lib/ask.sh"
ask_trap_int    # Ctrl-C leaves one clean line, not a half-drawn prompt

# --- discover ----------------------------------------------------------------

declare -a IDS=() LABELS=() DIRS=()
for conf in "$REPO_ROOT"/iac/*/platform.conf; do
  [[ -e "$conf" ]] || continue
  # Read in a subshell so one platform's variables cannot leak into the next.
  while IFS=$'\t' read -r id label; do
    IDS+=("$id"); LABELS+=("$label"); DIRS+=("$(dirname -- "$conf")")
  done < <(
    # shellcheck source=/dev/null
    source "$conf"
    printf '%s\t%s\n' "${PLATFORM_ID:-}" "${PLATFORM_LABEL:-$PLATFORM_ID}"
  )
done

if (( ${#IDS[@]} == 0 )); then
  bad "No platforms found. Expected at least one iac/*/platform.conf."
  exit 1
fi

# --- choose ------------------------------------------------------------------

WANT="${1:-}"
if [[ -n "$WANT" && "$WANT" != -* ]]; then
  shift
else
  WANT=""
fi

PICK=""
if [[ -n "$WANT" ]]; then
  for i in "${!IDS[@]}"; do
    [[ "${IDS[$i]}" == "$WANT" ]] && PICK="$i"
  done
  if [[ -z "$PICK" ]]; then
    bad "Unknown platform: $WANT"
    note "Known: ${IDS[*]}"
    # The commonest way to get here is pasting the whole suggested command after
    # ./configure.sh rather than running it on its own.
    case "$WANT" in
      ./*|/*|*.sh)
        note "That looks like a command, not a platform. Run it on its own line." ;;
    esac
    exit 2
  fi
else
  say "Where is this being deployed?"
  for i in "${!IDS[@]}"; do printf '  %d) %s\n' "$((i+1))" "${LABELS[$i]}"; done
  while true; do
    _ask_read reply "Choose 1-${#IDS[@]}: "
    if [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= ${#IDS[@]} )); then
      PICK="$((reply-1))"; break
    fi
    note "Enter a number between 1 and ${#IDS[@]}."
  done
fi

DIR="${DIRS[$PICK]}"
ID="${IDS[$PICK]}"
# shellcheck source=/dev/null
source "$DIR/platform.conf"

[[ -x "$DIR/${PLATFORM_CONFIGURE}" ]] || {
  bad "$DIR/${PLATFORM_CONFIGURE} is missing or not executable."
  exit 1
}

# Choosing here is also what tells Ansible which roles apply, so the two can never
# disagree because somebody forgot to edit a variable.
set_ansible_platform "$ID"

say "Configuring: ${LABELS[$PICK]}"

# Where the user actually is. We cd into the platform directory, but they do not, so the
# platform script needs this to print commands that work from where they are standing.
export CONFIGURE_INVOKED_FROM="$PWD"
cd "$DIR"
# No trailing "next step" from here. The platform script prints its own, which is
# longer and actually current, and then asks what to do - so adding one line after it
# told the user to run a dry run they had just been offered or had just run. exec:
# the platform script owns the terminal and the exit code from here on.
exec ./"${PLATFORM_CONFIGURE}" "$@"

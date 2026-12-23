#!/bin/bash
# The TAK cluster guard's watch: one member of a native TAK Server cluster, checked every 20 s
# (tak-cluster-guard-watch.timer) against itself and the rest of its cluster. Managed by
# cluster-TAK. Each member judges and acts on itself only: it reads the other members (their
# NATS port, their /cluster page) but never changes anything on them. What it finds goes to
# $TCG_STATE/cluster-state.json, which the health endpoint (health.py) answers from.
#
# 0. ARE THIS MEMBER'S COMPONENTS RUNNING?  (infra-TAK's single-server watches stand down on
#    a member: its console marker, /etc/infratak/tak-managed-externally.)
#    - takserver-messaging failed to start (a busy boot): start the member again.
#    - a component's JVM missing for 3 minutes while messaging's unit is up: restart the
#      member; only the API missing restarts the API alone (clients on 8089 stay connected).
#    - 8089 not listening for 5 minutes while messaging's unit is up: restart the member.
#    - "OutOfMemoryError: Java heap space" new in messaging's or the API's log: restart it.
#    A unit stopped (not failed) is someone's planned stop, and is left alone.
#
# 1. CAN THIS HOST SEE MOST OF THE CLUSTER?  The members are the NATS servers in cluster.json
#    (one per member); one counts when its NATS port accepts a connection. Fewer than half,
#    2 checks in a row: quorum_ok=false, /health 503, the load balancers move the clients to
#    the majority. TAK keeps running. Reaching none is a NATS outage, not a split, and never
#    fails the quorum. Only enforced with 3 or more members.
#
# 2. IS MESSAGING STILL ON NATS?  TAK's NATS client gives up after about two minutes without a
#    server and never reconnects. No ESTABLISHED connection from messaging to a NATS server
#    that accepts a new one, while NATS answers: 2 checks -> /health 503; 3 minutes ->
#    restart messaging only. No NATS server at all: alert, never a restart.
#
# 3. IS THIS HOST'S IGNITE SERVER IN THE BIG GRID?  Ignite never merges grids a split left
#    behind. This host's server in a grid of less than half the members, while this host
#    reaches a majority and another member reports a bigger grid holding a majority:
#    /health 503 at once, and after 2 minutes stop this member's TAK, restart the Ignite
#    server, wait for it to join, start TAK again.
#
# 4. THE SAME USERS AS THE OTHERS?  A digest of UserAuthenticationFile.xml's users, published
#    at /cluster and compared with the others'; differing from all that answer for 3 minutes:
#    alert only (which copy is right is for a person to say).
#
# 5. DO NEW CLIENTS GET THEIR SUBSCRIPTIONS?  A new "Remote exception adding subscription" in
#    messaging's log since the last check: /health 503 for this check, never a restart.
#
# 6. DOES COT GET THROUGH ON THIS MEMBER?  With a canary certificate ($TCG_CANARY_DIR), the
#    canary (tak-cluster-guard-canary.service) sends from one connection on this member's
#    8089 to another every 20 s. 2 misses in a row -> /health 503; missing for 3 minutes while
#    this host reaches a majority -> stop this member's components and start them in order.
#    Missing most other members' canaries for 3 minutes while local delivery works: alert only.
#
# Restarts: 15 minutes after boot and 10 after TAK started (a failed start: 20 minutes after
# boot), 15 minutes apart, at most 3 a day, never while draining or in the minority.
# shellcheck source=lib.sh
. "${TCG_DIR:-/opt/tak-cluster-guard}/lib.sh" || exit 0

STATE_DIR="$TCG_STATE"
STATE_FILE="$STATE_DIR/cluster-state.json"
QUORUM_BAD="$STATE_DIR/quorum_bad"
QUORUM_ALERTED="$STATE_DIR/quorum_alerted"
NATS_BAD="$STATE_DIR/nats_link_bad"
NATSDOWN_ALERTED="$STATE_DIR/nats_down_alerted"
GRID_BAD="$STATE_DIR/grid_bad"
CAP_LOGGED="$STATE_DIR/cap_logged"
USERS_BAD="$STATE_DIR/users_bad"
USERS_ALERTED="$STATE_DIR/users_alerted"
PROCS_BAD="$STATE_DIR/procs_bad"
PORT_BAD="$STATE_DIR/port_8089_bad"
OOM_POS="$STATE_DIR/oom_pos"
DELIVERY_CROSS_BAD="$STATE_DIR/delivery_cross_bad"
DELIVERY_CROSS_ALERTED="$STATE_DIR/delivery_cross_alerted"
DELIVERY_ALERTED="$STATE_DIR/delivery_alerted"
CANARY_STATE="$STATE_DIR/canary-state.json"
CANARY_UNIT="tak-cluster-guard-canary.service"
LAST_RESTART_FILE="$STATE_DIR/last_restart_time"
RESTART_LOCK="$STATE_DIR/restart.lock"
DAILY_COUNT_FILE="$STATE_DIR/restart_count_24h"
DAILY_WINDOW_FILE="$STATE_DIR/restart_window"
MAX_DAILY_RESTARTS=3
CHECK_EVERY=20
QUORUM_CHECKS=2                          # minority -> /health 503
NATS_DRAIN_CHECKS=2                      # no NATS link -> /health 503
NATS_CHECKS=$(( 180 / CHECK_EVERY ))     # no NATS link -> restart messaging
PROCS_CHECKS=$(( 180 / CHECK_EVERY ))    # a component missing -> restart
PORT_CHECKS=$(( 300 / CHECK_EVERY ))     # 8089 not listening -> restart
MIN_UPTIME_SECS=900
FAILED_START_UPTIME_SECS=1200
STARTUP_GRACE=600
COOLDOWN_SECS=900
USERS_CHECKS=$(( 180 / CHECK_EVERY ))
GRID_CHECKS=$(( 120 / CHECK_EVERY ))
DELIVERY_MISSES=2
DELIVERY_RESTART_SECS=180
DELIVERY_CROSS_CHECKS=$(( 180 / CHECK_EVERY ))
USERFILE="$TAK_HOME/UserAuthenticationFile.xml"
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'

mkdir -p "$STATE_DIR" "$TCG_LOGDIR"

if ! tcg_member; then
  rm -f "$STATE_FILE"
  systemctl is-active --quiet "$CANARY_UNIT" 2>/dev/null && systemctl stop "$CANARY_UNIT"
  exit 0
fi

_count() {      # _count <file> up|reset -> prints the new value
  local _v=0
  if [ "$2" = up ]; then
    _v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 6)
    _v=$(( ${_v:-0} + 1 ))
    echo "$_v" > "$1"
  else
    rm -f "$1"
  fi
  echo "$_v"
}

# _new_lines <file> <posfile> <pattern> -> how many new lines match since the last check (a
# rotated or truncated file is read whole; the first look only records where it ends).
_new_lines() {
  local _ino _size _pino _psize _from _n=0
  [ -f "$1" ] || { echo 0; return; }
  read -r _ino _size < <(stat -c '%i %s' "$1" 2>/dev/null)
  read -r _pino _psize < <(cat "$2" 2>/dev/null)
  if [ -n "$_pino" ]; then
    _from=1
    [ "$_ino" = "$_pino" ] && [ "${_psize:-0}" -le "${_size:-0}" ] && _from=$(( ${_psize:-0} + 1 ))
    _n=$(tail -c "+$_from" "$1" 2>/dev/null | grep -cF "$3")
  fi
  echo "$_ino $_size" > "$2"
  echo "${_n:-0}"
}

# ── 1. Members this host can reach ──────────────────────────────────────────
mapfile -t ENDPOINTS < <(tcg_nats_endpoints)
MEMBERS=${#ENDPOINTS[@]}
declare -A NATS_PORTS=()
for _e in "${ENDPOINTS[@]}"; do
  read -r _h _p <<< "$_e"
  NATS_PORTS[$_p]=1
done
# All at once: a member that does not answer costs the probe's 4 s.
REACHABLE=$(
  for _e in "${ENDPOINTS[@]}"; do
    read -r _h _p <<< "$_e"
    { tcg_tcp_up "$_h" "$_p" && echo up; } &
  done
  wait
)
REACHABLE=$(grep -c up <<< "$REACHABLE")

QUORUM_ENFORCED=false
[ "$MEMBERS" -ge 3 ] && QUORUM_ENFORCED=true
QUORUM_OK=true
if [ "$QUORUM_ENFORCED" = true ] && [ "$REACHABLE" -gt 0 ] && [ $((REACHABLE * 2)) -le "$MEMBERS" ]; then
  [ "$(_count "$QUORUM_BAD" up)" -ge "$QUORUM_CHECKS" ] && QUORUM_OK=false
else
  _count "$QUORUM_BAD" reset >/dev/null
fi
MAJORITY=0
[ "$MEMBERS" -gt 0 ] && [ "$REACHABLE" -gt 0 ] && [ $((REACHABLE * 2)) -gt "$MEMBERS" ] && MAJORITY=1

# ── 0. This member's components ─────────────────────────────────────────────
TAK_UP=0
TAK_SETTLED=0
UPTIME=$(tcg_uptime)
if tcg_running; then
  TAK_UP=1
  _started=$(tcg_started_monotonic)
  if [ "$UPTIME" -ge "$MIN_UPTIME_SECS" ] && { [ -z "$_started" ] || [ $((UPTIME - _started)) -ge "$STARTUP_GRACE" ]; }; then
    TAK_SETTLED=1
  fi
fi
DRAINING=false
[ -e "$TCG_DRAIN_FLAG" ] && DRAINING=true

START_FAILED=0
systemctl is-failed --quiet takserver-messaging 2>/dev/null && START_FAILED=1
MISSING=""
PROCS_FAILS=0
PORT_FAILS=0
OOM_NEW=""
if [ "$TAK_SETTLED" = 1 ]; then
  for _c in $TCG_COMPONENTS; do
    pgrep -u tak -f "$(tcg_component_pattern "$_c")" >/dev/null 2>&1 || MISSING="$MISSING $_c"
  done
  MISSING="${MISSING# }"
  if [ -n "$MISSING" ]; then PROCS_FAILS=$(_count "$PROCS_BAD" up); else _count "$PROCS_BAD" reset >/dev/null; fi
  if ss -ltnH "sport = :8089" 2>/dev/null | grep -q LISTEN; then
    _count "$PORT_BAD" reset >/dev/null
  else
    PORT_FAILS=$(_count "$PORT_BAD" up)
  fi
  for _c in messaging api; do
    case " $TCG_COMPONENTS " in *" $_c "*) ;; *) continue ;; esac
    [ "$(_new_lines "$TAK_HOME/logs/takserver-$_c.log" "$OOM_POS.$_c" 'OutOfMemoryError: Java heap space')" -gt 0 ] \
      && OOM_NEW="$OOM_NEW $_c"
  done
  OOM_NEW="${OOM_NEW# }"
else
  _count "$PROCS_BAD" reset >/dev/null
  _count "$PORT_BAD" reset >/dev/null
fi

# ── 2. Is messaging connected to NATS? ──────────────────────────────────────
NATS_LINK="unknown"
if [ "$TAK_UP" = 1 ]; then
  _pid=$(pgrep -u tak -o -f "$(tcg_component_pattern messaging)" 2>/dev/null)
  _conns=$(ss -tnpH state established 2>/dev/null)
  if [ -n "$_pid" ] && [ -n "$_conns" ]; then
    # A socket to a NATS port is not enough: cut off without a reset it stays ESTABLISHED
    # while every message through it is lost. The server at its other end must also accept
    # a new connection from this host.
    NATS_LINK="down"
    while read -r _peer; do
      _pp=${_peer##*:}; _ph=${_peer%:*}; _ph=${_ph#[}; _ph=${_ph%]}; _ph=${_ph#::ffff:}
      [ -n "${NATS_PORTS[$_pp]:-}" ] || continue
      tcg_tcp_up "$_ph" "$_pp" && { NATS_LINK="up"; break; }
    done < <(printf '%s\n' "$_conns" | grep -F "pid=$_pid," \
               | awk '{ for (i = 2; i <= NF; i++) if ($i ~ /^users:/) print $(i - 1) }')
  fi
fi
NATS_LINK_OK=true
if [ "$NATS_LINK" = down ] && [ "$REACHABLE" -gt 0 ] && [ "$TAK_SETTLED" = 1 ]; then
  [ "$(_count "$NATS_BAD" up)" -ge "$NATS_DRAIN_CHECKS" ] && NATS_LINK_OK=false
elif [ "$NATS_LINK" = up ]; then
  _count "$NATS_BAD" reset >/dev/null
fi
NATS_FAILS=$(cat "$NATS_BAD" 2>/dev/null || echo 0)

# ── 3. Is this host's Ignite server in the big grid? ───────────────────────
_is_self() {
  local _a
  _a=$(getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 { print $1 }')
  ip -o addr show 2>/dev/null | grep -qwF "${_a:-$1}"
}
# The other members' /cluster pages, one per line (empty when one did not answer).
PEER_PAGES=""
_d=$(mktemp -d /tmp/tcg-peers.XXXXXX) && {
  _i=0
  for _e in "${ENDPOINTS[@]}"; do
    read -r _h _p <<< "$_e"
    _is_self "$_h" && continue
    _i=$((_i + 1))
    curl -s --max-time 4 "http://$_h:$TCG_HEALTH_PORT/cluster" > "$_d/$_i" 2>/dev/null &
  done
  wait
  for ((; _i > 0; _i--)); do
    PEER_PAGES+="$(tr -d '\n' < "$_d/$_i" 2>/dev/null)"$'\n'
  done
  rm -rf "${_d:?}"
}
_GRID_ELSEWHERE=""
_grid_elsewhere() {
  if [ -z "$_GRID_ELSEWHERE" ]; then
    local _g _page
    _GRID_ELSEWHERE=0
    while IFS= read -r _page; do
      _g=$(printf '%s' "$_page" \
           | python3 -c 'import json,sys; v=json.load(sys.stdin).get("grid_servers"); print(v if type(v) is int else "")' 2>/dev/null)
      case "$_g" in ''|*[!0-9]*) continue ;; esac
      [ "$_g" -gt "$_GRID_ELSEWHERE" ] && _GRID_ELSEWHERE=$_g
    done <<< "$PEER_PAGES"
  fi
  echo "$_GRID_ELSEWHERE"
}
GRID_SERVERS=null
GRID_OK=true
GRID_REJOIN=0
if [ -n "$TCG_IGNITE_UNIT" ] && [ "$QUORUM_ENFORCED" = true ] \
   && systemctl is-active --quiet "$TCG_IGNITE_UNIT" 2>/dev/null; then
  _n=$(journalctl -u "$TCG_IGNITE_UNIT" --since "-12h" -o cat --no-pager 2>/dev/null \
       | grep -o 'Topology snapshot \[ver=[0-9]*, locNode=[^,]*, servers=[0-9]*' | tail -1 | grep -o '[0-9]*$')
  if [ -n "$_n" ]; then
    GRID_SERVERS=$_n
    if [ $((_n * 2)) -lt "$MEMBERS" ] && [ "$MAJORITY" = 1 ] \
       && [ "$(_grid_elsewhere)" -gt "$_n" ] && [ $(( $(_grid_elsewhere) * 2 )) -gt "$MEMBERS" ]; then
      GRID_OK=false
      [ "$(_count "$GRID_BAD" up)" -ge "$GRID_CHECKS" ] && GRID_REJOIN=1
    else
      _count "$GRID_BAD" reset >/dev/null
    fi
  fi
fi

# ── 4. Same users as the other members? ─────────────────────────────────────
USERFILE_DIGEST=$(python3 - "$USERFILE" <<'PY' 2>/dev/null
import hashlib, json, re, sys
try:
    text = re.sub(r"<!--.*?-->", "", open(sys.argv[1]).read(), flags=re.S)
except OSError:
    sys.exit(0)
users = []
for m in re.finditer(r"<User\b([^>]*?)(/>|>(.*?)</User>)", text, re.S):
    attrs = dict(re.findall(r'([A-Za-z]+)="([^"]*)"', m.group(1)))
    body = m.group(3) or ""
    groups = sorted(re.findall(r"<(groupList(?:IN|OUT)?)\b[^>]*>([^<]*)<", body))
    users.append([attrs.get("identifier", ""), attrs.get("role", ""), attrs.get("fingerprint", ""),
                  attrs.get("password", ""), groups])
print(hashlib.sha256(json.dumps(sorted(users)).encode()).hexdigest()[:16])
PY
)
USERS_OK=true
USERS_AGREE=null
USERS_PEERS=0
USERS_STATE=unknown
if [ -n "$USERFILE_DIGEST" ]; then
  _agree=0
  while IFS= read -r _page; do
    _dg=$(printf '%s' "$_page" \
          | python3 -c 'import json,sys; print(json.load(sys.stdin).get("userfile") or "")' 2>/dev/null)
    case "$_dg" in ''|*[!0-9a-f]*) continue ;; esac
    USERS_PEERS=$((USERS_PEERS + 1))
    [ "$_dg" = "$USERFILE_DIGEST" ] && _agree=$((_agree + 1))
  done <<< "$PEER_PAGES"
  USERS_AGREE=$_agree
  if [ "$USERS_PEERS" -gt 0 ]; then
    USERS_STATE=agree
    [ "$_agree" -eq 0 ] && USERS_STATE=differ
  fi
  if [ "$USERS_PEERS" -gt 0 ] && [ "$_agree" -eq 0 ]; then
    [ "$(_count "$USERS_BAD" up)" -ge "$USERS_CHECKS" ] && USERS_OK=false
  else
    _count "$USERS_BAD" reset >/dev/null
  fi
fi

# ── 5. Are new clients getting their subscriptions? ─────────────────────────
SUBS_FAILED=$(_new_lines "$TAK_HOME/logs/takserver-messaging.log" "$STATE_DIR/subs_pos" 'Remote exception adding subscription')
SUBS_OK=true
if [ "${SUBS_FAILED:-0}" -gt 0 ]; then
  SUBS_OK=false
  tcg_log cluster "$SUBS_FAILED new client(s) could not subscribe — /health answers 503 for this check"
fi

# ── 6. Does CoT get through on this member? ─────────────────────────────────
DELIVERY=off
DELIVERY_OK=true
DELIVERY_RESTART=0
DELIVERY_MISSED_FOR=0
CANARY_NAME=""
CANARY_SEQ=null
DELIVERY_PEERS=null
DELIVERY_PEERS_SEEN=null
_misses=0
if [ -f "$TCG_CANARY_DIR/client.pem" ] && [ -f "$TCG_CANARY_DIR/client.key" ] && [ -f "$TCG_CANARY_DIR/ca.pem" ]; then
  systemctl is-active --quiet "$CANARY_UNIT" 2>/dev/null || systemctl start --no-block "$CANARY_UNIT"
  DELIVERY=unknown
  read -r _last _misses _since _name _seq _seen < <(python3 - "$CANARY_STATE" <<'PY' 2>/dev/null
import json, re, sys, time
try:
    s = json.load(open(sys.argv[1]))
    age = time.time() - float(s.get("at", 0))
    if age > max(90, 3 * float(s.get("interval", 20))):
        raise ValueError("stale")
    name = s.get("name") or ""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", name):
        raise ValueError("name")
    seen = [p for p in s.get("peers_seen") or [] if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", str(p))]
    print(s.get("last") or "unknown", int(s.get("misses_in_row") or 0), int(s.get("missed_since") or 0),
          name, int(s.get("seq") or 0), ",".join(seen) or "-")
except Exception:
    print("unknown 0 0 - 0 -")
PY
)
  if [ "${_name:--}" != - ]; then
    CANARY_NAME=$_name
    CANARY_SEQ=$_seq
  fi
  case "$_last" in
    unconnected) DELIVERY=unconnected ;;
    ok|missed)
      DELIVERY=ok
      if [ "${_misses:-0}" -ge "$DELIVERY_MISSES" ]; then
        DELIVERY=failing
        DELIVERY_OK=false
        [ "${_since:-0}" -gt 0 ] && DELIVERY_MISSED_FOR=$(( $(date +%s) - _since ))
        if [ "$DELIVERY_MISSED_FOR" -ge "$DELIVERY_RESTART_SECS" ] && [ "$MAJORITY" = 1 ]; then
          DELIVERY_RESTART=1
        fi
      fi ;;
  esac
  if [ "$DELIVERY" = ok ]; then
    _expected=$(printf '%s' "$PEER_PAGES" | python3 -c '
import json, re, sys
for line in sys.stdin:
    try:
        n = json.loads(line).get("canary_name") or ""
    except Exception:
        continue
    if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", n):
        print(n)' 2>/dev/null)
    DELIVERY_PEERS=0
    DELIVERY_PEERS_SEEN=0
    while IFS= read -r _p; do
      [ -n "$_p" ] || continue
      DELIVERY_PEERS=$((DELIVERY_PEERS + 1))
      case ",$_seen," in *",$_p,"*) DELIVERY_PEERS_SEEN=$((DELIVERY_PEERS_SEEN + 1)) ;; esac
    done <<< "$_expected"
    if [ "$DELIVERY_PEERS" -gt 0 ] && [ $(( (DELIVERY_PEERS - DELIVERY_PEERS_SEEN) * 2 )) -gt "$DELIVERY_PEERS" ]; then
      _count "$DELIVERY_CROSS_BAD" up >/dev/null
    else
      _count "$DELIVERY_CROSS_BAD" reset >/dev/null
    fi
  else
    _count "$DELIVERY_CROSS_BAD" reset >/dev/null
  fi
else
  systemctl is-active --quiet "$CANARY_UNIT" 2>/dev/null && systemctl stop "$CANARY_UNIT"
  rm -f "$CANARY_STATE" "$DELIVERY_CROSS_BAD"
fi
[[ "$CANARY_NAME" =~ $NAME_RE ]] || CANARY_NAME=""

# ── State for /health ───────────────────────────────────────────────────────
_comps_json=$(printf '"%s", ' $TCG_COMPONENTS); _comps_json="[${_comps_json%, }]"
_missing_json="[]"
[ -n "$MISSING" ] && { _missing_json=$(printf '"%s", ' $MISSING); _missing_json="[${_missing_json%, }]"; }
_write_state() {
  printf '{"at": %s, "role": "%s", "components": %s, "members": %s, "reachable": %s, "quorum_enforced": %s, "quorum_ok": %s, "nats_link": "%s", "nats_link_ok": %s, "grid_servers": %s, "grid_ok": %s, "users": "%s", "users_ok": %s, "userfile": "%s", "userfile_peers": %s, "userfile_agree": %s, "subscription_failures": %s, "subscriptions_ok": %s, "delivery": "%s", "delivery_ok": %s, "canary_name": "%s", "canary_seq": %s, "delivery_peers": %s, "delivery_peers_seen": %s, "missing": %s, "draining": %s, "restarting": %s}\n' \
    "$(date +%s)" "$TCG_ROLE" "$_comps_json" "$MEMBERS" "$REACHABLE" "$QUORUM_ENFORCED" "$QUORUM_OK" \
    "$NATS_LINK" "$NATS_LINK_OK" "$GRID_SERVERS" "$GRID_OK" "$USERS_STATE" "$USERS_OK" "$USERFILE_DIGEST" "$USERS_PEERS" "$USERS_AGREE" \
    "${SUBS_FAILED:-0}" "$SUBS_OK" "$DELIVERY" "$DELIVERY_OK" "$CANARY_NAME" "$CANARY_SEQ" "$DELIVERY_PEERS" "$DELIVERY_PEERS_SEEN" \
    "$_missing_json" "$DRAINING" "${1:-false}" > "$STATE_FILE.tmp" && mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}
_write_state

# ── Alerts (never a restart) ────────────────────────────────────────────────
if [ "$QUORUM_OK" = false ] && [ ! -f "$QUORUM_ALERTED" ]; then
  touch "$QUORUM_ALERTED"
  tcg_log cluster "minority: reaches $REACHABLE of $MEMBERS members — /health answers 503"
  tcg_alert "TAK Cluster: $TCG_SERVER is cut off from the cluster" "This TAK Server host can reach only $REACHABLE of the $MEMBERS cluster members.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

Its clients and the clients of the other hosts no longer see each other.
Action taken: /health on this host answers 503, so the load balancers move its clients to the
hosts that still have the majority. TAK Server keeps running; the host reports healthy again as
soon as it reaches most of the cluster."
elif [ "$QUORUM_OK" = true ] && [ -f "$QUORUM_ALERTED" ]; then
  rm -f "$QUORUM_ALERTED"
  tcg_log cluster "majority again: reaches $REACHABLE of $MEMBERS members"
  tcg_alert "TAK Cluster: $TCG_SERVER rejoined the cluster" "This TAK Server host reaches $REACHABLE of the $MEMBERS cluster members again and reports healthy.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)"
fi

if [ "$MEMBERS" -gt 0 ] && [ "$REACHABLE" -eq 0 ] && [ "$TAK_UP" = 1 ]; then
  if [ ! -f "$NATSDOWN_ALERTED" ]; then
    touch "$NATSDOWN_ALERTED"
    tcg_log cluster "no NATS server reachable ($MEMBERS configured) — not restarting"
    tcg_alert "TAK Cluster: no NATS server reachable from $TCG_SERVER" "None of the $MEMBERS NATS servers accepts a connection from this host.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

CoT does not cross between TAK hosts until NATS is back. TAK Server is not restarted for this;
if NATS stays away for more than about two minutes, the cluster guard restarts messaging once
NATS answers again (TAK's NATS client does not reconnect after that)."
  fi
elif [ "$REACHABLE" -gt 0 ]; then
  rm -f "$NATSDOWN_ALERTED"
fi

if [ "$USERS_OK" = false ] && [ "$(cat "$USERS_ALERTED" 2>/dev/null)" != "$USERFILE_DIGEST" ]; then
  echo "$USERFILE_DIGEST" > "$USERS_ALERTED"
  tcg_log cluster "UserAuthenticationFile.xml differs from all $USERS_PEERS other members — not restarting"
  tcg_alert "TAK Cluster: users on $TCG_SERVER differ from the other members" "This host's UserAuthenticationFile.xml does not match the copy on any of the $USERS_PEERS other cluster members that answered.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

Each messaging process uses its own copy from the moment it starts; clients whose user or groups
differ here may land in __ANON__, with no traffic to or from the other hosts.
Action taken: none. Fix: copy the right UserAuthenticationFile.xml (owner tak) here, then restart
takserver-messaging and takserver-api. Compare \"userfile\" at http://<member>:$TCG_HEALTH_PORT/cluster."
elif [ "$USERS_OK" = true ]; then
  rm -f "$USERS_ALERTED"
fi

if [ "$DELIVERY_OK" = false ] && [ ! -f "$DELIVERY_ALERTED" ]; then
  touch "$DELIVERY_ALERTED"
  tcg_log cluster "CoT not delivered on this member: $_misses canary messages missed in a row — /health answers 503"
elif [ "$DELIVERY" = ok ] && [ -f "$DELIVERY_ALERTED" ]; then
  rm -f "$DELIVERY_ALERTED"
  tcg_log cluster "CoT delivered on this member again"
fi

if [ "$(cat "$DELIVERY_CROSS_BAD" 2>/dev/null || echo 0)" -ge "$DELIVERY_CROSS_CHECKS" ] && [ ! -f "$DELIVERY_CROSS_ALERTED" ]; then
  touch "$DELIVERY_CROSS_ALERTED"
  tcg_log cluster "canaries of only $DELIVERY_PEERS_SEEN of $DELIVERY_PEERS other members reach this member — not restarting"
  tcg_alert "TAK Cluster: CoT between $TCG_SERVER and the other members is missing" "CoT sent on this member reaches its own clients, but the delivery canaries of only $DELIVERY_PEERS_SEEN of the $DELIVERY_PEERS other members that run one reached it in the last minute.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

Action taken: none. From one member it is not certain which side is broken: compare
\"delivery_peers_seen\" at http://<member>:$TCG_HEALTH_PORT/cluster on every member, and the Ignite grid."
elif [ "$(cat "$DELIVERY_CROSS_BAD" 2>/dev/null || echo 0)" -eq 0 ]; then
  rm -f "$DELIVERY_CROSS_ALERTED"
fi

# ── Restarts ────────────────────────────────────────────────────────────────
[ "$DRAINING" = false ] || exit 0      # a planned stop is under way
[ "$QUORUM_OK" = true ] || exit 0      # a restart does not mend a network split

ACTION=""
KIND=""
if [ "$TAK_SETTLED" = 1 ]; then
  if [ "$GRID_REJOIN" = 1 ]; then
    KIND=rejoin
    WHY="this host's Ignite server is in a grid of $GRID_SERVERS of $MEMBERS members (left behind by a split) while this host reaches $REACHABLE of them"
    RESET="$GRID_BAD"
  elif [ "$DELIVERY_RESTART" = 1 ]; then
    KIND=member
    WHY="CoT sent to this member has not reached a client of it for about $DELIVERY_MISSED_FOR s (the delivery canary), while this host reaches $REACHABLE of $MEMBERS members"
    RESET="$STATE_DIR/delivery_bad"
  elif [ -n "$OOM_NEW" ]; then
    KIND=member
    WHY="$OOM_NEW logged OutOfMemoryError: Java heap space"
    RESET="$STATE_DIR/oom_bad"
  elif [ "$PROCS_FAILS" -ge "$PROCS_CHECKS" ] && [ "$MISSING" = api ]; then
    KIND=components; ACTION=api
    WHY="the API process has been missing for $PROCS_FAILS checks (devices on 8089 stay connected)"
    RESET="$PROCS_BAD"
  elif [ "$PROCS_FAILS" -ge "$PROCS_CHECKS" ]; then
    KIND=member
    WHY="missing processes: $MISSING, for $PROCS_FAILS checks"
    RESET="$PROCS_BAD"
  elif [ "$PORT_FAILS" -ge "$PORT_CHECKS" ]; then
    KIND=member
    WHY="8089 has not been listening for $PORT_FAILS checks while messaging's unit is up"
    RESET="$PORT_BAD"
  elif [ "${NATS_FAILS:-0}" -ge "$NATS_CHECKS" ]; then
    KIND=components; ACTION=messaging
    WHY="messaging has had no connection to NATS at $NATS_FAILS checks in a row (about $(( (NATS_FAILS - 1) * CHECK_EVERY )) s) while NATS is reachable"
    RESET="$NATS_BAD"
  fi
elif [ "$START_FAILED" = 1 ] && [ "$UPTIME" -ge "$FAILED_START_UPTIME_SECS" ]; then
  KIND=member
  WHY="takserver-messaging failed to start ($(systemctl show takserver-messaging -p Result --value 2>/dev/null || echo unknown))"
  RESET="$STATE_DIR/start_failed"
fi
if [ -z "$KIND" ]; then
  rm -f "$CAP_LOGGED"
  exit 0
fi

[ -f "$RESTART_LOCK" ] && exit 0
_last=$(cat "$LAST_RESTART_FILE" 2>/dev/null | tr -cd '0-9')
if [ -n "$_last" ] && [ $(( $(date +%s) - _last )) -lt "$COOLDOWN_SECS" ]; then
  exit 0
fi
_now=$(date +%s)
if [ $((_now - $(cat "$DAILY_WINDOW_FILE" 2>/dev/null || echo 0))) -ge 86400 ]; then
  echo "$_now" > "$DAILY_WINDOW_FILE"
  echo 0 > "$DAILY_COUNT_FILE"
fi
_daily=$(cat "$DAILY_COUNT_FILE" 2>/dev/null || echo 0)
if [ "$_daily" -ge "$MAX_DAILY_RESTARTS" ]; then
  _kind="${RESET##*/}"
  if [ "$(cat "$CAP_LOGGED" 2>/dev/null)" != "$_kind" ]; then
    echo "$_kind" > "$CAP_LOGGED"
    tcg_log SKIP "$WHY — daily restart cap ($MAX_DAILY_RESTARTS) reached, manual intervention required"
    tcg_alert "TAK Cluster: $TCG_SERVER needs a person" "The cluster guard would restart part of this cluster member, but its daily restart cap ($MAX_DAILY_RESTARTS) is reached.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)
Problem: $WHY

/health on this host answers 503 while this lasts where the problem is one it covers."
  fi
  exit 0
fi
rm -f "$CAP_LOGGED"

case "$KIND" in
  rejoin)     _what="$TCG_IGNITE_UNIT, then takserver-${TCG_COMPONENTS// /, takserver-}" ;;
  member)     _what="takserver-${TCG_COMPONENTS// /, takserver-}" ;;
  components) _what="takserver-${ACTION// /, takserver-}" ;;
esac
tcg_log restart "$WHY — restarting $_what"
tcg_alert "TAK Cluster Alert on $TCG_SERVER" "A TAK Server cluster member was out of step - RESTARTING part of it.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)
Role: $TCG_ROLE (runs: $TCG_COMPONENTS)

Problem: $WHY
Action taken: restarting $_what on this host only.
Clients connected to this host reconnect; the other hosts are not touched.

Check after the restart:
  tail -100 $TAK_HOME/logs/takserver-messaging.log
  cat $STATE_FILE"

touch "$RESTART_LOCK"
_write_state true
trap 'rm -f "$RESTART_LOCK"' EXIT
trap 'exit 143' TERM INT HUP
date +%s > "$LAST_RESTART_FILE"
echo $((_daily + 1)) > "$DAILY_COUNT_FILE"
case "$KIND" in
  rejoin)
    # This member's TAK first: its processes are clients of the grid it was left in, and
    # coming back into the big grid as they are halted every other member's messaging (Ignite's
    # service redeployment, seen twice). Stopped, they start anew as clients of the grid it rejoins.
    # shellcheck disable=SC2086
    tcg_stop $TCG_COMPONENTS
    rm -rf "${TAK_HOME:?}/work"
    systemctl restart "$TCG_IGNITE_UNIT"
    for _i in $(seq 1 24); do
      journalctl -u "$TCG_IGNITE_UNIT" --since "-2min" -o cat --no-pager 2>/dev/null \
        | grep -o 'servers=[0-9]*' | tail -1 | grep -qE "servers=($(seq -s'|' $(( MEMBERS / 2 + 1 )) "$MEMBERS"))\$" && break
      sleep 5
    done
    # shellcheck disable=SC2086
    tcg_start $TCG_COMPONENTS ;;
  member)
    tcg_member_restart ;;
  components)
    # shellcheck disable=SC2086
    tcg_stop $ACTION
    # shellcheck disable=SC2086
    tcg_start $ACTION ;;
esac
sleep 30
rm -f "$RESTART_LOCK" "$RESET" "$PROCS_BAD" "$PORT_BAD"
exit 0

#!/bin/bash
# The TAK cluster guard's shared functions (sourced by start.sh and watch.sh, and by the
# cluster operations' tasks). Managed by cluster-TAK (roles/tak_cluster_guard).
#
# A cluster member runs TAK's components as their own units (takserver-config, -messaging,
# -api, -retention, -plugins), never takserver.service: that unit starts config, messaging and
# api at once, and a config service on every member, and messaging can then wait forever for a
# config service that is still starting. Which components this member runs is the
# deployment's to say, in cluster.json (written by Ansible):
#
#   {"role": "secondary", "components": ["messaging", "api"], "primary": "192.0.2.20",
#    "ignite_unit": "tak-ignite", "nats": ["192.0.2.20:4222", ...], "drain_seconds": 10}
#
# A member with "config" starts it first and the rest once it serves; one without waits for the
# primary's 8443. "ignite_unit" is this host's own Ignite server, started before TAK. "nats"
# lists every member's NATS server: the members and the quorum are counted from it (CoreConfig's
# natsURL names one host-local name on every member, so it cannot).
#
# The paths can be pointed elsewhere for the tests; on a member they are the defaults.
TCG_DIR="${TCG_DIR:-/opt/tak-cluster-guard}"
TCG_ETC="${TCG_ETC:-/etc/tak-cluster-guard}"
TCG_STATE="${TCG_STATE:-/var/lib/tak-cluster-guard}"
TCG_LOGDIR="${TCG_LOGDIR:-/var/log/tak-cluster-guard}"
TCG_RUN="${TCG_RUN:-/run/tak-cluster-guard}"
TCG_UPTIME="${TCG_UPTIME:-/proc/uptime}"
TCG_BOOT_ID="${TCG_BOOT_ID:-/proc/sys/kernel/random/boot_id}"
TAK_HOME="${TAK_HOME:-/opt/tak}"
GD_DIR="${GD_DIR:-/opt/tak-guarddog}"      # Guard Dog's alert senders, when infra-TAK has them
TCG_CONF="$TCG_ETC/cluster.json"
TCG_LOG="$TCG_LOGDIR/restarts.log"
# shellcheck disable=SC2034  # start.sh and watch.sh
TCG_DRAIN_FLAG="$TCG_RUN/drain"
# guard.env: the guard's own settings (health port, canary folder, alert address).
# shellcheck disable=SC1091
[ -f "$TCG_ETC/guard.env" ] && . "$TCG_ETC/guard.env"
TCG_HEALTH_PORT="${TCG_HEALTH_PORT:-8098}"
TCG_CANARY_DIR="${TCG_CANARY_DIR:-$TCG_ETC/canary}"
TCG_ALERT_EMAIL="${TCG_ALERT_EMAIL:-}"
TCG_SERVER="${TCG_SERVER:-$(hostname)}"

TCG_COMPONENTS=""
TCG_PRIMARY=""
TCG_IGNITE_UNIT=""
TCG_DRAIN=10
TCG_ROLE=""
TCG_NATS=""
TCG_CONF_READ=""       # 1 once cluster.json was read (start.sh condition fails closed without it)
if [ -f "$TCG_CONF" ]; then
  {
    IFS= read -r _c_comp
    IFS= read -r _c_prim
    IFS= read -r _c_ign
    IFS= read -r _c_drain
    IFS= read -r _c_role
    IFS= read -r _c_nats
    IFS= read -r _c_read
  } < <(python3 - "$TCG_CONF" <<'PY'
import json, re, sys
comps, prim, ign, drain, role, nats, read = [], "", "", "", "", [], ""
try:
    with open(sys.argv[1]) as f:
        c = json.load(f)
    if not isinstance(c, dict):
        raise ValueError("not an object")
    read = "1"
    order = ["config", "messaging", "api", "retention", "plugins"]
    listed = c.get("components")
    got = [x for x in order if x in listed] if isinstance(listed, list) else []
    if "messaging" in got:          # a member without messaging is not a member
        comps = got
    p = str(c.get("primary") or "")
    if re.fullmatch(r"[A-Za-z0-9.:-]{1,253}", p):
        prim = p
    u = str(c.get("ignite_unit") or "")
    if re.fullmatch(r"[A-Za-z0-9_.@-]{1,100}", u) and not u.startswith("takserver"):
        ign = u
    d = c.get("drain_seconds")
    if isinstance(d, int) and not isinstance(d, bool) and 0 <= d <= 60:
        drain = str(d)
    if c.get("role") in ("primary", "secondary"):
        role = c["role"]
    elif comps:
        role = "primary" if "config" in comps and not prim else "secondary"
    for n in c.get("nats") if isinstance(c.get("nats"), list) else []:
        m = re.fullmatch(r"([A-Za-z0-9.-]{1,253})(?::([0-9]{1,5}))?", str(n))
        if m:
            nats.append("%s:%s" % (m.group(1), m.group(2) or "4222"))
except Exception:
    pass
print(" ".join(comps)); print(prim); print(ign); print(drain); print(role); print(" ".join(nats)); print(read)
PY
  )
  TCG_COMPONENTS="${_c_comp:-}"
  TCG_PRIMARY="${_c_prim:-}"
  TCG_IGNITE_UNIT="${_c_ign:-}"
  # shellcheck disable=SC2034  # start.sh
  TCG_DRAIN="${_c_drain:-10}"
  # shellcheck disable=SC2034  # watch.sh
  TCG_ROLE="${_c_role:-}"
  TCG_NATS="${_c_nats:-}"
  # shellcheck disable=SC2034  # start.sh
  TCG_CONF_READ="${_c_read:-}"
  unset _c_comp _c_prim _c_ign _c_drain _c_role _c_nats _c_read
fi

# tcg_tcp_up <host> <port> -> 0 when it accepts a connection. Checked first: they go into a
# bash -c string.
tcg_tcp_up() {
  [[ "$1" =~ ^[A-Za-z0-9.:_-]{1,253}$ && "$2" =~ ^[0-9]{1,5}$ ]] || return 1
  timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

# tcg_cluster_element -> CoreConfig's <cluster ...> start tag on one line, outside comments
# (nothing when it has none). Non-zero when CoreConfig cannot be read or python3 does not run.
tcg_cluster_element() {
  python3 - "$TAK_HOME/CoreConfig.xml" <<'PY' 2>/dev/null
import re, sys
try:
    text = open(sys.argv[1], errors="replace").read()
except Exception:
    sys.exit(3)
text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
m = re.search(r"<cluster\s[^>]*>", text)
if m:
    print(" ".join(m.group(0).split()))
PY
}

# tcg_cluster_mode_of <cluster element> -> 0 when it has cluster mode on (not Kubernetes).
tcg_cluster_mode_of() {
  case "$1" in *'enabled="true"'*) ;; *) return 1 ;; esac
  case "$1" in *'kubernetes="true"'*) return 1 ;; esac
  return 0
}

# tcg_cluster_mode -> 0 when TAK's CoreConfig has cluster mode on (not Kubernetes).
tcg_cluster_mode() { tcg_cluster_mode_of "$(tcg_cluster_element)"; }

# tcg_member -> 0 when this host is a cluster member the guard runs: cluster.json lists its
# components and CoreConfig is in cluster mode. A member made standalone for TAK's own upgrade
# (CoreConfig without cluster mode) is not, and takserver.service starts there as usual.
tcg_member() { [ -n "$TCG_COMPONENTS" ] && tcg_cluster_mode; }

# tcg_nats_endpoints -> one "host port" line per member's NATS server.
tcg_nats_endpoints() {
  if [ -n "$TCG_NATS" ]; then
    printf '%s\n' $TCG_NATS | sed 's/:/ /'
    return
  fi
  tcg_cluster_element | grep -oP 'natsURL="\K[^"]*' | tr ',' '\n' \
    | sed -nE 's#^[[:space:]]*[a-z]+://([^@/]*@)?(\[[^]]*\]|[^:/[:space:]]+)(:([0-9]+))?.*#\2 \4#p' \
    | awk '{ print $1, ($2 == "" ? 4222 : $2) }' \
    | grep -E '^[A-Za-z0-9.-]{1,253} [0-9]{1,5}$'
}

# tcg_component_pattern <component> -> the pgrep -f pattern of its JVM.
tcg_component_pattern() {
  case "$1" in
    messaging|api|config) echo "spring.profiles.active=$1" ;;
    plugins)   echo "takserver-pm.jar" ;;
    retention) echo "takserver-retention.jar" ;;
  esac
}

tcg_running() { systemctl is-active --quiet takserver-messaging 2>/dev/null; }

# tcg_started_monotonic -> seconds since boot when messaging's unit last became active.
tcg_started_monotonic() {
  local _m
  _m=$(systemctl show takserver-messaging --property=ActiveEnterTimestampMonotonic --value 2>/dev/null)
  [ -n "$_m" ] && [ "$_m" != 0 ] && echo $(( _m / 1000000 )) || echo ""
}

tcg_uptime() { awk '{print int($1)}' "$TCG_UPTIME"; }

# tcg_boot_id -> this boot's id ("unknown" when the kernel does not say): seconds since boot
# (tcg_uptime) from another boot are not comparable.
tcg_boot_id() {
  local _b
  _b=$(tr -cd '0-9a-f-' < "$TCG_BOOT_ID" 2>/dev/null | head -c 64)
  echo "${_b:-unknown}"
}

# tcg_wait_config <log line mark> -> wait (up to 5 min) for a NEW "Started TAK Server config
# Microservice" line. A rotated log (shorter than the mark) is read whole.
tcg_wait_config() {
  local _mark="${1:-0}" _log="$TAK_HOME/logs/takserver-config.log" _i _n
  for _i in $(seq 1 60); do
    _n=$(cat "$_log" 2>/dev/null | wc -l)
    [ "$_n" -lt "$_mark" ] 2>/dev/null && _mark=0
    tail -n +"$((_mark + 1))" "$_log" 2>/dev/null | grep -q "Started TAK Server config Microservice" && return 0
    sleep 5
  done
  return 1
}

# tcg_start <component...> -> start them in TAK's order: this host's Ignite server first, then
# config, and the rest only once it serves; without config here, once the primary's 8443
# answers. Neither wait is fatal: after 5 minutes the rest start anyway (and say why).
tcg_start() {
  local _c _mark _i
  if [ -n "$TCG_IGNITE_UNIT" ]; then
    for _i in $(seq 1 24); do
      systemctl is-active --quiet "$TCG_IGNITE_UNIT" && break
      sleep 5
    done
  fi
  if [[ " $* " == *" config "* ]]; then
    _mark=$(cat "$TAK_HOME/logs/takserver-config.log" 2>/dev/null | wc -l)
    systemctl start takserver-config
    tcg_wait_config "$_mark" \
      || logger -t tak-cluster-guard "config did not report started in 5 min; starting the rest anyway" 2>/dev/null
  elif [ -n "$TCG_PRIMARY" ]; then
    for _i in $(seq 1 60); do
      tcg_tcp_up "$TCG_PRIMARY" 8443 && break
      sleep 5
    done
  fi
  for _c in messaging api retention plugins; do
    [[ " $* " == *" $_c "* ]] && systemctl start "takserver-$_c"
  done
  return 0
}

# tcg_stop <component...> -> stop the units, then kill what is left of THOSE JVMs only (never
# `pkill -u tak`: the Ignite server runs as tak beside them).
tcg_stop() {
  local _c _p
  for _c in plugins retention api messaging config; do
    [[ " $* " == *" $_c "* ]] && systemctl stop "takserver-$_c"
  done
  sleep 2
  for _c in "$@"; do
    _p="$(tcg_component_pattern "$_c")"
    [ -n "$_p" ] && pkill -9 -u tak -f "$_p" 2>/dev/null
  done
  sleep 1
  return 0
}

# tcg_stopped <component...> -> the ones whose JVM still runs, one per line (none: rc 0).
tcg_stopped() {
  local _c _p _left=0
  for _c in "$@"; do
    _p="$(tcg_component_pattern "$_c")"
    if [ -n "$_p" ] && pgrep -u tak -f "$_p" >/dev/null 2>&1; then echo "$_c"; _left=1; fi
  done
  return $_left
}

# tcg_member_restart -> every component of this member, in order. /opt/tak/work is this host's
# Ignite CLIENT state (the data lives on the Ignite servers), so it is cleared.
tcg_member_restart() {
  # shellcheck disable=SC2086
  tcg_stop $TCG_COMPONENTS
  rm -rf "${TAK_HOME:?}/work"
  # shellcheck disable=SC2086
  tcg_start $TCG_COMPONENTS
}

_tcg_ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# tcg_log <kind> <text> -> the restarts log and the journal.
tcg_log() {
  mkdir -p "$TCG_LOGDIR"
  echo "$(_tcg_ts) | $1 | $2" >> "$TCG_LOG"
  logger -t tak-cluster-guard -- "$1: $2" 2>/dev/null
  return 0
}

# tcg_alert <subject> <body> -> through infra-TAK's email relay and SMS (Guard Dog's senders,
# which the console addresses), when this host has them; always in the journal.
# With the cluster alert relay (alert-relay.env, tasks/alert_forward.yml) the senders go to this
# member's forwarder instead of its stopped console, and the text goes there too: the management
# VM's console sends both.
# Non-zero when neither got out (no answer, refused, held by a quiet window), so the caller can
# raise it again; nobody to send to counts as sent.
tcg_alert() {
  logger -t tak-cluster-guard -- "alert: $1" 2>/dev/null
  local _fwd="" _rc=0
  [ -f "$TCG_ETC/alert-relay.env" ] &&
    _fwd="$(sed -n 's/^TCG_ALERT_PORT=\([0-9]\{1,5\}\)$/\1/p' "$TCG_ETC/alert-relay.env" | head -n 1)"
  if [ -x "$GD_DIR/send-alert-email.sh" ]; then
    # shellcheck disable=SC2086  # digits only, or nothing
    printf '%s\n' "$2" | env ${_fwd:+CONSOLE_PORT=$_fwd} "$GD_DIR/send-alert-email.sh" "$1" "$TCG_ALERT_EMAIL" >/dev/null 2>&1 || _rc=1
  fi
  if [ -n "$_fwd" ] && [ -f "$TCG_DIR/alert_forward.py" ]; then
    local _t; _t="$(mktemp /tmp/tcg-sms.XXXXXX)"
    printf '%s' "$2" > "$_t"
    ALERT_FORWARD_PORT="$_fwd" python3 "$TCG_DIR/alert_forward.py" send-sms "$1" "$_t" >/dev/null 2>&1 && _rc=0
    rm -f "$_t"
  elif [ -x "$GD_DIR/sms_send.sh" ]; then
    local _t; _t="$(mktemp /tmp/tcg-sms.XXXXXX)"
    printf '%s' "$2" > "$_t"
    "$GD_DIR/sms_send.sh" "$1" "$_t" >/dev/null 2>&1 && _rc=0
    rm -f "$_t"
  fi
  return $_rc
}

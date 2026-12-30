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
#    - 8089 not listening for 5 minutes while messaging's unit is up: restart the member; only
#      the API's 8443 not listening: restart the API alone.
#    - a restart of this guard's cut short between the stop and the start: start the rest.
#    - "OutOfMemoryError: Java heap space" new in messaging's or the API's log: restart it.
#    A unit stopped (not failed) is someone's planned stop, and is left alone.
#
# 1. CAN THIS HOST SEE MOST OF THE CLUSTER?  The members are the NATS servers in cluster.json
#    (one per member, this one's own included); one counts when its NATS port accepts a
#    connection. Under half (reachable * 2 < members), 2 checks in a row: quorum_ok=false,
#    /health 503, the load balancers move the clients to the majority. TAK keeps running. An
#    even split (2 of 4) is neither side's minority: both keep serving, neither restarts (a
#    restart needs a majority). Reaching none is a NATS outage, not a split, and never fails the
#    quorum. Only enforced with 3 or more members.
#
# 2. IS MESSAGING STILL ON NATS?  TAK's NATS client gives up after about two minutes without a
#    server and never reconnects. No ESTABLISHED connection from messaging to a NATS server
#    that accepts a new one, while NATS answers: 2 checks -> /health 503; 3 minutes ->
#    restart messaging only. No NATS server at all: alert, never a restart, and the count
#    starts again once NATS answers.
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
# 5. DO NEW CLIENTS GET THEIR SUBSCRIPTIONS?  New "Remote exception adding subscription" lines in
#    messaging's log in this check and the one before: /health 503 for this check, never a
#    restart. One check's lines alone are not enough.
#
# 6. DOES COT GET THROUGH ON THIS MEMBER?  With a canary certificate ($TCG_CANARY_DIR), the
#    canary (tak-cluster-guard-canary.service) sends from one connection on this member's
#    8089 to another every 20 s. 2 misses in a row -> /health 503; missing for 3 minutes while
#    this host reaches a majority -> stop this member's components and start them in order.
#    Missing most other members' canaries for 3 minutes while local delivery works: alert only.
#
# CLUSTER-WIDE FAULTS. A cause every member shares (the canary's group taken from its users,
# which TAK copies to every member; an error of the whole Ignite grid) fails 5 and 6 on every
# member at once: draining them all leaves the load balancers nothing, and restarting them all
# mends nothing. So when most of the other members whose /cluster is fresh report the same
# failure (2 misses in a row there too; one draining or restarting does not count), this member
# does not fail /health for it and does not restart for it; it alerts. That holds for 3 minutes
# after the others last reported it, so a check in which their pages time out, or a message
# happens to get through, does not turn it back into this member's own failure. When most of the
# others have missed just one, theirs may be about to follow: this member waits up to 3 checks.
# The alert comes again only after 30 minutes without the fault. The members publish what they see
# (canary_misses, subscriptions_failing) apart from their verdict, so one calling it cluster-wide
# does not hide it from the others.
#
# Restarts: 15 minutes after boot and 10 after TAK started (a failed start: 20 minutes after
# boot), 15 minutes apart, at most 3 a day, never while draining or in the minority, and never
# while another member reports a restart under way or a drain (tried again at the next check; an
# alert after 10 minutes of that; a drain older than an hour was forgotten, and is not waited for).
# Two members due at the same time: each says it is about to restart ("claiming"), looks at the
# others once more 6 s later, and the one listed later in cluster.json gives way. A restart is under
# way until 8089 and 8443 listen again, not just until the processes are started (10 minutes at
# most, plus one more start when one failed). A member somebody else started counts the same.
# The alert follows the restart and says how it ended; it is tried for a day.
# The cooldown runs on seconds since boot; a restart counter that cannot be read (a full disk)
# counts as a restart just made with one left for the day, never as none made.
# shellcheck source=lib.sh
. "${TCG_DIR:-/opt/tak-cluster-guard}/lib.sh" || exit 0

STATE_DIR="$TCG_STATE"
STATE_FILE="$STATE_DIR/cluster-state.json"
QUORUM_BAD="$STATE_DIR/quorum_bad"
QUORUM_ALERTED="$STATE_DIR/quorum_alerted"
NATS_BAD="$STATE_DIR/nats_link_bad"
NATSDOWN_ALERTED="$STATE_DIR/nats_down_alerted"
GRID_BAD="$STATE_DIR/grid_bad"
CAP_LOGGED="$TCG_RUN/cap_logged"           # /run: still written when /var/lib is full
DEFER_LOGGED="$TCG_RUN/defer_logged"
DEFER_COUNT="$TCG_RUN/defer_count"
DEFER_ALERTED="$TCG_RUN/defer_alerted"
DRAIN_ALERTED="$TCG_RUN/drain_alerted"
OOM_PENDING="$STATE_DIR/oom_bad"           # a heap OOM whose restart has not been made yet
USERS_BAD="$STATE_DIR/users_bad"
USERS_ALERTED="$STATE_DIR/users_alerted"
PROCS_BAD="$STATE_DIR/procs_bad"
PORT_BAD="$STATE_DIR/port_8089_bad"
API_PORT_BAD="$STATE_DIR/port_8443_bad"
RESTART_MAIL="$STATE_DIR/restart_mail"     # what the restarts' alert has to say, until it got out
OOM_POS="$STATE_DIR/oom_pos"
DELIVERY_CROSS_BAD="$STATE_DIR/delivery_cross_bad"
DELIVERY_CROSS_ALERTED="$STATE_DIR/delivery_cross_alerted"
DELIVERY_ALERTED="$STATE_DIR/delivery_alerted"
WIDE_DELIVERY_ALERTED="$STATE_DIR/cluster_wide_delivery_alerted"
WIDE_SUBS_ALERTED="$STATE_DIR/cluster_wide_subscriptions_alerted"
WIDE_DELIVERY_HOLD="$STATE_DIR/cluster_wide_delivery_hold"
WIDE_SUBS_HOLD="$STATE_DIR/cluster_wide_subscriptions_hold"
WIDE_MAYBE="$STATE_DIR/cluster_wide_maybe"
SUBS_LAST="$STATE_DIR/subs_last"
CANARY_STATE="$STATE_DIR/canary-state.json"
CANARY_UNIT="tak-cluster-guard-canary.service"
LAST_RESTART_FILE="$STATE_DIR/last_restart_time"
# In /run (tmpfs): a lock left by a hard reset in the middle of a restart must not outlive the
# boot. One older than the longest a restart may run is ignored anyway.
RESTART_LOCK="$TCG_RUN/restart.lock"
UNFINISHED="$TCG_RUN/restart.unfinished"   # "<boot id> <uptime> <components>": stopped, not yet started
DAILY_COUNT_FILE="$STATE_DIR/restart_count_24h"
DAILY_WINDOW_FILE="$STATE_DIR/restart_window"
MAX_DAILY_RESTARTS=3
RESTART_MAX_SECS=1800                    # the watch service's TimeoutStartSec
PEER_MAX_AGE=60                          # another member's findings older than this are not used
CHECK_EVERY=20
QUORUM_CHECKS=2                          # minority -> /health 503
NATS_DRAIN_CHECKS=2                      # no NATS link -> /health 503
NATS_CHECKS=$(( 180 / CHECK_EVERY ))     # no NATS link -> restart messaging
PROCS_CHECKS=$(( 180 / CHECK_EVERY ))    # a component missing -> restart
PORT_CHECKS=$(( 300 / CHECK_EVERY ))     # 8089 or 8443 not listening -> restart
MIN_UPTIME_SECS=900
FAILED_START_UPTIME_SECS=1200
STARTUP_GRACE=600
COOLDOWN_SECS=900
USERS_CHECKS=$(( 180 / CHECK_EVERY ))
GRID_CHECKS=$(( 120 / CHECK_EVERY ))
DELIVERY_MISSES=2
DELIVERY_RESTART_SECS=180
DELIVERY_CROSS_CHECKS=$(( 180 / CHECK_EVERY ))
WIDE_CHECKS=$(( 180 / CHECK_EVERY ))     # cluster-wide for this long after the others last said so
WIDE_MAYBE_CHECKS=3                      # the others at one miss: wait this long for their second
WIDE_REARM_CHECKS=$(( 1800 / CHECK_EVERY ))   # without the fault before it may alert again
ALERT_RETRY_CHECKS=$(( 300 / CHECK_EVERY ))   # an alert that did not get out: again
OOM_PENDING_SECS=5400                    # a heap OOM whose restart could not be made for this long: over
DEFER_ALERT_CHECKS=$(( 600 / CHECK_EVERY ))   # a restart put off for others this long: alert
DRAIN_MAX_SECS=3600                      # a drain older than this was forgotten
SERVES_SECS=600                          # a started member serving: about 2 minutes
START_FAILED_LINE='SpringApplication - Application run failed'
CLAIM_SECS=6                             # longer than a peer's page may take (4 s)
USERFILE="$TAK_HOME/UserAuthenticationFile.xml"
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'

mkdir -p "$STATE_DIR" "$TCG_LOGDIR" "$TCG_RUN"
rm -f "$STATE_DIR/restart.lock" "$STATE_DIR/cap_logged"     # where an older guard kept them

if ! tcg_member; then
  rm -f "$STATE_FILE"
  systemctl is-active --quiet "$CANARY_UNIT" 2>/dev/null && systemctl stop "$CANARY_UNIT"
  exit 0
fi

# Redirections below put 2>/dev/null before the file they read: the other way round bash prints
# the failure to open it.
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

# _hold <file> <checks> <0|1> -> 0 while seen (1) in this check or in one of the <checks> before.
_hold() {
  local _v
  if [ "$3" = 1 ]; then echo "$2" > "$1"; return 0; fi
  _v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 6)
  [ "${_v:-0}" -gt 0 ] || { rm -f "$1"; return 1; }
  echo $((_v - 1)) > "$1"
  return 0
}

# _alert_once <marker> <log kind> <log line> <subject> <body> [<what about>] -> logged once, alerted
# until it got out, then not again while the marker is there (for the same <what about>). One that
# did not get out (the management VM away, a quiet window) is tried again every ALERT_RETRY_CHECKS,
# not every check: a dead relay costs half a minute.
_alert_once() {
  local _wait
  [ -f "$1" ] && { [ -z "${6:-}" ] || [ "$(cat "$1" 2>/dev/null)" = "$6" ]; } && return
  if [ -f "$1.try" ]; then
    _wait=$(cat "$1.try" 2>/dev/null | tr -cd '0-9' | head -c 6)
    [ "${_wait:-0}" -gt 1 ] && { echo $((_wait - 1)) > "$1.try"; return; }
  else
    tcg_log "$2" "$3"
  fi
  if tcg_alert "$4" "$5"; then
    echo "${6:-1}" > "$1"
    rm -f "$1.try"
  else
    echo "$ALERT_RETRY_CHECKS" > "$1.try"
  fi
}

# _alert_over <marker> -> the fault is gone; 0 when it had been raised (got out or not: a member
# cut off from the cluster is often cut off from the management VM as well).
_alert_over() {
  local _was=1
  { [ -f "$1" ] || [ -f "$1.try" ]; } && _was=0
  rm -f "$1" "$1.try"
  return $_was
}

# _rearm <marker> -> the alert may come again after WIDE_REARM_CHECKS calls in a row.
_rearm() {
  rm -f "$1.try"
  [ -f "$1" ] || return 1
  [ "$(_count "$1.clear" up)" -ge "$WIDE_REARM_CHECKS" ] || return 1
  rm -f "$1" "$1.clear"
}

# _new_lines <file> <posfile> <pattern> -> how many new lines match since the last check (a
# rotated or truncated file is read whole; the first look only records where it ends).
_new_lines() {
  local _ino _size _pino _psize _from _n=0
  [ -f "$1" ] || { echo "0 0" > "$2"; echo 0; return; }      # one that comes later is all new
  read -r _ino _size < <(stat -c '%i %s' "$1" 2>/dev/null)
  read -r _pino _psize 2>/dev/null < "$2"
  if [ -n "$_pino" ]; then
    _from=1
    [ "$_ino" = "$_pino" ] && [ "${_psize:-0}" -le "${_size:-0}" ] && _from=$(( ${_psize:-0} + 1 ))
    _n=$(tail -c "+$_from" "$1" 2>/dev/null | grep -cF "$3")
  fi
  echo "$_ino $_size" > "$2"
  echo "${_n:-0}"
}

# _oom_lines <component> -> new heap OOM lines in its log since the last look.
_oom_lines() {
  _new_lines "$TAK_HOME/logs/takserver-$1.log" "$OOM_POS.$1" 'OutOfMemoryError: Java heap space'
}

# _closed <port...> -> the ones nothing listens on here.
_closed() {
  local _p
  for _p in "$@"; do
    ss -ltnH "sport = :$_p" 2>/dev/null | grep -q LISTEN || echo "$_p"
  done
}
_ports() {       # _ports <component...> -> the ports they serve on
  [[ " $* " == *" messaging "* ]] && echo 8089
  [[ " $* " == *" api "* ]] && echo 8443
  return 0
}

_take_lock() {
  echo "$BOOT_ID $UPTIME" > "$RESTART_LOCK"
  trap 'rm -f "$RESTART_LOCK"' EXIT
  trap 'exit 143' TERM INT HUP
}

_mail() { printf '%s\n' "$1" >> "$RESTART_MAIL"; }

_note_starts() {
  local _c
  for _c in messaging api; do
    [[ " $ACTION " == *" $_c "* ]] && echo "$BOOT_ID $(tcg_started_monotonic "$_c")" > "$OOM_POS.$_c.start"
  done
  return 0
}

# _start_and_wait -> start $ACTION and wait until it serves. A starting messaging or API calls every
# other TAK process of the cluster, and when one was stopped a moment ago the start fails
# ("Application run failed ... node left topology") and leaves a JVM without its port. Another
# member restarting meanwhile does that to this one, and this one to it (lab, 2026-12-26: both, in
# step, every 15 minutes). A start that failed all the same is made again, once, both together
# (one stopped while the other starts is the same fault). Somebody
# stopping or draining the member meanwhile ends the wait: it is theirs then.
_start_and_wait() {
  local _c _i _end _shut _failed _both="" _t0=$SECONDS _again=0 _said=""
  # Before the start, so that one failing at once is seen; after the stop, whose JVMs may log it too.
  for _c in messaging api; do
    rm -f "$STATE_DIR/start_pos.$_c"
    _new_lines "$TAK_HOME/logs/takserver-$_c.log" "$STATE_DIR/start_pos.$_c" "$START_FAILED_LINE" >/dev/null
  done
  # shellcheck disable=SC2086
  tcg_start $ACTION
  rm -f "$UNFINISHED"
  _note_starts
  for _c in messaging api; do
    [[ " $ACTION " == *" $_c "* ]] && _both+="${_both:+ }$_c"
  done
  _end=$((SECONDS + SERVES_SECS))
  for ((_i = 0; _i <= SERVES_SECS / 5; _i++)); do
    # shellcheck disable=SC2046,SC2086
    _shut=$(_closed $(_ports $ACTION) | paste -sd' ')
    [ -n "$_shut" ] && [ "$SECONDS" -lt "$_end" ] || break
    _failed=""
    for _c in messaging api; do
      [[ " $ACTION " == *" $_c "* ]] || continue
      if [ -e "$TCG_DRAIN_FLAG" ] || ! systemctl is-active --quiet "takserver-$_c"; then
        _said="takserver-$_c was stopped, or the member drained, before it served: left alone"
        break 2
      fi
      [ "$(_new_lines "$TAK_HOME/logs/takserver-$_c.log" "$STATE_DIR/start_pos.$_c" "$START_FAILED_LINE")" -gt 0 ] && _failed+="$_c "
    done
    if [ -n "$_failed" ] && [ "$_again" = 0 ]; then
      _again=1
      tcg_log restart "the start of ${_failed% } failed (another TAK process left the cluster meanwhile?) — starting ${_both// / and } once more"
      echo "$BOOT_ID $UPTIME $_both" > "$UNFINISHED"
      # shellcheck disable=SC2086
      tcg_stop $_both
      # shellcheck disable=SC2086
      tcg_start $_both
      rm -f "$UNFINISHED"
      _note_starts
    fi
    sleep 5
  done
  rm -f "$STATE_DIR"/start_pos.*
  if [ -z "$_said" ] && [ -n "$_shut" ]; then
    _said="NOT serving $((SECONDS - _t0)) s after the start: nothing listens on ${_shut// / or }. See $TAK_HOME/logs"
  fi
  tcg_log restart "${_said:-serves again, $((SECONDS - _t0)) s after the start}"
  _mail "$(_tcg_ts)  ${_said:-It serves again, $((SECONDS - _t0)) s after the start.}"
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
# Under half, strictly: in an even split neither half is the minority (both would drain).
if [ "$QUORUM_ENFORCED" = true ] && [ "$REACHABLE" -gt 0 ] && [ $((REACHABLE * 2)) -lt "$MEMBERS" ]; then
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
[[ "$UPTIME" =~ ^[0-9]+$ ]] || UPTIME=0          # unknown: as if just booted (no restart)
BOOT_ID=$(tcg_boot_id)
NOW=$(date +%s)
if tcg_running; then
  TAK_UP=1
  _started=$(tcg_started_monotonic)
  if [ "$UPTIME" -ge "$MIN_UPTIME_SECS" ] && { [ -z "$_started" ] || [ $((UPTIME - _started)) -ge "$STARTUP_GRACE" ]; }; then
    TAK_SETTLED=1
  fi
fi
DRAINING=false
if [ -e "$TCG_DRAIN_FLAG" ]; then
  DRAINING=true
  _dage=$(( NOW - $(stat -c %Y "$TCG_DRAIN_FLAG" 2>/dev/null || echo "$NOW") ))
  if [ "$_dage" -ge "$DRAIN_MAX_SECS" ]; then
    _alert_once "$DRAIN_ALERTED" cluster "drained for $((_dage / 60)) min: a planned stop that never ended?" "TAK Cluster: $TCG_SERVER has been drained for $((_dage / 60)) minutes" "This member was taken out of the load balancers for a planned stop and never put back.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

While it lasts, /health answers 503 and the cluster guard restarts nothing here. The other
members no longer wait for it before a restart of their own.
Put it back:  $TCG_DIR/start.sh undrain   (or start its TAK: systemctl restart tak-cluster-guard-start)"
  fi
else
  _alert_over "$DRAIN_ALERTED"
fi

START_FAILED=0
systemctl is-failed --quiet takserver-messaging 2>/dev/null && START_FAILED=1
MISSING=""
PROCS_FAILS=0
PORT_FAILS=0
API_PORT_FAILS=0
OOM_NEW=""
# shellcheck disable=SC2046,SC2086
SHUT=$(_closed $(_ports $TCG_COMPONENTS) | paste -sd' ')
# Starting, whoever started it (a reboot, an operation): the others wait for it as for a restart.
STARTING=false
[ "$TAK_UP" = 1 ] && [ -n "$SHUT" ] && [ -n "$_started" ] && [ $((UPTIME - _started)) -lt "$SERVES_SECS" ] && STARTING=true
# Stopped by a restart that was cut short, and started again below.
[ "$DRAINING" = false ] && [ "$(cut -d' ' -f1 "$UNFINISHED" 2>/dev/null)" = "$BOOT_ID" ] && STARTING=true
# A JVM started anew (by anyone): what the one before it logged is over.
if [ "$TAK_UP" = 1 ]; then
  for _c in messaging api; do
    [[ " $TCG_COMPONENTS " == *" $_c "* ]] || continue
    _cs="$BOOT_ID $(tcg_started_monotonic "$_c")"
    [ "$(cat "$OOM_POS.$_c.start" 2>/dev/null)" = "$_cs" ] && continue
    _oom_lines "$_c" >/dev/null
    echo "$_cs" > "$OOM_POS.$_c.start"
  done
fi
if [ "$TAK_SETTLED" = 1 ]; then
  for _c in $TCG_COMPONENTS; do
    pgrep -u tak -f "$(tcg_component_pattern "$_c")" >/dev/null 2>&1 || MISSING="$MISSING $_c"
  done
  MISSING="${MISSING# }"
  if [ -n "$MISSING" ]; then PROCS_FAILS=$(_count "$PROCS_BAD" up); else _count "$PROCS_BAD" reset >/dev/null; fi
  if [[ "$SHUT" == *8089* ]]; then PORT_FAILS=$(_count "$PORT_BAD" up); else _count "$PORT_BAD" reset >/dev/null; fi
  _cs=$(tcg_started_monotonic api)        # somebody may have started the API alone
  if [ "$SHUT" = 8443 ] && [ $((UPTIME - ${_cs:-0})) -ge "$STARTUP_GRACE" ]; then API_PORT_FAILS=$(_count "$API_PORT_BAD" up); else _count "$API_PORT_BAD" reset >/dev/null; fi
  for _c in messaging api; do
    case " $TCG_COMPONENTS " in *" $_c "*) ;; *) continue ;; esac
    [ "$(_oom_lines "$_c")" -gt 0 ] && OOM_NEW="$OOM_NEW $_c"
  done
  OOM_NEW="${OOM_NEW# }"
  # The lines are new once: kept while the restart waits (a cooldown, another member's), while
  # messaging is the same start and for OOM_PENDING_SECS.
  if [ -n "$OOM_NEW" ]; then
    echo "$BOOT_ID ${_started:-0} $UPTIME $OOM_NEW" > "$OOM_PENDING"
  elif read -r _ob _os _ou _oc 2>/dev/null < "$OOM_PENDING" && [ "$_ob" = "$BOOT_ID" ] \
       && [ "$_os" = "${_started:-0}" ] && [[ "$_ou" =~ ^[0-9]{1,12}$ ]] && [ $((UPTIME - _ou)) -lt "$OOM_PENDING_SECS" ]; then
    OOM_NEW=$(tr -cd 'a-z ' <<< "$_oc")
  else
    rm -f "$OOM_PENDING"
  fi
else
  _count "$PROCS_BAD" reset >/dev/null
  _count "$PORT_BAD" reset >/dev/null
  _count "$API_PORT_BAD" reset >/dev/null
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
elif [ "$NATS_LINK" = up ] || [ "$REACHABLE" -eq 0 ] || [ "$TAK_SETTLED" != 1 ]; then
  # No NATS server at all is an outage, not this member's link: the count starts again when
  # NATS answers (and messaging gets its 3 minutes to find it).
  _count "$NATS_BAD" reset >/dev/null
fi
NATS_FAILS=$(cat "$NATS_BAD" 2>/dev/null | tr -cd '0-9' | head -c 6)
NATS_FAILS=${NATS_FAILS:-0}

# ── 3. Is this host's Ignite server in the big grid? ───────────────────────
_is_self() {
  local _a
  _a=$(getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 { print $1 }')
  ip -o addr show 2>/dev/null | grep -qwF "${_a:-$1}"
}
# The other members' /cluster pages, one per line, each after its place in cluster.json's list:
# "before" or "after" this member (only the place when one did not answer).
_peer_pages() {
  local _d _e _h _p _i=0 _n _where=before
  local -a _places=()
  _d=$(mktemp -d /tmp/tcg-peers.XXXXXX) || return
  for _e in "${ENDPOINTS[@]}"; do
    read -r _h _p <<< "$_e"
    _is_self "$_h" && { _where=after; continue; }
    _places[_i]=$_where
    curl -s --max-time 4 "http://$_h:$TCG_HEALTH_PORT/cluster" > "$_d/$_i" 2>/dev/null &
    _i=$((_i + 1))
  done
  wait
  # Not in the list itself: its own page is among them, and must not hold it back.
  [ "$_where" = after ] || _places=("${_places[@]/before/after}")
  for ((_n = 0; _n < _i; _n++)); do
    echo "${_places[_n]} $(tr -d '\n' 2>/dev/null < "$_d/$_n")"
  done
  rm -rf "${_d:?}"
}
# What they say, read once. Findings older than PEER_MAX_AGE ("stale": true, or by "age"; by
# "at" from a guard that publishes no age) are not used: a member whose watch stopped minutes ago
# says nothing about the cluster now. A restart under way or a drain counts even on a stale page
# (a restart's run writes no state for minutes), a drain for DRAIN_MAX_SECS; what a member in
# either sees of its own delivery does not count (it stops, or warms up). Every value is checked here; the shell gets
# numbers and names only.
_peers_say() {
  _peer_pages | python3 -c '
import json, re, sys, time
max_age, restart_max, drain_max = map(float, sys.argv[1:4])
name = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
num = lambda v: v if type(v) in (int, float) else None
now = time.time()
c = dict(grid=0, delivery_known=0, delivery_failing=0, delivery_missing=0, subs_known=0, subs_failing=0)
out = []
for line in sys.stdin:
    place, _, page = line.partition(" ")
    try:
        p = json.loads(page)
    except Exception:
        continue
    if not isinstance(p, dict):
        continue
    age = num(p.get("age"))
    if age is None and num(p.get("at")) is not None:
        age = now - p["at"]
    busy = False
    if p.get("restarting") is True and age is not None and -max_age <= age <= restart_max:
        busy = True
        out.append("busy=" + ("claiming, listed " + place if p.get("claiming") is True else "restarting"))
    fresh = p.get("stale") is not True and age is not None and abs(age) <= max_age
    if p.get("draining") is True and (fresh or p.get("stale") is True):
        since = num(p.get("draining_for"))          # none: a guard that does not say
        busy = True
        if since is None or since <= drain_max:
            out.append("busy=draining")
    if not fresh:
        continue
    g = p.get("grid_servers")
    if type(g) is int and g > c["grid"]:
        c["grid"] = g
    d = p.get("userfile")
    if isinstance(d, str) and re.fullmatch(r"[0-9a-f]{1,64}", d):
        out.append("digest=" + d)
    n = p.get("canary_name")
    if isinstance(n, str) and name.fullmatch(n):
        out.append("canary=" + n)
    if busy:
        continue
    # What it sees, not its verdict: one that calls a fault cluster-wide still reports it.
    if p.get("delivery") in ("ok", "failing"):
        c["delivery_known"] += 1
        m = p.get("canary_misses")
        failing = p["delivery"] == "failing"
        c["delivery_failing"] += failing
        c["delivery_missing"] += failing or (type(m) is int and m >= 1)
    f = p.get("subscriptions_failing")
    if type(f) is not bool and type(p.get("subscription_failures")) is int:
        f = p["subscription_failures"] > 0          # a guard that publishes no subscriptions_failing
    if type(f) is bool:
        c["subs_known"] += 1
        c["subs_failing"] += f
out += ["%s=%d" % kv for kv in c.items()]
print("\n".join(out))' "$PEER_MAX_AGE" "$RESTART_MAX_SECS" "$DRAIN_MAX_SECS" 2>/dev/null
}
PEER_GRID=0
PEER_DIGESTS=""
PEER_CANARIES=""
PEER_DELIVERY_KNOWN=0
PEER_DELIVERY_FAILING=0          # 2 misses in a row or more, as this member's own verdict asks
PEER_DELIVERY_MISSING=0          # one or more
PEER_SUBS_KNOWN=0
PEER_SUBS_FAILING=0
PEER_BUSY=""
while IFS='=' read -r _k _v; do
  case "$_k" in
    digest) PEER_DIGESTS+="$_v"$'\n'; continue ;;
    canary) PEER_CANARIES+="$_v"$'\n'; continue ;;
    busy)   PEER_BUSY="${PEER_BUSY:+$PEER_BUSY; }$_v"; continue ;;
  esac
  [[ "$_v" =~ ^[0-9]{1,6}$ ]] || continue
  case "$_k" in
    grid)             PEER_GRID=$_v ;;
    delivery_known)   PEER_DELIVERY_KNOWN=$_v ;;
    delivery_failing) PEER_DELIVERY_FAILING=$_v ;;
    delivery_missing) PEER_DELIVERY_MISSING=$_v ;;
    subs_known)       PEER_SUBS_KNOWN=$_v ;;
    subs_failing)     PEER_SUBS_FAILING=$_v ;;
  esac
done < <(_peers_say)
# most <failing> <known> -> 0 when most of the members that said report it
_most() { [ "$2" -gt 0 ] && [ $(( $1 * 2 )) -gt "$2" ]; }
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
       && [ "$PEER_GRID" -gt "$_n" ] && [ $((PEER_GRID * 2)) -gt "$MEMBERS" ]; then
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
  while IFS= read -r _dg; do
    [ -n "$_dg" ] || continue
    USERS_PEERS=$((USERS_PEERS + 1))
    [ "$_dg" = "$USERFILE_DIGEST" ] && _agree=$((_agree + 1))
  done <<< "$PEER_DIGESTS"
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
[[ "$SUBS_FAILED" =~ ^[0-9]+$ ]] || SUBS_FAILED=0
_subs_before=$(cat "$SUBS_LAST" 2>/dev/null | tr -cd '0-9' | head -c 6)
echo "$SUBS_FAILED" > "$SUBS_LAST" 2>/dev/null
SUBS_OK=true
SUBS_FAILING=false               # published for the others: new failures in this check or the last
SUBS_WIDE=false
{ [ "$SUBS_FAILED" -gt 0 ] || [ "${_subs_before:-0}" -gt 0 ]; } && SUBS_FAILING=true
_seen=0
[ "$SUBS_FAILED" -gt 0 ] && _most "$PEER_SUBS_FAILING" "$PEER_SUBS_KNOWN" && _seen=1
_hold "$WIDE_SUBS_HOLD" "$WIDE_CHECKS" "$_seen" && SUBS_WIDE=true
if [ "$SUBS_FAILED" -gt 0 ]; then
  if [ "$SUBS_WIDE" = true ]; then
    tcg_log cluster "$SUBS_FAILED new client(s) could not subscribe, and so on $PEER_SUBS_FAILING of $PEER_SUBS_KNOWN other members — cluster-wide, /health stays up"
  elif [ "${_subs_before:-0}" -gt 0 ]; then
    SUBS_OK=false
    tcg_log cluster "$SUBS_FAILED new client(s) could not subscribe, the second check in a row — /health answers 503 for this check"
  else
    tcg_log cluster "$SUBS_FAILED new client(s) could not subscribe — /health answers 503 if the next check finds more"
  fi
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
DELIVERY_WIDE=false
CANARY_MISSES=0
_misses=0
_wide_seen=0
if [ -f "$TCG_CANARY_DIR/client.pem" ] && [ -f "$TCG_CANARY_DIR/client.key" ] && [ -f "$TCG_CANARY_DIR/ca.pem" ]; then
  systemctl is-active --quiet "$CANARY_UNIT" 2>/dev/null || systemctl start --no-block "$CANARY_UNIT"
  DELIVERY=unknown
  # How long the misses have lasted: the canary's own monotonic "missed_for"; from a canary
  # without it, the misses times the interval (never the wall clock: a step of it would start
  # or hold back a restart). Stale either way round (a clock stepped back): no verdict.
  read -r _last _misses _missed_for _name _seq _seen < <(python3 - "$CANARY_STATE" <<'PY' 2>/dev/null
import json, re, sys, time
try:
    s = json.load(open(sys.argv[1]))
    interval = float(s.get("interval", 20))
    age = time.time() - float(s.get("at", 0))
    if abs(age) > max(90, 3 * interval):
        raise ValueError("stale")
    name = s.get("name") or ""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", name):
        raise ValueError("name")
    seen = [p for p in s.get("peers_seen") or [] if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", str(p))]
    misses = max(0, int(s.get("misses_in_row") or 0))
    f = s.get("missed_for")
    missed_for = int(f) if type(f) in (int, float) and f >= 0 else int(misses * interval)
    print(s.get("last") or "unknown", misses, missed_for, name, int(s.get("seq") or 0), ",".join(seen) or "-")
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
      CANARY_MISSES=${_misses:-0}
      if [ "${_misses:-0}" -ge "$DELIVERY_MISSES" ]; then
        DELIVERY=failing
        DELIVERY_OK=false
        DELIVERY_MISSED_FOR=${_missed_for:-0}
        _most "$PEER_DELIVERY_FAILING" "$PEER_DELIVERY_KNOWN" && _wide_seen=1
      fi ;;
  esac
  # Most of the others miss their canaries too: a cause they share, which neither a drain nor a
  # restart of this member mends.
  _hold "$WIDE_DELIVERY_HOLD" "$WIDE_CHECKS" "$_wide_seen" && DELIVERY_WIDE=true
  if [ "$DELIVERY_OK" = false ]; then
    if [ "$DELIVERY_WIDE" = true ]; then
      DELIVERY_OK=true
    elif _most "$PEER_DELIVERY_MISSING" "$PEER_DELIVERY_KNOWN" \
         && [ "$(_count "$WIDE_MAYBE" up)" -le "$WIDE_MAYBE_CHECKS" ]; then
      DELIVERY_OK=true               # theirs may be the same fault, a check behind
    elif [ "$DELIVERY_MISSED_FOR" -ge "$DELIVERY_RESTART_SECS" ] && [ "$MAJORITY" = 1 ]; then
      DELIVERY_RESTART=1
    fi
  fi
  [ "$DELIVERY" = failing ] || rm -f "$WIDE_MAYBE"
  if [ "$DELIVERY" = ok ]; then
    _expected=$PEER_CANARIES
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
  rm -f "$CANARY_STATE" "$DELIVERY_CROSS_BAD" "$WIDE_DELIVERY_HOLD" "$WIDE_MAYBE"
fi
[[ "$CANARY_NAME" =~ $NAME_RE ]] || CANARY_NAME=""

# ── State for /health ───────────────────────────────────────────────────────
_comps_json=$(printf '"%s", ' $TCG_COMPONENTS); _comps_json="[${_comps_json%, }]"
_missing_json="[]"
[ -n "$MISSING" ] && { _missing_json=$(printf '"%s", ' $MISSING); _missing_json="[${_missing_json%, }]"; }
_write_state() {
  printf '{"at": %s, "role": "%s", "components": %s, "members": %s, "reachable": %s, "quorum_enforced": %s, "quorum_ok": %s, "nats_link": "%s", "nats_link_ok": %s, "grid_servers": %s, "grid_ok": %s, "users": "%s", "users_ok": %s, "userfile": "%s", "userfile_peers": %s, "userfile_agree": %s, "subscription_failures": %s, "subscriptions_ok": %s, "subscriptions_failing": %s, "subscriptions_cluster_wide": %s, "delivery": "%s", "delivery_ok": %s, "delivery_cluster_wide": %s, "canary_name": "%s", "canary_seq": %s, "canary_misses": %s, "delivery_peers": %s, "delivery_peers_seen": %s, "missing": %s, "draining": %s, "restarting": %s, "claiming": %s}\n' \
    "$(date +%s)" "$TCG_ROLE" "$_comps_json" "$MEMBERS" "$REACHABLE" "$QUORUM_ENFORCED" "$QUORUM_OK" \
    "$NATS_LINK" "$NATS_LINK_OK" "$GRID_SERVERS" "$GRID_OK" "$USERS_STATE" "$USERS_OK" "$USERFILE_DIGEST" "$USERS_PEERS" "$USERS_AGREE" \
    "${SUBS_FAILED:-0}" "$SUBS_OK" "$SUBS_FAILING" "$SUBS_WIDE" "$DELIVERY" "$DELIVERY_OK" "$DELIVERY_WIDE" "$CANARY_NAME" "$CANARY_SEQ" "$CANARY_MISSES" "$DELIVERY_PEERS" "$DELIVERY_PEERS_SEEN" \
    "$_missing_json" "$DRAINING" "${1:-$STARTING}" "${2:-false}" > "$STATE_FILE.tmp" && mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}
_write_state

# ── Alerts (never a restart) ────────────────────────────────────────────────
# The restarts': in a check after them, so it holds up neither the restart nor the other members.
# Given up after a day (nobody to send to): it is in the log.
if [ -n "$(find "$RESTART_MAIL" -mmin +1440 2>/dev/null)" ]; then
  rm -f "$RESTART_MAIL" "$RESTART_MAIL.try"
fi
_wait=$(cat "$RESTART_MAIL.try" 2>/dev/null | tr -cd '0-9' | head -c 6)
if [ -s "$RESTART_MAIL" ] && [ "${_wait:-0}" -gt 1 ]; then
  echo $((_wait - 1)) > "$RESTART_MAIL.try"
elif [ -s "$RESTART_MAIL" ]; then
  if tcg_alert "TAK Cluster Alert on $TCG_SERVER" "The TAK cluster guard restarted part of this cluster member.

Server: $TCG_SERVER
Role: $TCG_ROLE (runs: $TCG_COMPONENTS)

$(tail -c 8000 "$RESTART_MAIL")

To check it:
  tail -100 $TAK_HOME/logs/takserver-messaging.log
  cat $STATE_FILE"; then
    rm -f "$RESTART_MAIL" "$RESTART_MAIL.try"
  else
    echo "$ALERT_RETRY_CHECKS" > "$RESTART_MAIL.try"
  fi
fi

if [ "$QUORUM_OK" = false ]; then
  _alert_once "$QUORUM_ALERTED" cluster "minority: reaches $REACHABLE of $MEMBERS members — /health answers 503" "TAK Cluster: $TCG_SERVER is cut off from the cluster" "This TAK Server host can reach only $REACHABLE of the $MEMBERS cluster members.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

Its clients and the clients of the other hosts no longer see each other.
Action taken: /health on this host answers 503, so the load balancers move its clients to the
hosts that still have the majority. TAK Server keeps running; the host reports healthy again as
soon as it reaches most of the cluster."
elif _alert_over "$QUORUM_ALERTED"; then
  tcg_log cluster "majority again: reaches $REACHABLE of $MEMBERS members"
  tcg_alert "TAK Cluster: $TCG_SERVER rejoined the cluster" "This TAK Server host reaches $REACHABLE of the $MEMBERS cluster members again and reports healthy.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)"
fi

if [ "$MEMBERS" -gt 0 ] && [ "$REACHABLE" -eq 0 ] && [ "$TAK_UP" = 1 ]; then
  _alert_once "$NATSDOWN_ALERTED" cluster "no NATS server reachable ($MEMBERS configured) — not restarting" "TAK Cluster: no NATS server reachable from $TCG_SERVER" "None of the $MEMBERS NATS servers accepts a connection from this host.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

CoT does not cross between TAK hosts until NATS is back. TAK Server is not restarted for this;
if NATS stays away for more than about two minutes, the cluster guard restarts messaging once
NATS answers again (TAK's NATS client does not reconnect after that)."
elif [ "$REACHABLE" -gt 0 ]; then
  _alert_over "$NATSDOWN_ALERTED"
fi

if [ "$USERS_OK" = false ]; then
  _alert_once "$USERS_ALERTED" cluster "UserAuthenticationFile.xml differs from all $USERS_PEERS other members — not restarting" "TAK Cluster: users on $TCG_SERVER differ from the other members" "This host's UserAuthenticationFile.xml does not match the copy on any of the $USERS_PEERS other cluster members that answered.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

Each messaging process uses its own copy from the moment it starts; clients whose user or groups
differ here may land in __ANON__, with no traffic to or from the other hosts.
Action taken: none. Fix: copy the right UserAuthenticationFile.xml (owner tak) here, then restart
takserver-messaging and takserver-api. Compare \"userfile\" at http://<member>:$TCG_HEALTH_PORT/cluster." "$USERFILE_DIGEST"
else
  _alert_over "$USERS_ALERTED"
fi

if [ "$DELIVERY_OK" = false ] && [ ! -f "$DELIVERY_ALERTED" ]; then
  touch "$DELIVERY_ALERTED"
  tcg_log cluster "CoT not delivered on this member: $_misses canary messages missed in a row — /health answers 503"
elif [ "$DELIVERY" = ok ] && [ -f "$DELIVERY_ALERTED" ]; then
  rm -f "$DELIVERY_ALERTED"
  tcg_log cluster "CoT delivered on this member again"
fi

if [ "$(cat "$DELIVERY_CROSS_BAD" 2>/dev/null || echo 0)" -ge "$DELIVERY_CROSS_CHECKS" ]; then
  _alert_once "$DELIVERY_CROSS_ALERTED" cluster "canaries of only $DELIVERY_PEERS_SEEN of $DELIVERY_PEERS other members reach this member — not restarting" "TAK Cluster: CoT between $TCG_SERVER and the other members is missing" "CoT sent on this member reaches its own clients, but the delivery canaries of only $DELIVERY_PEERS_SEEN of the $DELIVERY_PEERS other members that run one reached it in the last minute.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

Action taken: none. From one member it is not certain which side is broken: compare
\"delivery_peers_seen\" at http://<member>:$TCG_HEALTH_PORT/cluster on every member, and the Ignite grid."
elif [ "$(cat "$DELIVERY_CROSS_BAD" 2>/dev/null || echo 0)" -eq 0 ]; then
  _alert_over "$DELIVERY_CROSS_ALERTED"
fi

# A fault most members report at once: an alert, neither a drain nor a restart.
[ "$DELIVERY_WIDE" = true ] && rm -f "$WIDE_DELIVERY_ALERTED.clear"
if [ "$DELIVERY_WIDE" = true ]; then
  _alert_once "$WIDE_DELIVERY_ALERTED" cluster "CoT not delivered on this member ($_misses canary messages missed in a row), and $PEER_DELIVERY_FAILING of $PEER_DELIVERY_KNOWN other members miss theirs — cluster-wide, not draining, not restarting" "TAK Cluster: CoT is not delivered on most members" "The delivery canary on $TCG_SERVER has missed $_misses messages in a row, and the canaries of $PEER_DELIVERY_FAILING of the $PEER_DELIVERY_KNOWN other members that answered miss theirs too.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

A cause the members share: the canary's group taken away from the canary user (TAK copies it
to every member), or the Ignite grid as a whole. Draining every member would leave the load
balancers nothing, and restarting them all mends neither.
Action taken: none; /health is not failed for this. Compare \"delivery\" and \"canary_misses\"
at http://<member>:$TCG_HEALTH_PORT/cluster on every member."
elif _rearm "$WIDE_DELIVERY_ALERTED"; then
  tcg_log cluster "CoT delivery has not failed on most members for $((WIDE_REARM_CHECKS * CHECK_EVERY / 60)) min"
fi
[ "$SUBS_WIDE" = true ] && rm -f "$WIDE_SUBS_ALERTED.clear"
if [ "$SUBS_WIDE" = true ]; then
  _alert_once "$WIDE_SUBS_ALERTED" cluster "new clients cannot subscribe on most members — not draining" "TAK Cluster: new clients cannot subscribe on most members" "$SUBS_FAILED new client(s) on $TCG_SERVER could not subscribe (\"Remote exception adding subscription\"), and so did new clients on $PEER_SUBS_FAILING of the $PEER_SUBS_KNOWN other members that answered.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)

A cause the members share, most likely the Ignite grid. Action taken: none; /health is not
failed for this, so the load balancers keep every member.
  tail -100 $TAK_HOME/logs/takserver-messaging.log"
else
  _rearm "$WIDE_SUBS_ALERTED"
fi

# ── Restarts ────────────────────────────────────────────────────────────────
[ "$DRAINING" = false ] || exit 0      # a planned stop is under way

# A restart of this guard's cut short after the stop (its service timed out, or was stopped): the
# units look like a planned stop, which nothing here would ever start again.
if [ -f "$UNFINISHED" ]; then
  read -r _ub _uu _uc < "$UNFINISHED"
  ACTION=""
  if [ "$_ub" = "$BOOT_ID" ] && [[ "$_uu" =~ ^[0-9]{1,12}$ ]] && [ $((UPTIME - _uu)) -le $((2 * RESTART_MAX_SECS)) ]; then
    for _c in $TCG_COMPONENTS; do
      [[ " $_uc " == *" $_c "* ]] && ! systemctl is-active --quiet "takserver-$_c" && ACTION=$_uc
    done
  fi
  if [ -n "$ACTION" ]; then
    tcg_log restart "a restart was cut short before takserver-${ACTION// /, takserver-} were all started — starting them now"
    _mail "$(_tcg_ts)  The restart was cut short; starting takserver-${ACTION// /, takserver-} now."
    _write_state true
    _take_lock
    # Whole and in order: messaging must not start beside a config that is still starting.
    # shellcheck disable=SC2086
    tcg_stop $ACTION
    _start_and_wait
    exit 0
  fi
  rm -f "$UNFINISHED"
fi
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
    RESET="$OOM_PENDING"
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
  elif [ "$API_PORT_FAILS" -ge "$PORT_CHECKS" ]; then
    KIND=components; ACTION=api
    WHY="the API's 8443 has not been listening for $API_PORT_FAILS checks (devices on 8089 stay connected)"
    RESET="$API_PORT_BAD"
  elif [ "$NATS_LINK" = down ] && [ "$REACHABLE" -gt 0 ] && [ "$NATS_FAILS" -ge "$NATS_CHECKS" ]; then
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
  rm -f "$CAP_LOGGED" "$CAP_LOGGED.try" "$DEFER_LOGGED" "$DEFER_COUNT" "$DEFER_ALERTED" "$DEFER_ALERTED.try"
  exit 0
fi
_kind="${RESET##*/}"

# One member at a time: while another reports a restart under way or a drain (a planned stop),
# this one waits and looks again at the next check.
_defer() {
  if [ "$(cat "$DEFER_LOGGED" 2>/dev/null)" != "$_kind" ]; then
    echo "$_kind" > "$DEFER_LOGGED"
    tcg_log SKIP "$WHY — another member reports: $PEER_BUSY; restarting once none does"
  fi
  if [ "$(_count "$DEFER_COUNT" up)" -ge "$DEFER_ALERT_CHECKS" ]; then
    _alert_once "$DEFER_ALERTED" SKIP "$WHY — still waiting after $((DEFER_ALERT_CHECKS * CHECK_EVERY / 60)) min for another member ($PEER_BUSY)" "TAK Cluster: $TCG_SERVER is waiting for another member to restart" "The cluster guard would restart part of this member, but only one member goes at a time, and for $((DEFER_ALERT_CHECKS * CHECK_EVERY / 60)) minutes another one has reported: $PEER_BUSY.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)
Problem: $WHY

A drain left behind by an interrupted step looks like this: see \"draining\" and \"draining_for\" at
http://<member>:$TCG_HEALTH_PORT/cluster on every member, and end it there with
$TCG_DIR/start.sh undrain. A drain older than $((DRAIN_MAX_SECS / 60)) minutes is no longer waited for."
  fi
}
if [ -n "$PEER_BUSY" ]; then
  _defer
  exit 0
fi

if [ -e "$RESTART_LOCK" ]; then
  # "<boot id> <seconds since boot>" when it was taken; without them, its file's age.
  read -r _lb _lu 2>/dev/null < "$RESTART_LOCK"
  if [[ "$_lu" =~ ^[0-9]{1,12}$ ]] && [ "$_lb" = "$BOOT_ID" ] && [ "$_lu" -le "$UPTIME" ]; then
    _lage=$((UPTIME - _lu))
  elif [[ "$_lu" =~ ^[0-9]{1,12}$ ]] && [ -n "$_lb" ]; then
    _lage=$((RESTART_MAX_SECS + 1))                 # taken in an earlier boot
  else
    _lage=$(( NOW - $(stat -c %Y "$RESTART_LOCK" 2>/dev/null || echo 0) ))
    [ "$_lage" -lt 0 ] && _lage=$(( -_lage ))
  fi
  [ "$_lage" -le "$RESTART_MAX_SECS" ] && exit 0
  tcg_log restart "ignoring a restart lock $_lage s old: no restart runs longer than $RESTART_MAX_SECS s, so the run that took it was cut short"
  rm -f "$RESTART_LOCK"
fi

# The counters. Unreadable (a write that failed on a full disk truncates them) or from ahead of
# the clock (stepped back) counts as a restart just made, never as none: the file is written anew
# from now, so the cooldown ends 15 minutes later once it can be. An unreadable day's count is
# written anew too, with one restart left.
COUNTERS_BAD=""
_mark_restart() { echo "$BOOT_ID $UPTIME $NOW" > "$LAST_RESTART_FILE" 2>/dev/null; }
if [ -e "$LAST_RESTART_FILE" ]; then
  _since_last=""
  read -r _a _b _ 2>/dev/null < "$LAST_RESTART_FILE"
  if [[ "$_b" =~ ^[0-9]{1,12}$ ]] && [ "$_a" = "$BOOT_ID" ] && [ "$_b" -le "$UPTIME" ]; then
    _since_last=$((UPTIME - _b))                     # this boot: seconds since boot, no clock
  elif [[ "$_b" =~ ^[0-9]{1,12}$ ]] && [[ "$_a" =~ ^[A-Za-z0-9-]{1,64}$ ]] && [ "$_a" != "$BOOT_ID" ]; then
    _since_last=none                                 # an earlier boot: its own grace holds
  elif [[ "$_a" =~ ^[0-9]{1,12}$ ]] && [ -z "$_b" ] && [ "$_a" -le "$NOW" ]; then
    _since_last=$((NOW - _a))                        # an older guard's wall-clock time
  fi
  if [ -z "$_since_last" ]; then
    if _mark_restart; then
      tcg_log SKIP "$WHY — last_restart_time could not be read; counted as a restart just made (cooldown from now)"
      exit 0
    fi
    COUNTERS_BAD="last_restart_time cannot be written"
  elif [ "$_since_last" != none ] && [ "$_since_last" -lt "$COOLDOWN_SECS" ]; then
    exit 0
  fi
fi
# The day's count: a window of 24 hours, measured in seconds since boot within a boot and by the
# wall clock across one; begun "in the future" (the clock stepped back) it begins again from now
# and keeps its count.
read -r _wb _wu _ww 2>/dev/null < "$DAILY_WINDOW_FILE"
_elapsed=""
if [[ "$_wu" =~ ^[0-9]{1,12}$ ]] && [ "$_wb" = "$BOOT_ID" ] && [ "$_wu" -le "$UPTIME" ]; then
  _elapsed=$((UPTIME - _wu))
elif [[ "$_ww" =~ ^[0-9]{1,12}$ ]]; then
  _elapsed=$((NOW - _ww))
elif [[ "$_wb" =~ ^[0-9]{1,12}$ ]] && [ -z "$_wu" ]; then
  _elapsed=$((NOW - _wb))                            # an older guard's wall-clock time
fi
if [ ! -e "$DAILY_WINDOW_FILE" ] || { [ -n "$_elapsed" ] && [ "$_elapsed" -ge 86400 ]; }; then
  echo "$BOOT_ID $UPTIME $NOW" > "$DAILY_WINDOW_FILE" 2>/dev/null
  echo 0 > "$DAILY_COUNT_FILE" 2>/dev/null
elif [ -z "$_elapsed" ] || [ "$_elapsed" -lt 0 ]; then
  echo "$BOOT_ID $UPTIME $NOW" > "$DAILY_WINDOW_FILE" 2>/dev/null
fi
_daily=$(cat "$DAILY_COUNT_FILE" 2>/dev/null)
if ! [[ "$_daily" =~ ^[0-9]{1,6}$ ]] && [ -z "$COUNTERS_BAD" ]; then
  if { echo $((MAX_DAILY_RESTARTS - 1)) > "$DAILY_COUNT_FILE" \
       && echo "$BOOT_ID $UPTIME $NOW" > "$DAILY_WINDOW_FILE" && _mark_restart; } 2>/dev/null; then
    tcg_log SKIP "$WHY — restart_count_24h could not be read; counted as a restart just made, one left for the next 24 h"
    exit 0
  fi
  COUNTERS_BAD="restart_count_24h cannot be written"
fi
if [ -n "$COUNTERS_BAD" ] || [ "$_daily" -ge "$MAX_DAILY_RESTARTS" ]; then
  _why="daily restart cap ($MAX_DAILY_RESTARTS) reached"
  [ -n "$COUNTERS_BAD" ] && { _why="the restart counters cannot be kept ($COUNTERS_BAD in $STATE_DIR: a full disk?), so no restart"; _kind="counters"; }
  _alert_once "$CAP_LOGGED" SKIP "$WHY — $_why, manual intervention required" "TAK Cluster: $TCG_SERVER needs a person" "The cluster guard would restart part of this cluster member, but $_why.

Server: $TCG_SERVER
Time (UTC): $(_tcg_ts)
Problem: $WHY

/health on this host answers 503 while this lasts where the problem is one it covers." "$_kind"
  exit 0
fi
rm -f "$CAP_LOGGED" "$CAP_LOGGED.try"

# Another member may have come to the same point since this check read its page (4 s ago when a
# third one did not answer). Say so, let every check that has not seen it finish, and look again:
# one restarting goes first, and of two about to, the one listed first.
_write_state true true
sleep "$CLAIM_SECS"
PEER_BUSY=$(_peers_say | sed -n 's/^busy=//p' | grep -vxF 'claiming, listed after' | paste -sd';')
if [ -n "$PEER_BUSY" ]; then
  _write_state
  _defer
  exit 0
fi
rm -f "$DEFER_LOGGED" "$DEFER_COUNT" "$DEFER_ALERTED" "$DEFER_ALERTED.try"

# Recorded before it is made: a restart that cannot be counted is not made (a restart every
# check on a full disk is worse than none).
if ! { _mark_restart && echo $((_daily + 1)) > "$DAILY_COUNT_FILE"; } 2>/dev/null; then
  tcg_log SKIP "$WHY — the restart cannot be recorded in $STATE_DIR (a full disk?), so it is not made"
  _write_state
  exit 0
fi

# No longer only about to.
_write_state true
case "$KIND" in
  rejoin)     _what="$TCG_IGNITE_UNIT, then takserver-${TCG_COMPONENTS// /, takserver-}" ;;
  member)     _what="takserver-${TCG_COMPONENTS// /, takserver-}" ;;
  components) _what="takserver-${ACTION// /, takserver-}" ;;
esac
tcg_log restart "$WHY — restarting $_what"
_mail "$(_tcg_ts)  $TCG_SERVER was out of step: $WHY
  Restarting $_what on this host only (clients connected to it reconnect)."

[ "$KIND" = components ] || ACTION=$TCG_COMPONENTS
_take_lock
echo "$BOOT_ID $UPTIME $ACTION" > "$UNFINISHED"
# This member's TAK before its Ignite server: TAK's processes are clients of the grid it was left
# in, and coming back into the big grid as they are halted every other member's messaging (Ignite's
# service redeployment, seen twice). Stopped, they start anew as clients of the grid it rejoins.
# shellcheck disable=SC2086
tcg_stop $ACTION
# Ignite CLIENT state (the data lives on the Ignite servers).
[ "$KIND" = components ] || rm -rf "${TAK_HOME:?}/work"
# What the stopped JVMs logged until the end is not news of the new ones.
for _c in $ACTION; do
  _oom_lines "$_c" >/dev/null
done
if [ "$KIND" = rejoin ]; then
  systemctl restart "$TCG_IGNITE_UNIT"
  for _i in $(seq 1 24); do
    journalctl -u "$TCG_IGNITE_UNIT" --since "-2min" -o cat --no-pager 2>/dev/null \
      | grep -o 'servers=[0-9]*' | tail -1 | grep -qE "servers=($(seq -s'|' $(( MEMBERS / 2 + 1 )) "$MEMBERS"))\$" && break
    sleep 5
  done
fi
_start_and_wait
rm -f "$RESET" "$PROCS_BAD" "$PORT_BAD" "$API_PORT_BAD" "$OOM_PENDING"
exit 0

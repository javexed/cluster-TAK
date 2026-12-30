#!/bin/bash
# The plugin manager (takserver-plugins, tak_cluster_plugins) registers its plugins with messaging
# once, as it starts, through an Ignite service. After a whole-cluster restart that call can reach
# a messaging process that has joined the grid but has not finished starting: TAK 5.8 logs
# "error inititalizing plugins" (a NullPointerException in PluginStore.getInstance), never tries
# again, and messaging sends the plugins nothing, while /Marti/api/plugins/info/all still lists
# them as started (lab, 2026-12-17). Restarting the plugin manager alone, once the members are up,
# registers them.
#
# The manager is also an Ignite client, through the 127.0.0.1:47500 relay to this member's Ignite
# server. When that server goes away (lab, 2026-12-21: it halted on SEGMENTATION and systemd
# restarted it ten seconds later), the client tries once to reconnect, logs "Failed to reconnect
# to cluster", and gives up: the manager stays active, cut off from the grid, and TAK answers its
# plugin list with 500 until the manager is restarted.
#
# Run every minute by tak-plugins-registered.timer on the member that runs the plugin manager:
# when the manager's current run (the log from its last "Starting PluginService") finished
# starting with that error, or lost the grid after it started and has not reconnected, restart it,
# at most once every TAK_PLUGINS_GAP seconds (300). TAK begins a new log each day, so the run's start
# is usually in an older one: a log without a start is a started run's (lab, 2026-12-27: cut off
# for a day, unnoticed). A stopped manager is left alone (Guard Dog starts and stops it).
set -u
LOG=${TAK_PLUGINS_LOG:-/opt/tak/logs/takserver-plugins.log}
STAMP=${TAK_PLUGINS_STAMP:-/run/tak-plugins-registered.last}
GAP=${TAK_PLUGINS_GAP:-300}
UNIT=takserver-plugins

systemctl is-active --quiet "$UNIT" || exit 0
[ -r "$LOG" ] || exit 0

# "<run> <error> <started> <lost>" for the last run in the log: run 0 when the log holds no start
# (it was rotated since), error 1 when that run could not register, started 1 once it finished,
# lost 1 when it gave up on the grid after it started (run 0: it had) and no reconnect followed.
read -r run err started lost < <(awk '
  /Starting PluginService/ { run = 1; err = 0; started = 0; lost = 0 }
  run && /error inititalizing plugins/ { err = 1 }
  run && /Started PluginService/ { started = 1 }
  (started || !run) && /Failed to reconnect to cluster/ { lost = 1 }
  (started || !run) && /[Rr]econnected/ { lost = 0 }
  END { print run + 0, err + 0, started + 0, lost + 0 }' "$LOG")
if [ "$run" = 1 ] && [ "$started" = 1 ] && [ "$err" = 1 ]; then
  why="could not register its plugins with messaging (error inititalizing plugins)"
elif [ "$lost" = 1 ]; then
  why="lost the Ignite grid and gave up reconnecting (Failed to reconnect to cluster)"
else
  exit 0
fi

now=$(date +%s)
last=$(cat "$STAMP" 2>/dev/null || echo 0)
case $last in ''|*[!0-9]*) last=0 ;; esac
[ $((now - last)) -ge "$GAP" ] || exit 0
echo "$now" > "$STAMP"
logger -t tak-plugins-registered "the plugin manager $why: restarting it"
systemctl restart "$UNIT"

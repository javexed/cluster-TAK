#!/bin/bash
# The plugin manager (takserver-plugins, tak_cluster_plugins) registers its plugins with messaging
# once, as it starts, through an Ignite service. After a whole-cluster restart that call can reach
# a messaging process that has joined the grid but has not finished starting: TAK 5.8 logs
# "error inititalizing plugins" (a NullPointerException in PluginStore.getInstance), never tries
# again, and messaging sends the plugins nothing, while /Marti/api/plugins/info/all still lists
# them as started (lab, 2026-12-17). Restarting the plugin manager alone, once the members are up,
# registers them.
#
# Run every minute by tak-plugins-registered.timer on the member that runs the plugin manager:
# when the manager's current run (the log from its last "Starting PluginService") finished
# starting with that error, restart it, at most once every TAK_PLUGINS_GAP seconds (300). A
# stopped manager is left alone (Guard Dog starts and stops it).
set -u
LOG=${TAK_PLUGINS_LOG:-/opt/tak/logs/takserver-plugins.log}
STAMP=${TAK_PLUGINS_STAMP:-/run/tak-plugins-registered.last}
GAP=${TAK_PLUGINS_GAP:-300}
UNIT=takserver-plugins

systemctl is-active --quiet "$UNIT" || exit 0
[ -r "$LOG" ] || exit 0

# "<run> <error> <started>" for the last run in the log: run 0 when the log holds no start (it
# was rotated since), error 1 when that run could not register, started 1 once it finished.
read -r run err started < <(awk '
  /Starting PluginService/ { run = 1; err = 0; started = 0 }
  run && /error inititalizing plugins/ { err = 1 }
  run && /Started PluginService/ { started = 1 }
  END { print run + 0, err + 0, started + 0 }' "$LOG")
[ "$run" = 1 ] && [ "$err" = 1 ] && [ "$started" = 1 ] || exit 0

now=$(date +%s)
last=$(cat "$STAMP" 2>/dev/null || echo 0)
case $last in ''|*[!0-9]*) last=0 ;; esac
[ $((now - last)) -ge "$GAP" ] || exit 0
echo "$now" > "$STAMP"
logger -t tak-plugins-registered "the plugin manager could not register its plugins with messaging (error inititalizing plugins): restarting it"
systemctl restart "$UNIT"

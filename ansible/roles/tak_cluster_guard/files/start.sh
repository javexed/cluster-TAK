#!/bin/bash
# The TAK cluster guard: this member's TAK components, in TAK's order. Managed by cluster-TAK.
#
#   start.sh                  tak-cluster-guard-start.service: start this member's components
#                             (config first; a member without config once the primary's 8443
#                             answers), at boot and whenever the cluster operations start it.
#   start.sh condition        takserver.service's ExecCondition (drop-in tak-cluster-guard.conf):
#                             exit 1, so systemd skips takserver.service, on a member; 0 on a
#                             host that is not one (or a member made standalone for TAK's own
#                             upgrade), where takserver.service starts as usual. With a
#                             cluster.json it fails closed: when it cannot tell (lib.sh missing,
#                             python3 failing, cluster.json or CoreConfig unreadable), exit 1.
#   start.sh stop             the start unit's ExecStop: when the machine is shutting down,
#                             drain (below). The unit is ordered after the TAK units, the login
#                             sessions TAK's init scripts run in and the health endpoint, so
#                             systemd stops it, and waits for this, before them.
#   start.sh drain [s]        /health answers 503 from now on, then wait s seconds (cluster.json
#                             "drain_seconds", 10): the load balancers move the clients away
#                             before TAK stops. For any planned stop; /run is empty after a reboot.
#   start.sh undrain          /health answers as the checks say again.
#   start.sh stop-components  stop this member's components (only TAK's own JVMs, never the
#                             Ignite server); exit 1 naming any still running.
if [ "${1:-}" = condition ]; then
  # takserver.service started whole beside the guard's start runs a second config service, and
  # messaging can wait on it forever: on a host with a cluster.json, not knowing skips it.
  [ -e "${TCG_ETC:-/etc/tak-cluster-guard}/cluster.json" ] || exit 0
  # shellcheck source=lib.sh
  . "${TCG_DIR:-/opt/tak-cluster-guard}/lib.sh" 2>/dev/null || exit 1
  [ "$TCG_CONF_READ" = 1 ] || exit 1
  [ -n "$TCG_COMPONENTS" ] || exit 0            # a cluster.json without messaging: no member
  _el=$(tcg_cluster_element) || exit 1          # CoreConfig unreadable, or python3 not running
  tcg_cluster_mode_of "$_el" && exit 1
  exit 0
fi

# shellcheck source=lib.sh
. "${TCG_DIR:-/opt/tak-cluster-guard}/lib.sh" || exit 0

tcg_member || exit 0

case "${1:-}" in
  stop)
    [ "$(systemctl is-system-running 2>/dev/null)" = stopping ] || exit 0
    set -- drain ;;
esac
case "${1:-}" in
  drain)
    mkdir -p "$TCG_RUN" && touch "$TCG_DRAIN_FLAG"
    # Long enough for the health endpoint's cached answer (3 s) to expire and for every load
    # balancer to fail its check as often as it needs to take the member out.
    _s=${2:-$TCG_DRAIN}; case "$_s" in ''|*[!0-9]*) _s=$TCG_DRAIN ;; esac
    sleep "$_s"
    exit 0 ;;
  undrain)
    rm -f "$TCG_DRAIN_FLAG"
    exit 0 ;;
  stop-components)
    # A restart of the guard's own under way would start TAK again in the middle of this stop. Twice:
    # its timer starts a new check at once, which can still find messaging up and restart it; one
    # that starts after the first round finds a planned stop.
    for _ in 1 2; do
      systemctl stop tak-cluster-guard-watch.service
      rm -f "$TCG_RUN/restart.unfinished" "$TCG_RUN/restart.lock"
      # shellcheck disable=SC2086
      tcg_stop $TCG_COMPONENTS
    done
    # A failed unit stays failed when stopped, and the guard starts a failed one again.
    # shellcheck disable=SC2046,SC2086
    systemctl reset-failed $(printf 'takserver-%s ' $TCG_COMPONENTS) 2>/dev/null
    # shellcheck disable=SC2086
    _left=$(tcg_stopped $TCG_COMPONENTS) || { echo "still running: $_left"; exit 1; }
    exit 0 ;;
  '') ;;
  *) echo "usage: start.sh [condition|stop|drain [s]|undrain|stop-components]" >&2; exit 2 ;;
esac

rm -f "$TCG_DRAIN_FLAG"     # started again after a planned stop without a reboot
# Already running (the unit started on a member that runs, as when cluster-TAK installs the
# guard on a running cluster): nothing to start. A member's components are stopped before every
# planned start (tasks/cluster_stop.yml, cluster_member_restart.yml, os_patch_vm.yml).
tcg_running && exit 0
# shellcheck disable=SC2086
tcg_start $TCG_COMPONENTS

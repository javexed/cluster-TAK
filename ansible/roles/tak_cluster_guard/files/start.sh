#!/bin/bash
# The TAK cluster guard: this member's TAK components, in TAK's order. Managed by cluster-TAK.
#
#   start.sh                  tak-cluster-guard-start.service: start this member's components
#                             (config first; a member without config once the primary's 8443
#                             answers), at boot and whenever the cluster operations start it.
#   start.sh condition        takserver.service's ExecCondition (drop-in tak-cluster-guard.conf):
#                             exit 1, so systemd skips takserver.service, on a member; 0 on a
#                             host that is not one (or a member made standalone for TAK's own
#                             upgrade), where takserver.service starts as usual.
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
# shellcheck source=lib.sh
. "${TCG_DIR:-/opt/tak-cluster-guard}/lib.sh" || exit 0

if [ "${1:-}" = condition ]; then
  tcg_member && exit 1
  exit 0
fi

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
    # shellcheck disable=SC2086
    tcg_stop $TCG_COMPONENTS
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

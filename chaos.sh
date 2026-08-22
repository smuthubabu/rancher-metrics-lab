#!/usr/bin/env bash
# Cause, on demand, each failure mode the dashboard is built to catch.
# Requires a port-forward to the app:  ./open.sh app     (or run ./open.sh all)
#
#   ./chaos.sh pool      exhaust the DB connection pool
#   ./chaos.sh threads   leak JVM threads
#   ./chaos.sh cpu       drive CPU usage into the limit and cause throttling
#   ./chaos.sh memory    retain heap until the container is OOMKilled
#   ./chaos.sh load      steady background traffic (run in its own terminal)
#   ./chaos.sh reset     release retained memory
set -euo pipefail

APP=${APP:-http://localhost:8080}
say() { printf '\n\033[1m%s\033[0m\n' "$1"; }
watch_hint() { printf '   \033[2mwatch: %s\033[0m\n' "$1"; }

reachable() {
  curl -sf --max-time 3 "$APP/api/orders" >/dev/null 2>&1 && return 0
  echo "Cannot reach $APP"
  echo "Start the port-forward first:  kubectl -n lab port-forward svc/metrics-lab 8080:8080"
  exit 1
}

case "${1:-}" in

  pool)
    reachable
    say "Exhausting the connection pool (maximum-pool-size is 10)"
    watch_hint "pool panels — active pins to 10, pending climbs above 0"
    echo "   firing 30 concurrent requests that each hold a connection for 20s…"
    for _ in $(seq 1 30); do
      curl -s --max-time 40 "$APP/api/slow?ms=20000" >/dev/null &
    done
    echo "   waiting for them to drain…"
    wait
    echo "   done. Check hikaricp_connections_timeout_total — anything above zero is a"
    echo "   request that got an exception instead of a connection."
    ;;

  threads)
    reachable
    say "Leaking threads"
    watch_hint "JVM live threads — climbs and never comes back down"
    for _ in 1 2 3 4; do
      n=$(curl -s "$APP/api/leak?n=40" | tr -d '{}"' )
      echo "   $n"
      sleep 3
    done
    echo "   160 parked threads added. They are non-daemon and never exit —"
    echo "   restart the pod to clear them:  kubectl -n lab rollout restart deploy/metrics-lab"
    ;;

  cpu)
    reachable
    say "Burning CPU (container limit is 1 core)"
    watch_hint "CPU cores panel, then the CPU throttling panel"
    for _ in $(seq 1 6); do
      curl -s --max-time 60 "$APP/api/burn?ms=30000" >/dev/null &
    done
    echo "   6 concurrent burners for 30s. Throttling should climb well above 5%."
    wait
    echo "   done."
    ;;

  memory)
    reachable
    say "Walking into the memory limit (container limit is 768Mi)"
    watch_hint "Memory working set panel — then the pod restarting"
    for _ in $(seq 1 12); do
      out=$(curl -s --max-time 30 "$APP/api/allocate?mb=50" || echo '{"gone":true}')
      echo "   $out"
      sleep 4
    done
    echo
    echo "   If the pod vanished mid-loop, that was the OOMKill. Confirm it:"
    echo "     kubectl -n lab get pods"
    echo "     kubectl -n lab describe pod -l app=metrics-lab | grep -A3 'Last State'"
    echo "   Note there is no OutOfMemoryError in the logs — the kernel killed the"
    echo "   process before the JVM could report anything. That is the whole lesson."
    ;;

  load)
    reachable
    say "Steady background traffic (ctrl-C to stop)"
    watch_hint "request rate and latency panels"
    while true; do
      for _ in $(seq 1 8); do curl -s "$APP/api/orders" >/dev/null & done
      wait
      sleep 0.4
    done
    ;;

  reset)
    reachable
    say "Releasing retained memory"
    curl -s "$APP/api/release"; echo
    ;;

  *)
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac

#!/usr/bin/env bash
# Port-forward the consoles. Backgrounds them and prints the URLs.
#   ./open.sh all | grafana | prometheus | app | stop
set -euo pipefail

MON_NS=monitoring
RELEASE=kps
PIDFILE=/tmp/metrics-lab-portforwards.pid

start() {
  local name=$1 ns=$2 svc=$3 ports=$4
  kubectl -n "$ns" port-forward "svc/$svc" "$ports" >/dev/null 2>&1 &
  echo $! >> "$PIDFILE"
  printf '  \033[32m✓\033[0m %-11s http://localhost:%s\n' "$name" "${ports%%:*}"
}

case "${1:-all}" in
  stop)
    if [ -f "$PIDFILE" ]; then
      while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$PIDFILE"
      rm -f "$PIDFILE"
      echo "Port-forwards stopped."
    else
      echo "Nothing running."
    fi
    ;;
  grafana)    : > "$PIDFILE"; start grafana    "$MON_NS" "$RELEASE-grafana" 3000:80 ;;
  prometheus) : > "$PIDFILE"; start prometheus "$MON_NS" "$RELEASE-kube-prometheus-stack-prometheus" 9090:9090 ;;
  app)        : > "$PIDFILE"; start app        lab       metrics-lab 8080:8080 ;;
  all)
    : > "$PIDFILE"
    start grafana    "$MON_NS" "$RELEASE-grafana" 3000:80
    start prometheus "$MON_NS" "$RELEASE-kube-prometheus-stack-prometheus" 9090:9090
    start app        lab       metrics-lab 8080:8080
    echo
    echo "  Grafana login: admin / admin"
    echo "  Stop them all with: ./open.sh stop"
    ;;
  *) echo "usage: $0 [all|grafana|prometheus|app|stop]"; exit 1 ;;
esac

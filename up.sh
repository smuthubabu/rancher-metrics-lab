#!/usr/bin/env bash
# Stand up the whole lab: cluster, monitoring stack, Postgres, the Spring Boot
# app, the ServiceMonitor, the alert rules and the dashboard.
#
#   ./up.sh                          create a fresh k3d cluster (default)
#   ./up.sh --use-current-context    install into the cluster kubectl already points at
#
# Idempotent: safe to re-run. Roughly 4 minutes cold, 45 seconds warm.
set -euo pipefail

CLUSTER=metrics-lab
NS=lab
MON_NS=monitoring
RELEASE=kps
IMAGE=metrics-lab:1.0.0
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USE_CURRENT=false
[ "${1:-}" = "--use-current-context" ] && USE_CURRENT=true

step() { printf '\n\033[1m▸ %s\033[0m\n' "$1"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
die()  { printf '  \033[31m✗ %s\033[0m\n' "$1" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "$1 not found. Run ./preflight.sh"; }

step "Checking prerequisites"
need kubectl
need helm
if [ "$USE_CURRENT" = false ]; then
  need docker
  need k3d
  docker info >/dev/null 2>&1 || die "docker daemon not responding. Start Docker Desktop or Rancher Desktop."
  ok "docker, k3d, kubectl, helm"
else
  kubectl cluster-info >/dev/null 2>&1 || die "current kubectl context is not reachable"
  ok "using existing context: $(kubectl config current-context)"
fi

# ----------------------------------------------------------------- cluster
if [ "$USE_CURRENT" = false ]; then
  step "Cluster"
  if k3d cluster list 2>/dev/null | awk '{print $1}' | grep -qx "$CLUSTER"; then
    ok "k3d cluster '$CLUSTER' already exists"
    k3d cluster start "$CLUSTER" >/dev/null 2>&1 || true
  else
    k3d cluster create --config "$HERE/lab/k3d-cluster.yaml"
    ok "k3d cluster '$CLUSTER' created"
  fi
  kubectl config use-context "k3d-$CLUSTER" >/dev/null
fi
kubectl get nodes

# ----------------------------------------------------------------- app image
step "Building the application image"
if docker image inspect "$IMAGE" >/dev/null 2>&1 && [ "${REBUILD:-0}" != "1" ]; then
  ok "$IMAGE already built (REBUILD=1 ./up.sh to force)"
else
  docker build -t "$IMAGE" "$HERE/app"
  ok "built $IMAGE"
fi
if [ "$USE_CURRENT" = false ]; then
  k3d image import "$IMAGE" -c "$CLUSTER"
  ok "imported into the cluster"
else
  echo "  NOTE: with --use-current-context the image must be reachable by your"
  echo "        cluster. For kind:  kind load docker-image $IMAGE"
  echo "        For a remote cluster, push it to a registry and edit lab/20-app.yaml."
fi

# ----------------------------------------------------------------- monitoring
step "Monitoring stack (kube-prometheus-stack)"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null
helm upgrade --install "$RELEASE" prometheus-community/kube-prometheus-stack \
  --namespace "$MON_NS" --create-namespace \
  --values "$HERE/lab/monitoring-values.yaml" \
  --wait --timeout 8m
ok "kube-prometheus-stack ready in $MON_NS"

# ----------------------------------------------------------------- workloads
step "Lab workloads"
kubectl apply -f "$HERE/lab/00-namespace.yaml"
kubectl apply -f "$HERE/lab/10-postgres.yaml"
kubectl -n "$NS" rollout status deploy/postgres --timeout=180s
ok "postgres ready"

kubectl apply -f "$HERE/lab/20-app.yaml"
kubectl -n "$NS" rollout status deploy/metrics-lab --timeout=300s
ok "metrics-lab ready"

kubectl apply -f "$HERE/lab/30-servicemonitor.yaml"
kubectl apply -f "$HERE/lab/40-prometheusrule.yaml"
ok "ServiceMonitor + PrometheusRule applied"

# ----------------------------------------------------------------- dashboard
step "Dashboard"
kubectl -n "$MON_NS" create configmap app-perf-dashboard \
  --from-file=app-perf.json="$HERE/lab/dashboard-lab.json" \
  --dry-run=client -o yaml \
  | kubectl label -f - --local --dry-run=client -o yaml grafana_dashboard=1 \
  | kubectl apply -f -
ok "dashboard ConfigMap applied (Grafana's sidecar imports it within ~60s)"

# ----------------------------------------------------------------- verify
step "Verifying the scrape target"
echo "  waiting for Prometheus to discover the app (up to 90s)…"
for _ in $(seq 1 18); do
  n=$(kubectl -n "$MON_NS" exec -c prometheus \
        statefulset/prometheus-"$RELEASE"-kube-prometheus-prometheus -- \
        wget -qO- 'http://localhost:9090/api/v1/query?query=up{job="metrics-lab"}' 2>/dev/null \
      | grep -o '"value"' | wc -l | tr -d ' ')
  if [ "${n:-0}" -gt 0 ]; then ok "target is UP ($n pods scraped)"; break; fi
  sleep 5
done
[ "${n:-0}" -gt 0 ] || printf '  \033[33m! target not up yet - check ./scripts/troubleshoot.sh\033[0m\n'

cat <<EOF

$(printf '\033[1m✔ Lab is up.\033[0m')

  Open the consoles (each blocks; run in separate terminals, or use ./open.sh):
    kubectl -n $MON_NS port-forward svc/$RELEASE-grafana 3000:80
       → http://localhost:3000   admin / admin
       → Dashboards → "App Performance … (lab)"

    kubectl -n $MON_NS port-forward svc/$RELEASE-kube-prometheus-prometheus 9090:9090
       → http://localhost:9090/targets

    kubectl -n $NS port-forward svc/metrics-lab 8080:8080
       → http://localhost:8080/api/orders

  Then break things on purpose and watch the panels:
    ./chaos.sh pool      exhaust the connection pool
    ./chaos.sh threads   leak threads
    ./chaos.sh cpu       drive CPU throttling
    ./chaos.sh memory    walk into the memory limit and get OOMKilled
    ./chaos.sh load      steady background traffic

  Tear down:  ./down.sh
EOF

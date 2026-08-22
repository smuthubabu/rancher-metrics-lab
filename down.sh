#!/usr/bin/env bash
# Remove the lab. By default deletes the whole k3d cluster, which is the
# fastest and most complete cleanup.
#
#   ./down.sh                 delete the k3d cluster entirely
#   ./down.sh --workloads     keep the cluster, remove only what up.sh installed
set -euo pipefail

CLUSTER=metrics-lab
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "${1:-}" = "--workloads" ]; then
  echo "Removing lab workloads, keeping the cluster…"
  kubectl delete -f "$HERE/lab/40-prometheusrule.yaml" --ignore-not-found
  kubectl delete -f "$HERE/lab/30-servicemonitor.yaml" --ignore-not-found
  kubectl delete -f "$HERE/lab/20-app.yaml" --ignore-not-found
  kubectl delete -f "$HERE/lab/10-postgres.yaml" --ignore-not-found
  kubectl delete -f "$HERE/lab/00-namespace.yaml" --ignore-not-found
  kubectl -n monitoring delete configmap app-perf-dashboard --ignore-not-found
  helm -n monitoring uninstall kps 2>/dev/null || true
  echo "Done. Note: the Prometheus Operator CRDs are left behind by design -"
  echo "helm does not remove them. kubectl get crd | grep monitoring.coreos.com"
else
  if k3d cluster list 2>/dev/null | awk '{print $1}' | grep -qx "$CLUSTER"; then
    k3d cluster delete "$CLUSTER"
    echo "Cluster '$CLUSTER' deleted."
  else
    echo "No k3d cluster named '$CLUSTER'. Nothing to do."
    echo "(If you used --use-current-context, run: ./down.sh --workloads)"
  fi
fi

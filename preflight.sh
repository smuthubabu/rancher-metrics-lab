#!/usr/bin/env bash
# Reports what Kubernetes tooling this machine already has and recommends a path.
# Read-only: creates nothing, changes nothing.
set -uo pipefail

bold() { printf '\033[1m%s\033[0m\n' "$1"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
no()   { printf '  \033[31m✗\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; }

have() { command -v "$1" >/dev/null 2>&1; }

bold "Machine"
printf '  %s %s, %s cores, %s GB RAM\n' \
  "$(uname -s)" "$(uname -m)" \
  "$(sysctl -n hw.ncpu 2>/dev/null || nproc)" \
  "$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 ))"

echo
bold "Tooling"
for t in docker kubectl helm k3d kind minikube colima; do
  if have "$t"; then
    ver=$("$t" version --short 2>/dev/null | head -1 || "$t" --version 2>/dev/null | head -1)
    ok "$t  ${ver:-installed}"
  else
    no "$t"
  fi
done

echo
bold "Container runtime"
if have docker && docker info >/dev/null 2>&1; then
  ok "docker daemon responding ($(docker info --format '{{.ServerVersion}}' 2>/dev/null))"
  ok "context: $(docker context show 2>/dev/null || echo default)"
else
  no "no reachable docker daemon (start Docker Desktop, Rancher Desktop, or colima)"
fi

echo
bold "Existing clusters"
if have kubectl; then
  ctxs=$(kubectl config get-contexts -o name 2>/dev/null)
  if [ -n "$ctxs" ]; then
    while IFS= read -r c; do ok "context: $c"; done <<< "$ctxs"
    cur=$(kubectl config current-context 2>/dev/null || echo none)
    echo "  current: $cur"
    if kubectl cluster-info >/dev/null 2>&1; then
      ok "current context is reachable"
      echo "  server : $(kubectl version -o json 2>/dev/null | grep -o '\"gitVersion\":\"[^\"]*\"' | tail -1 | cut -d'\"' -f4)"
      echo "  nodes  : $(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
      if kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
        ok "Prometheus Operator CRDs already present"
      else
        warn "no Prometheus Operator CRDs - monitoring stack not installed here yet"
      fi
      if kubectl get ns cattle-monitoring-system >/dev/null 2>&1; then
        ok "cattle-monitoring-system exists - this looks like a Rancher-managed cluster"
      fi
    else
      warn "current context is not reachable (cluster stopped?)"
    fi
  else
    no "no kubectl contexts configured"
  fi
fi

echo
bold "Recommendation"
if have k3d && docker info >/dev/null 2>&1; then
  echo "  k3d and docker are both ready → run ./up.sh"
elif docker info >/dev/null 2>&1; then
  echo "  docker is ready but k3d is missing → brew install k3d, then ./up.sh"
  echo "  (or reuse an existing cluster: ./up.sh --use-current-context)"
elif have kubectl && kubectl cluster-info >/dev/null 2>&1; then
  echo "  you already have a reachable cluster → ./up.sh --use-current-context"
  echo "  this skips cluster creation and installs the stack into what you have"
else
  echo "  nothing usable yet. Easiest path on an Apple Silicon Mac:"
  echo "     brew install --cask rancher-desktop     # provides docker + k3s"
  echo "     brew install k3d helm"
  echo "  then re-run ./preflight.sh"
fi
echo

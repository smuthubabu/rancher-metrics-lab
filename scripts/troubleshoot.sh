#!/usr/bin/env bash
# Works through the usual reasons a scrape target does not appear, in the order
# they actually go wrong. Read-only.
set -uo pipefail

NS=lab
MON_NS=monitoring
RELEASE=kps
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; }
step() { printf '\n\033[1m%s\033[0m\n' "$1"; }

step "1. Are the app pods running?"
kubectl -n "$NS" get pods -l app=metrics-lab -o wide 2>/dev/null || bad "namespace $NS not found"

step "2. Does the app actually serve metrics?"
pod=$(kubectl -n "$NS" get pod -l app=metrics-lab -o name 2>/dev/null | head -1)
if [ -n "$pod" ]; then
  n=$(kubectl -n "$NS" exec "$pod" -- \
        sh -c 'command -v curl >/dev/null && curl -s localhost:8081/actuator/prometheus || wget -qO- localhost:8081/actuator/prometheus' 2>/dev/null \
      | grep -c '^hikaricp_\|^jvm_\|^tomcat_')
  if [ "${n:-0}" -gt 0 ]; then ok "$n jvm/hikari/tomcat metric lines on :8081/actuator/prometheus"
  else bad "endpoint returned no app metrics - check management.endpoints.web.exposure.include"; fi
else
  bad "no app pod found"
fi

step "3. Does the Service name the metrics port?"
kubectl -n "$NS" get svc metrics-lab -o jsonpath='{range .spec.ports[*]}  {.name} -> {.port}/{.targetPort}{"\n"}{end}' 2>/dev/null
echo "  (the ServiceMonitor endpoint must reference the port NAME, not the number)"

step "4. Do the ServiceMonitor selector and the Service labels match?"
echo "  ServiceMonitor selector:"
kubectl -n "$NS" get servicemonitor metrics-lab -o jsonpath='{.spec.selector.matchLabels}{"\n"}' 2>/dev/null | sed 's/^/    /'
echo "  Service labels:"
kubectl -n "$NS" get svc metrics-lab -o jsonpath='{.metadata.labels}{"\n"}' 2>/dev/null | sed 's/^/    /'
echo "  → these must overlap, and the selector matches the SERVICE, not the pod"

step "5. Is Prometheus configured to look at this ServiceMonitor at all?"
kubectl -n "$MON_NS" get prometheus -o jsonpath='{range .items[*]}  serviceMonitorSelector: {.spec.serviceMonitorSelector}{"\n"}  namespaceSelector: {.spec.serviceMonitorNamespaceSelector}{"\n"}{end}' 2>/dev/null
echo "  → an empty selector {} means 'everything'. A non-empty one must match the"
echo "    ServiceMonitor's labels (ours carries release=$RELEASE)."

step "6. What does Prometheus itself say?"
sts=prometheus-$RELEASE-kube-prometheus-prometheus
kubectl -n "$MON_NS" exec -c prometheus "statefulset/$sts" -- \
  wget -qO- 'http://localhost:9090/api/v1/targets?state=active' 2>/dev/null \
  | tr ',' '\n' | grep -E '"job":"metrics-lab"|"health":' | head -20 \
  || warn "could not query Prometheus - is the statefulset named $sts?"

step "7. Any series actually stored?"
for q in 'up{job="metrics-lab"}' 'jvm_threads_live_threads' 'hikaricp_connections_active' \
         'container_cpu_usage_seconds_total{namespace="lab"}' 'kube_pod_container_resource_limits{namespace="lab"}'; do
  r=$(kubectl -n "$MON_NS" exec -c prometheus "statefulset/$sts" -- \
        wget -qO- "http://localhost:9090/api/v1/query?query=$(printf '%s' "$q" | sed 's/ /%20/g; s/"/%22/g; s/{/%7B/g; s/}/%7D/g')" 2>/dev/null \
      | grep -o '"metric"' | wc -l | tr -d ' ')
  if [ "${r:-0}" -gt 0 ]; then ok "$q → $r series"; else bad "$q → nothing"; fi
done

echo
echo "Common conclusions:"
echo "  step 2 fails            → actuator not exposed, or wrong management port"
echo "  step 4 mismatch         → the classic one; selector matches Service labels"
echo "  step 6 target DOWN      → NetworkPolicy, or the container port is not declared"
echo "  only container_* absent → kubelet/cAdvisor scrape problem, not your app"

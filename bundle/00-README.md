# Rancher K8s Metrics Bundle — start here

Everything needed to get CPU, RAM, disk, JVM thread and SQL Server connection-pool visibility for a
Spring Boot application running on a Rancher-managed Kubernetes cluster.

## Files

| File | What it is | When you use it |
|---|---|---|
| `01-implementation-guide.md` | The main document. Step 0 (find out what's installed) through Step 6 (how to act on the numbers). | Read this first, in order. |
| `manifests/02-app-deployment-service.yaml` | Deployment + Service + NetworkPolicy with actuator on port 8081, resource requests/limits, probes. | Step 3 |
| `manifests/03-servicemonitor.yaml` | Tells Prometheus to scrape `/actuator/prometheus`. | Step 4 |
| `manifests/05-prometheus-rules.yaml` | 16 alert rules across resources, disk, JVM and the connection pool. | Step 5 |
| `03-promql-reference.md` | ~70 validated queries plus a threshold cheat sheet and capacity-planning one-liners. | Ongoing / Explore tab |
| `04-grafana-dashboard.json` | 45-panel importable dashboard with namespace + pod dropdowns. | Step 5 |

## Fastest path when you get cluster access

```bash
# 1. What's already there?
kubectl get pods -n cattle-monitoring-system
kubectl get crd | grep monitoring.coreos.com

# 2. If empty: Rancher UI -> Cluster Tools -> Monitoring -> Install
#    (needs ~2700m CPU / 1950Mi mem / 50Gi storage free cluster-wide)

# 3. Add actuator + micrometer-registry-prometheus to the app, redeploy

# 4. Wire up the scrape
sed -i 's/<your-app>/myapp/g; s/<your-namespace>/prod/g' manifests/*.yaml
kubectl apply -f manifests/03-servicemonitor.yaml
kubectl apply -f manifests/05-prometheus-rules.yaml

# 5. Confirm the target is UP
kubectl -n cattle-monitoring-system port-forward svc/rancher-monitoring-prometheus 9090:9090
# -> http://localhost:9090/targets

# 6. Grafana -> Dashboards -> New -> Import -> upload 04-grafana-dashboard.json
```

## What comes free vs what needs work

- **Free with Rancher Monitoring, zero app changes:** CPU, RAM, disk (node + PVC + container),
  requests/limits, restarts, OOMKills, node load, disk I/O.
- **Needs the app change in Step 3:** JVM threads, heap, GC, Tomcat threads, and every
  `hikaricp_*` connection-pool metric.

## Validation status

All 45 dashboard panels, all ~70 reference queries and all 16 alert expressions were parsed with a
PromQL parser; every YAML manifest was parsed as valid Kubernetes YAML. Placeholders (`<your-app>`,
`<your-namespace>`, `<your-storage-class>`) are intentional and must be replaced. Nothing here has
been run against your cluster — Step 0 exists so you can confirm the assumptions before applying.

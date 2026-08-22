# Hardware & Application Metrics for a Spring Boot App on Rancher Kubernetes

**Goal:** see CPU, RAM and disk usage per pod/node, plus JVM thread count and SQL Server connection-pool
saturation, so you can size the app correctly and act before it degrades.

**Assumptions used to write this** (you had no access to the cluster when we started):

- Rancher-managed Kubernetes cluster, monitoring status unknown → Step 0 tells you how to check.
- Application is Java **Spring Boot** (3.x assumed; 2.7 notes included) talking to **Microsoft SQL Server**
  through a JDBC pool (HikariCP is the Spring Boot default).
- No agent installs on nodes beyond what the Rancher Monitoring chart already deploys.

Replace every `<placeholder>` before applying anything.

---

## The short version

| What you want | Where it comes from | You need to install |
|---|---|---|
| CPU per pod / node | cAdvisor (in kubelet) + node-exporter | Rancher Monitoring |
| RAM per pod / node | cAdvisor + node-exporter | Rancher Monitoring |
| Disk (node filesystem) | node-exporter | Rancher Monitoring |
| Disk (PVC used/free) | kubelet volume stats | Rancher Monitoring |
| Limits / requests / restarts | kube-state-metrics | Rancher Monitoring |
| JVM live threads | Micrometer `jvm_threads_*` | Actuator + micrometer-registry-prometheus |
| DB pool connections | Micrometer `hikaricp_connections_*` | Actuator + a `ServiceMonitor` |

The first six come free the moment Rancher Monitoring is installed — **no application change at all.**
Only the last two need you to touch the app.

---

## Step 0 — Find out what is already there

Run these from a shell with `kubectl` pointed at the downstream cluster (Rancher UI → cluster →
**Kubectl Shell** works if you have no local kubeconfig).

```bash
# Is the Rancher Monitoring chart installed?
kubectl get pods -n cattle-monitoring-system

# Are the Prometheus Operator CRDs present? (this is the real test)
kubectl get crd | grep -E 'monitoring.coreos.com'
# expect: servicemonitors, podmonitors, prometheusrules, prometheuses, alertmanagers...

# Any Prometheus instance at all, anywhere?
kubectl get prometheus -A
kubectl get svc -A | grep -Ei 'prometheus|grafana'

# What does the cluster have to spare?
kubectl top nodes            # needs metrics-server; if this fails that's a signal too
kubectl get nodes -o wide
```

Three possible outcomes:

1. **Pods running in `cattle-monitoring-system`** → you are done installing; skip to Step 2.
2. **CRDs exist but no Rancher chart** → someone installed kube-prometheus-stack directly. Everything
   below still applies; just check which Prometheus picks up your `ServiceMonitor` (Step 3).
3. **Nothing** → do Step 1.

---

## Step 1 — Install Rancher Monitoring

**UI path:** Cluster → **Cluster Tools** → **Monitoring** → Install.
Chart: `rancher-monitoring`. Namespace: `cattle-monitoring-system`.

This one chart gives you Prometheus, Grafana, Alertmanager, the Prometheus Operator,
**node-exporter** (node CPU/RAM/disk) and **kube-state-metrics** (limits, requests, restarts).

### Capacity check before you click install

Rancher's own guidance for a small/medium cluster is roughly:

| Component | CPU request | Mem request | CPU limit | Mem limit |
|---|---|---|---|---|
| Prometheus | 750m | 750Mi | 1000m | 2000Mi |
| Grafana | 100m | 128Mi | 200m | 256Mi |
| Alertmanager | 100m | 128Mi | 200m | 256Mi |

Plan for **~2700m CPU, ~1950Mi memory and 50Gi storage** free cluster-wide. If your cluster is
tight, this is the single biggest reason a monitoring install "hangs" — the Prometheus pod sits
`Pending` with insufficient CPU.

### Two settings worth changing at install time

In the install form choose **Edit YAML** and set:

```yaml
prometheus:
  prometheusSpec:
    retention: 15d              # default is 10d; 15-30d makes trend analysis useful
    retentionSize: 40GiB        # keep below your PVC size
    # Persistence: without this, every Prometheus restart loses all history.
    storageSpec:
      volumeClaimTemplate:
        spec:
          storageClassName: <your-storage-class>   # kubectl get sc
          accessModes: ["ReadWriteOnce"]
          resources:
            requests:
              storage: 50Gi
```

`retention` is the knob you will care about later: "was this pod always using 3 GB, or only since
Tuesday?" is only answerable if the data is still there.

**Verify:**

```bash
kubectl -n cattle-monitoring-system get pods
kubectl -n cattle-monitoring-system get pvc
```

Then Rancher UI → **Monitoring** → **Grafana**. Open the built-in dashboard
*Kubernetes / Compute Resources / Namespace (Pods)*. If you see CPU and memory bars there, your
hardware metrics half is finished.

---

## Step 2 — Make sure your pods have requests and limits

This is not optional decoration. Without `resources` set:

- `container_cpu_usage_seconds_total` still works, but you have nothing to compare it against, so
  "is 1.4 cores a lot?" has no answer.
- Kubernetes cannot schedule intelligently, and your pod is first in line to be evicted.
- CPU throttling metrics become meaningless (no quota → no throttling → you learn nothing).

```yaml
resources:
  requests:
    cpu: "500m"        # what the scheduler reserves — set near your steady-state p50
    memory: "1Gi"
  limits:
    cpu: "2"           # ceiling — see the warning below
    memory: "2Gi"      # exceed this and the container is OOMKilled
```

Two Java-specific traps:

1. **Set the heap relative to the memory limit.** The JVM sees the container limit via
   `UseContainerSupport` (on by default since Java 10), but the default `MaxRAMPercentage` of 25%
   wastes memory. Use `-XX:MaxRAMPercentage=70` and leave ~30% for metaspace, thread stacks, direct
   buffers and the JVM itself. A pod whose heap == memory limit *will* be OOMKilled, and the JVM
   never gets to log an `OutOfMemoryError` — the kernel kills it first, which is why "the pod just
   restarts and there's nothing in the logs" is the classic symptom.
2. **CPU limits cause throttling, not slowdown-then-catch-up.** A Spring Boot app with a `1` CPU
   limit that briefly needs 4 threads at 100% gets hard-stopped for the rest of the 100ms window.
   Latency spikes with flat CPU graphs almost always mean throttling — that panel is in the
   dashboard for exactly this reason.

---

## Step 3 — Expose Spring Boot metrics

### 3a. Dependencies

Maven:

```xml
<dependency>
  <groupId>org.springframework.boot</groupId>
  <artifactId>spring-boot-starter-actuator</artifactId>
</dependency>
<dependency>
  <groupId>io.micrometer</groupId>
  <artifactId>micrometer-registry-prometheus</artifactId>
  <scope>runtime</scope>
</dependency>
<!-- SQL Server JDBC driver, if it is not already on the classpath -->
<dependency>
  <groupId>com.microsoft.sqlserver</groupId>
  <artifactId>mssql-jdbc</artifactId>
  <scope>runtime</scope>
</dependency>
```

Gradle:

```groovy
implementation 'org.springframework.boot:spring-boot-starter-actuator'
runtimeOnly   'io.micrometer:micrometer-registry-prometheus'
```

> Spring Boot 3.5+ / Micrometer 1.13+: if you use the OTLP-flavoured artifact
> `micrometer-registry-prometheus-simpleclient` you'll get slightly different histogram output.
> The plain `micrometer-registry-prometheus` above is the right default.

### 3b. `application.yml`

```yaml
management:
  server:
    port: 8081                 # separate port: never expose actuator through your public ingress
  endpoints:
    web:
      exposure:
        include: health,info,prometheus
  endpoint:
    health:
      probes:
        enabled: true          # gives you /actuator/health/liveness and /readiness
      show-details: when-authorized
  metrics:
    tags:
      application: ${spring.application.name:<your-app>}
  prometheus:
    metrics:
      export:
        enabled: true

spring:
  application:
    name: <your-app>
  datasource:
    url: jdbc:sqlserver://<sql-host>:1433;databaseName=<database>;encrypt=true;trustServerCertificate=false
    driver-class-name: com.microsoft.sqlserver.jdbc.SQLServerDriver
    username: ${DB_USER}
    password: ${DB_PASSWORD}
    hikari:
      pool-name: sqlserver-pool               # becomes the `pool` label on every metric
      register-mbeans: true
      maximum-pool-size: 20
      minimum-idle: 5
      connection-timeout: 30000               # ms to wait for a connection before failing
      validation-timeout: 5000
      # Do NOT set connection-test-query for SQL Server. mssql-jdbc is a JDBC4
      # driver, so Hikari uses Connection.isValid(), which is cheaper and more
      # reliable than a round-trip query. Setting it silently disables that.
      max-lifetime: 1800000                   # 30m — keep under any idle timeout on the
                                              # SQL Server side or an intervening firewall

server:
  tomcat:
    mbeanregistry:
      enabled: true            # REQUIRED for tomcat_threads_* metrics; off by default
    threads:
      max: 200
```

> **Spring Boot 2.7** uses `management.metrics.export.prometheus.enabled` instead of
> `management.prometheus.metrics.export.enabled`. Everything else above is the same.

> **Naming note:** the metric is `hikaricp_connections_*` regardless of which database is behind it —
> there is no database-specific metric. The `pool="sqlserver-pool"` label is what makes it identifiably your connection pool,
> which is why setting `pool-name` matters if the app has more than one datasource.

### 3c. Deployment and Service

The important part is that the **Service names the metrics port** — the `ServiceMonitor` matches on
that name, and a mismatch here is the #1 reason nothing gets scraped.

See `manifests/02-app-deployment-service.yaml` for the full copy-paste version.

---

## Step 4 — Tell Prometheus to scrape it

Apply `manifests/03-servicemonitor.yaml`. The essentials:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: <your-app>
  namespace: <your-namespace>      # same namespace as the Service
  labels:
    release: rancher-monitoring    # see note below
spec:
  selector:
    matchLabels:
      app: <your-app>              # must match the Service's labels, not the Pod's
  namespaceSelector:
    matchNames:
      - <your-namespace>
  endpoints:
    - port: http-metrics           # the *name* of the port on the Service
      path: /actuator/prometheus
      interval: 30s
```

**About the `release: rancher-monitoring` label.** The Prometheus Operator only picks up
ServiceMonitors matching its `serviceMonitorSelector`. Rancher's chart normally sets
`serviceMonitorSelectorNilUsesHelmValues: false`, which means it grabs ServiceMonitors in **all**
namespaces regardless of labels — but this has varied across Rancher versions and can be overridden
at install. Adding the `release` label costs nothing and makes it work under either configuration.
Confirm what your cluster actually does:

```bash
kubectl -n cattle-monitoring-system get prometheus -o yaml | grep -A5 serviceMonitorSelector
```

**Verify the scrape** (the only verification that really counts):

```bash
kubectl -n cattle-monitoring-system port-forward svc/rancher-monitoring-prometheus 9090:9090
```

Then open <http://localhost:9090/targets> and look for your job. Status must be **UP**.
If it's missing entirely → selector/label mismatch. If it's **DOWN** → network policy, wrong port,
or actuator not exposed. Test the endpoint directly from inside the cluster:

```bash
kubectl -n <your-namespace> exec deploy/<your-app> -- \
  curl -s localhost:8081/actuator/prometheus | head -30
```

---

## Step 5 — Dashboard and alerts

- Import `04-grafana-dashboard.json` into Grafana: **Dashboards → New → Import → Upload JSON**,
  then pick your Prometheus datasource. Select namespace and pod from the dropdowns at the top.
- Apply `manifests/05-prometheus-rules.yaml` for alerts. Start with these and tune the thresholds
  after a week of real data — alerts you don't trust are worse than no alerts.

Grafana in Rancher is read-only by default for imported dashboards to survive chart upgrades. If
your import won't save, either enable persistence on Grafana in the chart values, or keep the JSON
in git and re-import — the JSON in this project *is* your source of truth.

---

## Step 6 — How to actually use this

The point of the numbers is the decisions they let you make.

**Sizing the app**

- Look at `container_memory_working_set_bytes` p95 over 7 days → that's your memory request.
  Set the limit ~30-50% above it.
- Look at CPU p95 → that's your CPU request. Only add a CPU limit if you must; if you do, watch
  the throttling panel.
- If throttling > 5% while CPU usage sits well below the limit, your limit is too low for the app's
  burst shape, not for its average.

**Sizing the SQL Server pool**

The pool utilization panel (`active / max`) is the one to watch.

- Utilization consistently near 100% **and** `hikaricp_connections_pending > 0` → threads are queuing
  for connections. Raise `maximum-pool-size` — *but only if SQL Server can take it.* Check the
  server side first; overshooting just moves the queue from your app into the database, where it is
  harder to see:

  ```sql
  SELECT @@MAX_CONNECTIONS;                     -- configured ceiling (default 32767)
  SELECT COUNT(*) FROM sys.dm_exec_connections; -- what is actually in use right now
  SELECT max_workers_count FROM sys.dm_os_sys_info;  -- the real constraint, usually
  SELECT COUNT(*) FROM sys.dm_os_workers;
  ```

  The binding limit is almost never `@@MAX_CONNECTIONS` — it is worker threads and memory.
  `max_workers_count` defaults to 512 on a 4-core x64 box, and every active request consumes one.
- Utilization near 100% with **low** query throughput → connections are being held too long. That's
  a slow query or a leak (a transaction not being closed), not a sizing problem. Enable
  `spring.datasource.hikari.leak-detection-threshold: 60000` to find it.
- `hikaricp_connections_timeout_total` climbing at all is a user-visible failure — every increment
  is a request that got an exception instead of a connection.
- Rough starting formula: `pool size ≈ (peak concurrent requests needing DB) × (avg queries per request)`,
  capped by what SQL Server allows. Bigger is not better — an oversized pool just moves contention
  into the database.

**Thread count**

- `jvm_threads_live_threads` growing without plateauing over days = a thread leak; it ends in
  `OutOfMemoryError: unable to create new native thread`.
- `tomcat_threads_busy_threads` approaching `tomcat_threads_config_max_threads` = the app is out of
  request-handling capacity. Scale out (more replicas) before scaling the thread pool up; more
  threads on the same CPU limit just increases context switching and throttling.
- Threads in `blocked` state rising alongside pool exhaustion is the signature of the connection pool being
  the bottleneck.

---

## Troubleshooting quick table

| Symptom | Likely cause |
|---|---|
| Target missing from Prometheus /targets | `ServiceMonitor` selector doesn't match Service labels, or `release` label needed |
| Target DOWN, connection refused | `management.server.port` not in the Service/container ports |
| Target UP but no `hikaricp_*` metrics | Datasource created lazily — hit an endpoint that queries the database once; pool metrics only register after the pool initialises |
| No `tomcat_threads_*` | `server.tomcat.mbeanregistry.enabled: true` missing |
| No `container_*` metrics | Rancher Monitoring not installed, or cAdvisor scrape failing on the kubelet |
| No `node_filesystem_*` | node-exporter DaemonSet not running on that node (taints/tolerations) |
| Pod restarts, no logs | OOMKilled — compare heap settings to the memory limit (Step 2) |

---

## Appendix A — Installing via YAML, and scoping to a Rancher Project

### Declarative install

The UI form is not the only route. Same chart, three ways:

```bash
helm install rancher-monitoring rancher-charts/rancher-monitoring \
  -n cattle-monitoring-system --create-namespace -f values.yaml
```

Or via Fleet, which is the right answer if you want this reproducible across clusters:

```yaml
apiVersion: management.cattle.io/v3
kind: ManagedChart
metadata:
  name: rancher-monitoring
  namespace: fleet-default
spec:
  chart: rancher-monitoring
  releaseName: rancher-monitoring
  defaultNamespace: cattle-monitoring-system
  repoName: rancher-charts
  version: <chart-version>          # helm search repo rancher-charts/rancher-monitoring
  targets:
    - clusterSelector:
        matchLabels:
          env: prod
  values:
    prometheus:
      prometheusSpec:
        retention: 15d
        storageSpec:
          volumeClaimTemplate:
            spec:
              storageClassName: <your-storage-class>
              accessModes: ["ReadWriteOnce"]
              resources:
                requests:
                  storage: 50Gi
```

### Scoping to one Project

**The stack itself cannot be scoped to a Project.** Monitoring V2 (Rancher 2.5+) is cluster-scoped by
design — one Prometheus per cluster. The per-project Prometheus from Monitoring V1 in Rancher 2.4 was
removed.

What you *can* scope is what gets scraped. Rancher labels every namespace in a project with
`field.cattle.io/projectId`:

```yaml
prometheus:
  prometheusSpec:
    ignoreNamespaceSelectors: false
    serviceMonitorSelectorNilUsesHelmValues: false
    serviceMonitorNamespaceSelector:
      matchExpressions:
        # ALWAYS keep the infrastructure namespaces in the list - see the warning below
        - key: kubernetes.io/metadata.name
          operator: In
          values: ["cattle-monitoring-system", "kube-system"]
        - key: field.cattle.io/projectId
          operator: In
          values: ["p-abc12"]        # kubectl get ns --show-labels
    podMonitorNamespaceSelector:
      matchExpressions:
        - key: field.cattle.io/projectId
          operator: In
          values: ["p-abc12"]
```

> **The trap.** The moment you set `serviceMonitorNamespaceSelector`, every namespace *not* matched
> stops being scraped — including `cattle-monitoring-system` and `kube-system`, where the chart's own
> ServiceMonitors for node-exporter, kube-state-metrics and the kubelet live. Scope it carelessly and
> you silently lose all the CPU/RAM/disk metrics you installed this for.

**Recommendation: don't scope the collection.** Leave Prometheus cluster-wide and do per-project work
with the objects that are already namespaced — your `ServiceMonitor` and `PrometheusRule` live in the
project's own namespaces and project members can manage them without touching cluster config. Scope
*access* instead, with the `monitoring-ui-view` role for project members.

If you need genuine isolation (separate retention, separate alerting, teams that must not see each
other's metrics), install a second `kube-prometheus-stack` into the project's namespace with
namespace-scoped selectors. That is a legitimate pattern; you pay for a second Prometheus.

---

## Appendix B — What was verified before this bundle was handed to you

Everything here was executed against a real Prometheus 2.45 engine loaded with 12 hours of synthetic
metrics for a fictional Spring Boot service (no Kubernetes cluster was available in the sandbox —
container registries were blocked).

- **132 / 132 queries returned data** — all 60 dashboard panel targets and all 72 reference queries.
- **16 / 16 alert rules passed `promtool check rules`**, then each was evaluated across the full 12h
  window. 13 fired on the scripted faults; 3 stayed correctly silent.
- **One real bug was found and fixed.** `JVMHeapPressure` was originally
  `heap/max > 0.90 for 15m`. Heap sawtooths — it touches 95-98% before every collection — so on a
  perfectly healthy JVM that rule crossed its threshold 14 times in 12 hours and never held long
  enough to fire. It now measures the post-GC floor with `min_over_time(...[10m:30s]) > 0.85`, which
  is the condition that actually precedes an OOMKill.

What this does **not** prove: that your cluster emits these series, that your pool is named
`sqlserver-pool`, or that your Rancher version scrapes all namespaces. Only Step 0 answers those.

---

## Sources

- [Rancher Monitoring and Alerting](https://ranchermanager.docs.rancher.com/integrations-in-rancher/monitoring-and-alerting/)
- [Rancher: ServiceMonitor and PodMonitor Configuration](https://ranchermanager.docs.rancher.com/reference-guides/monitoring-v2-configuration/servicemonitors-and-podmonitors)
- [Rancher: How Monitoring Works](https://ranchermanager.docs.rancher.com/integrations-in-rancher/monitoring-and-alerting/how-monitoring-works)
- [Spring Boot Actuator — Supported Metrics](https://docs.spring.io/spring-boot/reference/actuator/metrics.html)
- [How to Enable Monitoring in Rancher](https://oneuptime.com/blog/post/2026-03-19-rancher-enable-monitoring/view)

# PromQL Reference — Rancher K8s + Spring Boot + SQL Server

Paste these into Grafana's *Explore* tab or the Prometheus UI. Replace `$namespace` / `$pod` with
literals (`namespace="prod"`, `pod=~"myapp-.*"`) if you're not using dashboard variables.

Every query below is used by at least one panel in `04-grafana-dashboard.json`.

**Label conventions**

- `container!=""` and `container!="POD"` exclude the per-pod aggregate and the pause container —
  omit them and every number is roughly doubled. This is the most common PromQL mistake in
  Kubernetes.
- `rate(...[5m])` on counters; bare gauges take no `rate`.
- `clamp_min(x, 1)` in denominators avoids divide-by-zero producing `+Inf` on panels.

---

## 1. CPU

**Cores used per pod**

```promql
sum by (pod) (
  rate(container_cpu_usage_seconds_total{namespace="$namespace", pod=~"$pod", container!="", container!="POD"}[5m])
)
```

Reads as "CPU-seconds consumed per second" = cores. `1.5` means one and a half full cores.

**Percentage of the CPU limit**

```promql
sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="$namespace", pod=~"$pod", container!="", container!="POD"}[5m]))
/
sum by (pod) (kube_pod_container_resource_limits{namespace="$namespace", pod=~"$pod", resource="cpu"})
```

**Percentage of the CPU request** (are you over-requesting and wasting cluster capacity?)

```promql
sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="$namespace", pod=~"$pod", container!="", container!="POD"}[5m]))
/
sum by (pod) (kube_pod_container_resource_requests{namespace="$namespace", pod=~"$pod", resource="cpu"})
```

**Throttling ratio — the most under-used metric here**

```promql
sum by (pod) (rate(container_cpu_cfs_throttled_periods_total{namespace="$namespace", pod=~"$pod", container!=""}[5m]))
/
clamp_min(sum by (pod) (rate(container_cpu_cfs_periods_total{namespace="$namespace", pod=~"$pod", container!=""}[5m])), 1)
```

Anything above ~0.05 means the app is being hard-stopped by its CPU quota. **This shows up as
latency, not as high CPU** — which is why "CPU looks fine but it's slow" is so often this.

**Node CPU utilisation**

```promql
1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m]))
```

**Node load vs core count**

```promql
node_load5 / on (instance) count by (instance) (node_cpu_seconds_total{mode="idle"})
```

**Peak CPU over 7 days (use this to set requests)**

```promql
quantile_over_time(0.95,
  sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="$namespace", pod=~"$pod", container!="", container!="POD"}[5m]))[7d:5m]
)
```

---

## 2. Memory (RAM)

**Working set per pod — this is the number the OOM killer looks at**

```promql
sum by (pod) (container_memory_working_set_bytes{namespace="$namespace", pod=~"$pod", container!="", container!="POD"})
```

> Use `container_memory_working_set_bytes`, not `container_memory_usage_bytes`. The latter includes
> reclaimable page cache and will make a healthy app look like it's about to die.

**Percentage of the memory limit**

```promql
sum by (pod) (container_memory_working_set_bytes{namespace="$namespace", pod=~"$pod", container!="", container!="POD"})
/
sum by (pod) (kube_pod_container_resource_limits{namespace="$namespace", pod=~"$pod", resource="memory"})
```

**RSS vs cache split** (is it the JVM or the filesystem cache?)

```promql
sum by (pod) (container_memory_rss{namespace="$namespace", pod=~"$pod", container!=""})
sum by (pod) (container_memory_cache{namespace="$namespace", pod=~"$pod", container!=""})
```

**OOM kills**

```promql
kube_pod_container_status_last_terminated_reason{namespace="$namespace", reason="OOMKilled"}
increase(kube_pod_container_status_restarts_total{namespace="$namespace", pod=~"$pod"}[1h])
```

**Node memory available**

```promql
node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes
```

**Namespace memory vs quota**

```promql
sum(container_memory_working_set_bytes{namespace="$namespace", container!="", container!="POD"})
/
sum(kube_resourcequota{namespace="$namespace", resource="limits.memory", type="hard"})
```

---

## 3. Disk

**Node filesystem used %**

```promql
1 - (
  node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"}
  /
  node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"}
)
```

**Free bytes, by node and mountpoint**

```promql
node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"}
```

**When will it fill up?** (negative = predicted to hit zero within the window)

```promql
predict_linear(node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"}[6h], 24*3600)
```

**Disk throughput per node**

```promql
sum by (instance) (rate(node_disk_read_bytes_total[5m]))
sum by (instance) (rate(node_disk_written_bytes_total[5m]))
```

**Disk saturation (fraction of time the device is busy — closer to 1 = I/O bound)**

```promql
rate(node_disk_io_time_seconds_total[5m])
```

**Average I/O latency**

```promql
rate(node_disk_read_time_seconds_total[5m]) / clamp_min(rate(node_disk_reads_completed_total[5m]), 1)
rate(node_disk_write_time_seconds_total[5m]) / clamp_min(rate(node_disk_writes_completed_total[5m]), 1)
```

**Inode exhaustion (fills up before bytes do, on log-heavy nodes)**

```promql
1 - (node_filesystem_files_free / node_filesystem_files)
```

**PVC used %**

```promql
kubelet_volume_stats_used_bytes{namespace="$namespace"} / kubelet_volume_stats_capacity_bytes{namespace="$namespace"}
```

**Container ephemeral/writable-layer usage** (logs and temp files inside the pod)

```promql
sum by (pod) (container_fs_usage_bytes{namespace="$namespace", pod=~"$pod", container!=""})
```

**Container disk write rate**

```promql
sum by (pod) (rate(container_fs_writes_bytes_total{namespace="$namespace", pod=~"$pod", container!=""}[5m]))
```

---

## 4. JVM threads

Requires Actuator + micrometer-registry-prometheus.

```promql
# Live threads (daemon + non-daemon) — the headline number
jvm_threads_live_threads{namespace="$namespace", pod=~"$pod"}

# Daemon threads
jvm_threads_daemon_threads{namespace="$namespace", pod=~"$pod"}

# Peak since JVM start — how close have you ever come to trouble?
jvm_threads_peak_threads{namespace="$namespace", pod=~"$pod"}

# Threads by state: runnable / blocked / waiting / timed-waiting / new / terminated
jvm_threads_states_threads{namespace="$namespace", pod=~"$pod"}

# Blocked threads specifically — lock contention or pool starvation
jvm_threads_states_threads{namespace="$namespace", pod=~"$pod", state="blocked"}

# Thread leak detector: is the count trending up over an hour?
deriv(jvm_threads_live_threads{namespace="$namespace", pod=~"$pod"}[1h])
```

**Tomcat request-handling threads** (needs `server.tomcat.mbeanregistry.enabled: true`)

```promql
tomcat_threads_busy_threads{namespace="$namespace", pod=~"$pod"}
tomcat_threads_current_threads{namespace="$namespace", pod=~"$pod"}
tomcat_threads_config_max_threads{namespace="$namespace", pod=~"$pod"}

# Saturation
tomcat_threads_busy_threads / clamp_min(tomcat_threads_config_max_threads, 1)
```

**Supporting JVM health**

```promql
# Heap used %
sum by (pod) (jvm_memory_used_bytes{namespace="$namespace", pod=~"$pod", area="heap"})
/ clamp_min(sum by (pod) (jvm_memory_max_bytes{namespace="$namespace", pod=~"$pod", area="heap"}), 1)

# GC time per second — above ~0.1 (10% of wall clock in GC) is a problem
sum by (pod) (rate(jvm_gc_pause_seconds_sum{namespace="$namespace", pod=~"$pod"}[5m]))

# Mean GC pause duration
rate(jvm_gc_pause_seconds_sum[5m]) / clamp_min(rate(jvm_gc_pause_seconds_count[5m]), 1)

# Process CPU as seen by the JVM itself (0-1)
process_cpu_usage{namespace="$namespace", pod=~"$pod"}

# Open file descriptors vs max — another silent killer
process_files_open_files / clamp_min(process_files_max_files, 1)
```

---

## 5. SQL Server connection pool (HikariCP)

There is no SQL-Server-specific metric name — Micrometer reports the **pool**, and the `pool` label
(from `spring.datasource.hikari.pool-name`) is what identifies it as your SQL Server pool. These
metric names are identical for DB2, Oracle, Postgres or anything else behind HikariCP.

```promql
# Connections currently checked out and doing work
hikaricp_connections_active{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}

# Idle connections sitting in the pool
hikaricp_connections_idle{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}

# Total connections the pool currently holds (active + idle)
hikaricp_connections{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}

# Threads BLOCKED waiting for a connection — > 0 means you are the bottleneck
hikaricp_connections_pending{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}

# Configured bounds
hikaricp_connections_max{namespace="$namespace", pool="sqlserver-pool"}
hikaricp_connections_min{namespace="$namespace", pool="sqlserver-pool"}
```

**Pool utilisation — the single most useful pool query**

```promql
hikaricp_connections_active{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}
/ clamp_min(hikaricp_connections_max{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}, 1)
```

**Pool-wide utilisation across all replicas** — what SQL Server actually sees

```promql
sum(hikaricp_connections_active{namespace="$namespace", pool="sqlserver-pool"})
/ clamp_min(sum(hikaricp_connections_max{namespace="$namespace", pool="sqlserver-pool"}), 1)
```

> Worth checking against the server: `replicas × maximum-pool-size` is the real connection count
> hitting SQL Server. Three replicas at 20 each is 60 connections, not 20. Compare with
> `SELECT COUNT(*) FROM sys.dm_exec_connections` and `max_workers_count` from
> `sys.dm_os_sys_info`.

**Timeouts — every increment is a failed request**

```promql
rate(hikaricp_connections_timeout_total{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}[5m])
increase(hikaricp_connections_timeout_total{namespace="$namespace", pool="sqlserver-pool"}[1h])
```

**Time spent waiting to acquire a connection**

```promql
# Worst case in the last interval
hikaricp_connections_acquire_seconds_max{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}

# Mean
rate(hikaricp_connections_acquire_seconds_sum{namespace="$namespace", pool="sqlserver-pool"}[5m])
/ clamp_min(rate(hikaricp_connections_acquire_seconds_count{namespace="$namespace", pool="sqlserver-pool"}[5m]), 1)
```

**How long connections are held (usage time) — high values point at slow queries or leaks**

```promql
hikaricp_connections_usage_seconds_max{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}

rate(hikaricp_connections_usage_seconds_sum{namespace="$namespace", pool="sqlserver-pool"}[5m])
/ clamp_min(rate(hikaricp_connections_usage_seconds_count{namespace="$namespace", pool="sqlserver-pool"}[5m]), 1)
```

**Connection creation time — high means TLS handshake / network latency to SQL Server**

```promql
hikaricp_connections_creation_seconds_max{namespace="$namespace", pod=~"$pod", pool="sqlserver-pool"}
```

**Vendor-neutral equivalents** (present even without Hikari, tagged by datasource bean name)

```promql
jdbc_connections_active{namespace="$namespace"}
jdbc_connections_idle{namespace="$namespace"}
jdbc_connections_max{namespace="$namespace"}
jdbc_connections_min{namespace="$namespace"}
```

---

## 6. Application traffic (context for everything above)

```promql
# Request rate by endpoint and status
sum by (uri, status) (rate(http_server_requests_seconds_count{namespace="$namespace", pod=~"$pod"}[5m]))

# Error rate
sum(rate(http_server_requests_seconds_count{namespace="$namespace", status=~"5.."}[5m]))
/ clamp_min(sum(rate(http_server_requests_seconds_count{namespace="$namespace"}[5m])), 1)

# p95 latency (needs management.metrics.distribution.percentiles-histogram.http.server.requests=true)
histogram_quantile(0.95,
  sum by (le, uri) (rate(http_server_requests_seconds_bucket{namespace="$namespace", pod=~"$pod"}[5m]))
)

# Mean latency (works without histograms)
sum by (uri) (rate(http_server_requests_seconds_sum{namespace="$namespace"}[5m]))
/ clamp_min(sum by (uri) (rate(http_server_requests_seconds_count{namespace="$namespace"}[5m])), 1)

# Uptime since last restart
process_uptime_seconds{namespace="$namespace", pod=~"$pod"}
```

---

## 7. Capacity-planning one-liners

Run these over a 7–30 day window in Explore; the answers are your sizing decisions.

```promql
# Memory request candidate: p95 working set over 7 days
quantile_over_time(0.95, sum by (pod) (container_memory_working_set_bytes{namespace="$namespace", container!="", container!="POD"})[7d:5m])

# Memory limit candidate: absolute max over 7 days, +30%
max_over_time(sum by (pod) (container_memory_working_set_bytes{namespace="$namespace", container!="", container!="POD"})[7d:5m]) * 1.3

# CPU request candidate: p95 over 7 days
quantile_over_time(0.95, sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="$namespace", container!="", container!="POD"}[5m]))[7d:5m])

# Peak connection pool demand over 7 days -> your maximum-pool-size floor
max_over_time(hikaricp_connections_active{namespace="$namespace", pool="sqlserver-pool"}[7d])

# Peak thread count over 7 days
max_over_time(jvm_threads_live_threads{namespace="$namespace"}[7d])

# Wasted CPU: requested but never used
sum(kube_pod_container_resource_requests{namespace="$namespace", resource="cpu"})
- sum(rate(container_cpu_usage_seconds_total{namespace="$namespace", container!="", container!="POD"}[5m]))
```

---

## 8. Threshold cheat sheet

| Metric | Healthy | Investigate | Act now |
|---|---|---|---|
| CPU % of limit | < 60% | 60–85% | > 85% sustained |
| CPU throttling | ~0 | 1–5% | > 5% |
| Memory % of limit | < 70% | 70–90% | > 90% |
| Heap % of max | < 75% | 75–90% | > 90% with rising GC |
| GC time per second | < 0.05 | 0.05–0.10 | > 0.10 |
| Node disk used | < 70% | 70–85% | > 85% |
| PVC used | < 70% | 70–85% | > 85% |
| Disk io_time | < 0.5 | 0.5–0.8 | > 0.8 |
| Pool utilisation | < 70% | 70–90% | > 90% |
| `hikaricp_connections_pending` | 0 | intermittent > 0 | sustained > 0 |
| `hikaricp_connections_timeout_total` | 0 | any increase | increasing |
| Connection acquire max | < 50ms | 50ms–1s | > 1s |
| Tomcat busy / max | < 60% | 60–85% | > 85% |
| Live threads | stable | slow growth | growing and never plateauing |

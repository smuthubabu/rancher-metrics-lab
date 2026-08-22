# Project context — Rancher K8s hardware & application metrics

Read this first. It is the handoff from a Claude (Cowork) session that designed and
validated the contents of this repo but had no access to a Kubernetes cluster.

## The actual goal

The operator needs visibility into a Spring Boot application running on a **Rancher-managed
Kubernetes cluster**, in order to size it properly and act before it degrades:

- **Required:** CPU, RAM, disk usage
- **Wanted:** JVM active thread count, JDBC connection-pool saturation

The target database is **Microsoft SQL Server**. (An earlier draft assumed DB2; the bundle
has been retargeted. HikariCP metric names are database-agnostic, so only the driver,
connection URL and server-side sizing guidance differ.)

## Current state

**Not yet applied to any real cluster.** The operator did not have access when this was built, and
still needs to run the Step 0 discovery commands in `bundle/01-implementation-guide.md`.

What exists:

| Path | What it is | Status |
|---|---|---|
| `bundle/` | The production deliverable for the real Rancher cluster | Validated, not yet applied |
| `lab/`, `app/`, `*.sh` | A local k3d lab reproducing the whole thing | **Never executed — no Docker in the authoring sandbox** |

## Validation already done — do not redo it

Against a real Prometheus 2.45 engine loaded with 12h of synthetic metrics:

- 132/132 queries returned data (60 dashboard targets, 72 reference queries)
- 16/16 alert rules passed `promtool check rules`; 13 fired on scripted faults, 3 correctly silent
- Shell scripts pass `shellcheck -S warning`; YAML parses; Java parses; `pom.xml` well-formed

**One real bug was found and fixed:** `JVMHeapPressure` was `heap/max > 0.90 for 15m`. Heap
sawtooths, so on a healthy JVM that crossed the threshold 14 times in 12h and never fired.
It now measures the post-GC floor via `min_over_time(...[10m:30s]) > 0.85`. Don't revert this.

## What has NOT been verified, and needs a real run

1. **The lab has never been executed.** No Docker daemon and blocked container registries in
   the authoring environment. Expect the first `./up.sh` to surface something — most likely
   image pull details, k3s version drift, or the Grafana service name.
2. **The Spring Boot app has never been compiled.** Maven Central was unreachable. The source
   is small and conventional but unproven. `docker build` is the first real test.
3. **Nothing about the operator's actual cluster** — Rancher version, whether monitoring is installed,
   node taints, RBAC, the real pool name.

## Working agreement

- **Ask before touching the real cluster.** Everything in `bundle/` is for a production system.
  The lab is disposable; the cluster is not.
- **Placeholders are deliberate.** `<your-app>`, `<your-namespace>`, `<sql-host>` etc. must be
  replaced, not guessed.
- **When you change an alert threshold, say why.** The thresholds are starting points to be
  retuned after a week of real data; a change should come with reasoning, not vibes.
- **Prefer verifying over asserting.** The heap bug was found by executing rules against data,
  not by reading them. If you can run it, run it.

## Suggested first moves

```bash
./preflight.sh          # what k8s tooling does this machine have?
```

The operator's machine may already have `kubectl` and "some k8s stuff" present — find out what
before creating anything. If a usable cluster already exists, `./up.sh --use-current-context`
installs into it instead of creating a k3d cluster.

Then:

```bash
./up.sh                 # cluster + monitoring + app + dashboard
./open.sh all           # port-forwards, prints URLs
./chaos.sh pool         # break it on purpose, watch the panels react
```

`scripts/troubleshoot.sh` walks the usual scrape-target failures in the order they actually
go wrong.

## Layout

```
bundle/                        for the real Rancher cluster
  00-README.md
  01-implementation-guide.md   Step 0 (discovery) → Step 6 (how to act on the numbers)
  03-promql-reference.md       ~70 validated queries + threshold cheat sheet
  04-grafana-dashboard.json    45 panels, importable
  manifests/                   Deployment/Service, ServiceMonitor, PrometheusRule

app/                           the lab's Spring Boot service (deliberately abusable)
  src/main/java/.../ChaosController.java   endpoints that cause each failure mode
lab/                           k3d config, monitoring values, k8s manifests, lab dashboard
preflight.sh up.sh down.sh open.sh chaos.sh
scripts/troubleshoot.sh
```

## Things worth knowing that cost time to learn

- The `ServiceMonitor` selector matches the **Service's** labels, not the pod's. This is the
  single most common reason a target never appears.
- The endpoint references the **port name**, not the number.
- `container_memory_working_set_bytes`, never `container_memory_usage_bytes` — the latter
  includes reclaimable page cache and makes healthy apps look near death.
- `container!=""` and `container!="POD"` on every cAdvisor query, or numbers roughly double.
- `tomcat_threads_*` requires `server.tomcat.mbeanregistry.enabled: true`. Off by default.
- Hikari pool metrics do not appear until the pool initialises — hit an endpoint that queries
  the database once.
- On k3s, kube-controller-manager/scheduler/proxy/etcd are not separate scrape targets; the
  lab values file disables those jobs so you don't stare at permanently-DOWN targets.

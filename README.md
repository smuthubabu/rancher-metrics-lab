# Rancher metrics — local lab + production bundle

Two things in one folder:

- **`bundle/`** — what you actually deploy to your Rancher cluster.
- **everything else** — a disposable local lab that reproduces it on your machine, so you can see
  the dashboard working and break things on purpose before touching production.

## Quick start

```bash
./preflight.sh      # what Kubernetes tooling do you already have?
./up.sh             # cluster + monitoring + app + dashboard  (~4 min cold)
./open.sh all       # port-forwards; prints the URLs
```

Then open <http://localhost:3000> (admin / admin) → Dashboards → **App Performance … (lab)**.

Break it on purpose:

```bash
./chaos.sh load       # background traffic, run in its own terminal
./chaos.sh pool       # exhaust the connection pool
./chaos.sh threads    # leak JVM threads
./chaos.sh cpu        # drive CPU throttling
./chaos.sh memory     # walk into the memory limit until OOMKilled
```

Tear down: `./down.sh` (deletes the whole k3d cluster).

## Requirements

| Need | Why | Install |
|---|---|---|
| Docker daemon | k3d runs k3s in containers | Docker Desktop, Rancher Desktop, or Docker Engine (Linux) |
| `k3d` | creates the cluster | `brew install k3d` (macOS/Linux) or see k3d.io |
| `helm` | installs the monitoring stack | `brew install helm` (macOS/Linux) or see helm.sh |
| `kubectl` | talks to the cluster | see kubernetes.io/docs/tasks/tools |

~6 GB free RAM for the container runtime is comfortable. If you already have a working
cluster, skip k3d entirely: `./up.sh --use-current-context`.

## What the lab actually builds

```
k3d cluster "metrics-lab"
├── monitoring/   kube-prometheus-stack
│                 Prometheus, Grafana, Alertmanager, node-exporter, kube-state-metrics
└── lab/          postgres            stands in for SQL Server
                  metrics-lab × 2     Spring Boot 3 + Actuator + HikariCP
                  ServiceMonitor      tells Prometheus to scrape /actuator/prometheus
                  PrometheusRule      the 16 alerts, with lab-length `for:` durations
```

Postgres rather than SQL Server on purpose: HikariCP emits identical metric names for any
database, and SQL Server's image is amd64-only — it runs under emulation on ARM machines
(including Apple Silicon), slowly and hungrily. Swap it in later if you want to exercise the
real driver; the pom has the dependency commented in.

## The exercises worth doing

Each one teaches something the numbers alone won't.

**1. Pool exhaustion — `./chaos.sh pool`**
Watch `active` pin to 10 while `pending` climbs. Note that CPU *falls* during this: threads
are parked waiting, not working. That combination — high pool utilisation, low CPU, rising
latency — is the signature of a database bottleneck, and it's why the pool panels exist.

**2. CPU throttling — `./chaos.sh cpu`**
Watch the throttling panel go to 30%+ while the CPU panel looks merely busy. This is the one
people miss: latency spikes with an unremarkable CPU graph.

**3. The silent OOM — `./chaos.sh memory`**
The pod disappears and restarts. Then check the logs: **no `OutOfMemoryError`**. The kernel
killed the process before the JVM could report anything. `kubectl describe pod` shows
`Last State: Terminated, Reason: OOMKilled` — that's the only evidence you get.

**4. Thread leak — `./chaos.sh threads`**
Live threads climb and never come back down. Compare the shape with the pool incident, where
they spike and recover. Shape distinguishes a leak from load.

## Going to production

`bundle/01-implementation-guide.md` is the real document. Start at **Step 0**, which tells you
how to find out what your Rancher cluster already has before changing anything.

The lab and the bundle differ deliberately:

| | Lab | Production bundle |
|---|---|---|
| Chart | kube-prometheus-stack | rancher-monitoring |
| Namespace | `monitoring` | `cattle-monitoring-system` |
| Retention | 6h | 15d + persistence |
| Alert `for:` | 1–5 min | 10–60 min |
| Pool size | 10 | 20 |
| Database | Postgres | SQL Server |

Everything else — metric names, queries, dashboard, alert logic — is identical, which is the
point of the lab.

## If something doesn't work

```bash
./scripts/troubleshoot.sh
```

It walks the usual scrape-target failures in the order they actually occur, and tells you what
each failure implies.

Honest warning: **the lab has never been executed** — it was authored in an environment with no
Docker and no container-registry access. The manifests, scripts and queries are all validated
(shellcheck, YAML parsing, PromQL executed against a real Prometheus), but the first `./up.sh`
is the first real run. If it trips, `CLAUDE.md` has the context a Claude Code session needs to
fix it quickly.

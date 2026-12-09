# quarkus3-jvm-perf

> **Quarkus / Spring performance benchmark harness.** Deploys a JVM runtime plus PostgreSQL to a cluster, drives HTTP load at it with [Hyperfoil](https://hyperfoil.io/), and records throughput and latency as JSON. Runs unchanged on a local **kind** cluster or on **OpenShift**.

---

## Table of Contents

1. [What this does](#what-this-does)
2. [Prerequisites](#prerequisites)
3. [Quick start](#quick-start)
4. [Running on kind](#running-on-kind)
5. [Running on OpenShift](#running-on-openshift)
6. [Parameter reference](#parameter-reference)
7. [Kruize resource recommendations](#kruize-resource-recommendations)
8. [Configuration (config.env)](#configuration-configenv)
9. [Container images](#container-images)
10. [Results](#results)
11. [Building images](#building-images)
12. [Running a single test directly](#running-a-single-test-directly)
13. [Known issues and gotchas](#known-issues-and-gotchas)
14. [Troubleshooting](#troubleshooting)

---

## What this does

`run-benchmark.sh` is the single entry point. For every combination of
*scenario × runtime × iteration* it will:

1. Ensure the cluster and namespace exist (creating the kind cluster if needed)
2. Deploy PostgreSQL and seed it with the benchmark schema
3. Deploy the application runtime with scenario-specific JVM options and resource limits
4. Resolve a reachable endpoint for the app and **verify it with `curl`** before testing
5. Register a [Kruize](#kruize-resource-recommendations) experiment, if Kruize is reachable
6. Run the selected tests and write results as JSON
7. Fetch and print Kruize resource recommendations, if enabled
8. Clean up, unless told not to

Step 4 matters: a failed smoke test aborts the run immediately rather than
spending twenty minutes producing unusable numbers. Steps 5 and 7 are optional
and entirely best-effort — see [Kruize resource recommendations](#kruize-resource-recommendations).

### Supported platforms

| `--platform` | Cluster | Endpoint | Image source |
|---|---|---|---|
| `kind` | Local kind cluster, created if absent | NodePort → host port, falling back to the node IP, then `kubectl port-forward` | Pulled from registry (or side-loaded with `--load-local-image`) |
| `openshift` | Existing cluster via `oc` | Route | Pulled from registry |
| `local` | Plain Docker containers, no cluster | `localhost:8080` | Local Docker daemon |

With no `--platform`, the script auto-detects: an existing kind cluster wins,
then an active `oc login`, then `local`.

### Available tests

| Test | Measures | Notes |
|---|---|---|
| `run-load-test` | Throughput, latency percentiles, error counts | JBang + Hyperfoil, driven from your machine |
| `measure-startup` | Pod creation → first successful HTTP response | Pod is restarted before each iteration past the first, so every iteration is a genuine cold start |
| `measure-memory` | Container RSS after stabilising | Needs a metrics API (`kubectl top`) in the cluster |

### Scenarios

| Scenario | JVM options | CPU req/limit | Memory req/limit |
|---|---|---|---|
| `ootb` | none (JVM defaults) | 500m / 500m | 512Mi / 512Mi |
| `tuned` | `-XX:MaxRAMPercentage=80 -XX:+UseG1GC` | 750m / 2000m | 768Mi / 1536Mi |

All of these come from [`config.env`](config.env) and are meant to be edited —
the `tuned` values are a natural place to drop Kruize recommendations.

---

## Prerequisites

Always required:

| Tool | Purpose |
|---|---|
| `bash` 4+ | The scripts use arrays and regex matching |
| `jq` | Result assembly and parsing |
| `curl` | Endpoint verification |
| [JBang](https://www.jbang.dev/) | Only for `run-load-test`; fetches Hyperfoil on first use |

Install JBang with:

```bash
curl -Ls https://sh.jbang.dev | bash -s - app setup
```

Per platform:

| Platform | Also needs |
|---|---|
| `kind` | `kind`, `kubectl`, `docker` |
| `openshift` | `oc`, logged in (`oc login …`) |
| `local` | `docker` |

`run-benchmark.sh` checks all of this up front and tells you exactly what is
missing rather than failing halfway through a deploy.

---

## Quick start

```bash
# kind — creates the cluster if it does not exist
./run-benchmark.sh --platform kind \
  --scenarios ootb --runtimes quarkus3-jvm --tests run-load-test --iterations 1

# OpenShift — after `oc login`
./run-benchmark.sh --platform openshift \
  --scenarios ootb --runtimes quarkus3-jvm --tests run-load-test --iterations 1
```

Preview what a run would do without touching anything:

```bash
./run-benchmark.sh --dry-run --scenarios ootb,tuned --runtimes quarkus3-jvm --iterations 3
```

---

## Running on kind

```bash
./run-benchmark.sh --platform kind \
  --scenarios ootb \
  --runtimes quarkus3-jvm \
  --tests run-load-test \
  --iterations 5 \
  --duration 180s \
  --no-cleanup
```

The cluster named by `--kind-cluster` (default `quarkus3-jvm-perf`) is created
automatically if missing, with NodePort `30080` mapped to host port `8090`.

### How the load generator reaches the app

Hyperfoil runs on your machine, so it needs a route into the cluster. Three are
tried in order, highest fidelity first:

1. **Host port mapping** published by the kind node container — no proxy in the path
2. **The kind node's Docker-bridge IP** (`172.x.x.x:<nodePort>`), routable directly on Linux/WSL
3. **`kubectl port-forward`** as a last resort

Option 3 funnels every connection through a single stream and **will cap measured
throughput**, so the script warns loudly when it falls back to it. If you see that
warning and want trustworthy numbers, recreate the cluster so the port gets mapped:

```bash
kind delete cluster --name quarkus3-jvm-perf
./run-benchmark.sh --platform kind ...   # recreates it with the right mapping
```

### NodePort conflicts

NodePorts are allocated cluster-wide. If `30080` is already taken by an unrelated
service, the script picks the next free port in `30081–30099` rather than
clobbering it, and reuses whatever port the app already holds on repeat runs.

### Testing an image you have not pushed

```bash
./build-all-images.sh quarkus3-jvm --no-push
./run-benchmark.sh --platform kind --load-local-image --runtimes quarkus3-jvm
```

`--load-local-image` side-loads via `kind load docker-image` and sets
`imagePullPolicy: Never`. Without it, kind pulls from the registry like OpenShift does.

---

## Running on OpenShift

```bash
oc login https://api.your-cluster.example.com:6443

./run-benchmark.sh --platform openshift \
  --scenarios ootb \
  --runtimes quarkus3-jvm \
  --tests run-load-test \
  --iterations 5 \
  --duration 180s \
  --no-cleanup
```

Differences from kind:

- The app is exposed through a **Route**, and the load test targets it on port 80.
  Throughput therefore includes the router hop and your network path to the cluster —
  do not compare these numbers directly against a kind run.
- A **ServiceMonitor** is created so Prometheus scrapes the app. This needs the
  `monitoring.coreos.com` CRD; on a cluster without it, that one object fails to
  apply while everything else still works.
- Images **must be pullable by the cluster**. The defaults are public on quay.io.
  A private image needs a pull secret in the namespace.
- The PostgreSQL image is SCLorg-based specifically so it tolerates the arbitrary
  UID assigned by the `restricted-v2` SCC. The official `postgres` image insists on
  uid 999 and will not start under that SCC.

The namespace (`--namespace`, default `quarkus-perf-benchmark`) is created if absent.

> **Cleaning up matters more here than on kind** — these resources sit on shared
> infrastructure. `--no-cleanup` leaves them running until you remove them:
> ```bash
> ./run-benchmark.sh --platform openshift --cleanup-only
> oc delete project quarkus-perf-benchmark    # if you also want the project gone
> ```

---

## Parameter reference

Run `./run-benchmark.sh --help` for the authoritative list.

### Target selection

| Flag | Default | Meaning |
|---|---|---|
| `--platform` | auto-detected | `kind`, `openshift`, or `local` |
| `--namespace NS` | `quarkus-perf-benchmark` | Target namespace |
| `--kind-cluster NAME` | `quarkus3-jvm-perf` | kind cluster name; created if absent |
| `--node-port PORT` | `30080` | NodePort on kind |
| `--kind-host-port PORT` | `8090` | Host port mapped to the NodePort |

### What to run

| Flag | Default | Meaning |
|---|---|---|
| `--scenarios LIST` | from `config.env` | `ootb`, `tuned` (comma-separated) |
| `--runtimes LIST` | from `config.env` | `quarkus3-jvm`, `quarkus3-virtual`, `quarkus3-spring-compat`, `spring3-jvm`, `spring4-jvm` |
| `--tests LIST` | from `config.env` | `measure-startup`, `measure-memory`, `run-load-test` |
| `--iterations N` | `1` | Repeats per combination |
| `--image IMAGE` | — | Override the image for every runtime |
| `--load-local-image` | off | kind only: side-load instead of pulling |

### Load profile

| Flag | Default | Meaning |
|---|---|---|
| `--duration DUR` / `--load-duration DUR` | `30s` | Main load phase. Accepts `90s`, `2m`, `1m30s`, `1h` |
| `--warmup DUR` | `30s` | Warmup phase |
| `--connections N` | `200` | Concurrent HTTP connections |
| `--threads N` | `2` | Hyperfoil threads |

A cooldown of 30s always sits between warmup and the measured phase.

### Lifecycle

| Flag | Meaning |
|---|---|
| `--no-cleanup` | Leave everything running afterwards |
| `--keep-postgres` | Remove the app but keep the database |
| `--cleanup-only` | Delete benchmark resources and exit |
| `--skip-deploy` | Assume the app is already deployed |
| `--skip-verify` | Skip the post-deploy `curl` smoke test |
| `--results-dir DIR` | Where results are written (default `./results`) |
| `--dry-run` | Print the plan, change nothing |
| `--help`, `-h` | Show the full option list |

### Kruize

| Flag | Default | Meaning |
|---|---|---|
| `--kruize-url URL` | discovered from the Route | Target a Kruize instance directly |
| `--kruize-experiment N` | `monitor_<runtime>_<scenario>` | Experiment name |
| `--no-kruize` | off | Skip the Kruize integration entirely |

---

## Kruize resource recommendations

If a [Kruize](https://github.com/kruize/autotune) install is reachable, each
benchmarked deployment is registered as a monitoring experiment before the load
starts, and resource recommendations are fetched once it finishes.

**This is entirely optional.** Every failure downgrades to a warning and the
benchmark carries on — a missing or broken Kruize never fails a run.

### Detection

Probed on **both kind and OpenShift**, in order. All four must succeed:

1. The `openshift-tuning` namespace exists
2. At least one running pod whose name starts with `kruize`
3. A `kruize` Route resolves in that namespace
4. `GET <route>/listExperiments` returns HTTP 200

On a cluster without Kruize — the normal kind case — step 1 fails and the run
logs `Namespace 'openshift-tuning' not found - skipping Kruize integration`.

Step 3 needs the OpenShift `Route` kind, which does not exist on plain
Kubernetes. Use `--kruize-url` to point at a Kruize instance directly:

```bash
./run-benchmark.sh --platform kind --kruize-url http://localhost:8080 ...
```

### The experiment

One experiment per runtime/scenario pair, named `monitor_<runtime>_<scenario>`
with non-alphanumeric characters replaced by `_`:

| Runtime | Scenario | Experiment name |
|---|---|---|
| `quarkus3-jvm` | `ootb` | `monitor_quarkus3_jvm_ootb` |
| `quarkus3-jvm` | `tuned` | `monitor_quarkus3_jvm_tuned` |
| `spring4-jvm` | `ootb` | `monitor_spring4_jvm_ootb` |

`measurement_duration` is derived from `--duration`, rounded up to whole
minutes with a floor of one:

| `--duration` | `measurement_duration` |
|---|---|
| `30s` | `1min` |
| `180s` | `3min` |
| `1m30s` | `2min` |
| `1h` | `60min` |

An experiment that already exists is reused rather than treated as an error,
so re-running the same benchmark is safe.

These fields can be overridden from the environment or `config.env`:
`KRUIZE_CLUSTER_NAME`, `KRUIZE_DATASOURCE`, `KRUIZE_PERFORMANCE_PROFILE`,
`KRUIZE_METADATA_PROFILE`, `KRUIZE_THRESHOLD`, `KRUIZE_NAMESPACE`,
`KRUIZE_ROUTE_NAME`.

### Output

After the tests finish the harness calls `POST /generateRecommendations`, then
`GET /listRecommendations`. The full JSON is printed to the console and saved
alongside the iteration results:

```
results/session-<timestamp>/<runtime>/<scenario>/kruize-recommendations.json
```

It also prints current-versus-recommended resources, with CPU normalised to
millicores and memory to MiB:

```
  CONFIGURATION              CPU REQUEST  CPU LIMIT  MEM REQUEST  MEM LIMIT
  current (deployed)         500m         500m       512Mi        512Mi
  short_term / cost          6m           6m         543Mi        543Mi
  short_term / performance   5690m        5690m      543Mi        543Mi
  medium_term / cost         5m           5m         543Mi        543Mi
  medium_term / performance  2240m        2240m      543Mi        543Mi
```

`current (deployed)` is what the pod actually ran with; each remaining row is
one of Kruize's recommendation terms (`short_term`, `medium_term`,
`long_term`) crossed with its engines (`cost`, `performance`). Terms only
appear once Kruize has enough history for them.

> **Treat short runs with suspicion.** Kruize recommends from Prometheus
> history, not from this benchmark's output. A few minutes of data — especially
> spanning pod restarts — produces wildly divergent numbers like the 6m versus
> 5690m above. For recommendations worth acting on, run a long, stable
> workload (`--duration 180s --iterations 5` or more) against a pod that is not
> restarting, and check `pods observed` in the output.

If no recommendation data exists yet, the harness says so and prints Kruize's
own notification messages rather than failing.

---

## Configuration (config.env)

Flags override [`config.env`](config.env), which holds the defaults.

```bash
export REGISTRY="quay.io"
export REGISTRY_USER="joseph_cho_n"
export IMAGE_TAG="v1.0"

export SCENARIOS="ootb,tuned"
export RUNTIMES="quarkus3-jvm,spring4-jvm"
export TESTS="measure-startup,measure-memory,run-load-test"
export ITERATIONS="1"

export LOAD_TEST_DURATION="30s"
export LOAD_TEST_WARMUP="30s"
export LOAD_TEST_CONNECTIONS="200"

export JAVA_OPTS_OOTB=" "
export JAVA_OPTS_TUNED="-XX:MaxRAMPercentage=80 -XX:+UseG1GC "

export CPU_LIMIT_OOTB="500m"
export MEMORY_LIMIT_OOTB="512Mi"
export CPU_LIMIT_TUNED="2000m"
export MEMORY_LIMIT_TUNED="1536Mi"
```

---

## Container images

Both platforms pull the same images from the registry, so kind and OpenShift
exercise identical artifacts.

| Component | Image |
|---|---|
| Application | `quay.io/<user>/spring-quarkus-perf-<runtime>:<tag>` |
| PostgreSQL | `quay.io/<user>/quarkus-postgres:<POSTGRES_IMAGE_TAG>` |

Every run logs where each image came from:

```
Application image: quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0
  pulling from registry: quay.io
```

### Database seeding

The PostgreSQL image is SCLorg-based and **does not seed itself**. It also does
not run plain SQL: `run-postgresql` sources only `*.sh` from
`/opt/app-root/src/postgresql-start/`, so a `.sql` file mounted there is
**silently ignored** and the database comes up empty.

The harness therefore ships a ConfigMap with two keys:

- `create-postgres-data.sql` — the schema and seed data
- [`manifests/postgres-seed.sh`](manifests/postgres-seed.sh) — a wrapper that feeds the SQL to `psql`

A successful run logs:

```
[postgres-seed] seeding database 'fruits' from create-postgres-data.sql
[postgres-seed] seed complete: 10 rows in fruits
```

---

## Results

One JSON file per iteration, plus a Kruize file per combination when that
integration is active:

```
results/session-<YYYYmmdd-HHMMSS>/<runtime>/<scenario>/iteration-<N>.json
results/session-<YYYYmmdd-HHMMSS>/<runtime>/<scenario>/kruize-recommendations.json
```

```json
{
  "metadata": {
    "runtime": "quarkus3-jvm", "scenario": "ootb", "iteration": 1,
    "platform": "openshift", "namespace": "quarkus-perf-benchmark",
    "image": "quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0",
    "endpoint": "http://quarkus3-jvm-ootb-....apps.example.com",
    "java_version": "21", "quarkus_version": "3.34.3",
    "java_opts": " ", "cpu_limit": "500m", "memory_limit": "512Mi",
    "timestamp": "2026-12-09T16:05:10Z"
  },
  "tests": {
    "load_test": {
      "requests_total": 1631,
      "requests_per_sec": 50.53,
      "latency_mean_ms": 3850.0,
      "latency_p50_ms": 3620.0,
      "latency_p90_ms": 5800.0,
      "latency_p99_ms": 7620.0,
      "errors": 0,
      "timeouts": 0,
      "blocked_ms": 0.0,
      "success_2xx": 1631
    }
  }
}
```

Each run also prints a summary table. Useful one-liners:

```bash
# Throughput for every completed iteration
# (the select skips iterations that were interrupted before the load test ran)
jq -r 'select(.tests.load_test) |
       [.metadata.platform, .metadata.runtime, .metadata.scenario,
        (.tests.load_test.requests_per_sec|tostring)] | @tsv' \
  results/session-*/*/*/iteration-*.json

# Mean throughput for one session
jq -s 'map(select(.tests.load_test) | .tests.load_test.requests_per_sec) | add/length' \
  results/session-<timestamp>/*/*/iteration-*.json
```

`blocked_ms` is worth watching: a non-zero value means Hyperfoil ran out of
connections and **the load generator, not the application, was the bottleneck**.
Raise `--connections` if you see it.

Further analysis helpers live in [`scripts/results-tools/`](scripts/results-tools/).

---

## Building images

```bash
./build-all-images.sh                       # every runtime
./build-all-images.sh quarkus3-jvm          # one runtime
./build-all-images.sh quarkus3-jvm --no-push
```

The build clones the upstream
[spring-quarkus-perf-comparison](https://github.com/quarkusio/spring-quarkus-perf-comparison)
repository, adds Prometheus Micrometer dependencies and configuration, builds
the JARs with Maven, and produces container images.

`--no-push` builds without prompting to push. Pushing is **not** needed for kind
(use `--load-local-image`); it is only needed when a remote cluster must pull the
image itself.

The PostgreSQL image is built separately:

```bash
docker build -f Dockerfile.postgres-fruits -t quay.io/<user>/quarkus-postgres:openshift .
```

---

## Running a single test directly

The test scripts under `scripts/` are callable on their own. They take the
endpoint from `BENCH_TARGET_*`, falling back to an OpenShift Route lookup:

```bash
# <runtime> <scenario> <result-file> [load-duration]
BENCH_TARGET_HOST=127.0.0.1 BENCH_TARGET_PORT=8090 \
BENCH_NAMESPACE=quarkus-perf-benchmark KUBE_CLI=kubectl \
  ./scripts/run-load-test.sh quarkus3-jvm ootb /tmp/result.json 60s
```

The result file must already contain a `{"tests": {}}` object — the scripts merge
into it rather than creating it.

---

## Known issues and gotchas

### The database is PostgreSQL 13, the application wants 14+

`quarkus-postgres` is SCLorg `postgresql-13` and reports `13.7.0`, but the
application's persistence unit declares a minimum of `14.0.0`. Hibernate's
version check is **fatal**: without intervention the container exits 1 and
CrashLoopBackOffs with only an easily-missed message in the log.

Both app manifests therefore set:

```yaml
- name: QUARKUS_HIBERNATE_ORM_DATABASE_VERSION_CHECK_ENABLED
  value: "false"
```

This is a **workaround, not a fix**. The benchmark's read path is verified to work
against 13.7, but the proper resolution is republishing the database image on
PostgreSQL 14+, after which that variable should be removed from
`manifests/app-template.yaml` and `manifests/app-template-kind.yaml`.

### There is no `:latest` tag

Neither image repository publishes `:latest`, so `podman pull quay.io/<user>/quarkus-postgres`
fails. Use the real tags — `:openshift` for the database, `:v1.0` for the app — or
set `POSTGRES_IMAGE_TAG` / `IMAGE_TAG`.

### Health probes are deliberately slack

The `ootb` scenario drives 200 connections against a 500m CPU limit, which pushes
latency into the seconds. Stock 3s/3-failure probes cannot get a reply under that
load, so the kubelet would SIGTERM **the process being measured** mid-run and drop
it from the Service endpoints. The probes tolerate roughly five minutes of
unresponsiveness — longer than any single load phase — while still recycling a
genuinely hung JVM. Tighten them only if you also reduce the load.

### Short runs understate throughput

The JVM is still warming up at 30 seconds. The same workload measured 35 req/s at
30s and 87 req/s at 180s. Use `--duration 180s` for numbers you intend to compare
or publish, and keep the duration identical across everything being compared.

### The kubecontext is global

`oc login` repoints the context your `kubectl` uses. `run-benchmark.sh` selects
the kind context explicitly before deploying or cleaning up, and `--cleanup-only`
refuses to run if it cannot — so a kind-targeted run cannot delete resources from
an unrelated cluster. Your own ad-hoc `kubectl` commands have no such protection;
pass `--context kind-<cluster>` when poking at kind by hand.

### Kruize is read from whichever cluster you are benchmarking

Detection uses the same CLI and context as the run, so a `--platform kind` run
looks for Kruize *in the kind cluster*, not in the OpenShift one you may also be
logged into. That keeps the experiment's `namespace` and deployment references
consistent with the workload actually being measured.

---

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `Preflight failed` | A required tool is missing; the message names it. JBang is only needed for `run-load-test`. |
| `Not logged in to OpenShift` | Run `oc login`. |
| Falls back to `kubectl port-forward` | The NodePort is not published on the host. Throughput will be capped — recreate the kind cluster. |
| `/fruits returned HTTP 000` | The app is not reachable. Check `kubectl get pods -n <ns>` and the pod logs. |
| `/fruits` returns `200` but no data | The database was not seeded. Check for `[postgres-seed]` lines in the postgres log. |
| App pod CrashLoopBackOff, exit code 1 | Usually the PostgreSQL version check — see [Known issues](#known-issues-and-gotchas). Confirm with `kubectl logs`. |
| Load test reports 0 req/s | Hyperfoil produced no parseable phase. Inspect the raw log — its path is printed at the end of the run. |
| High `errors`/`timeouts`, non-zero `blocked_ms` | The load generator ran out of connections, or the app is saturated. Raise `--connections` or lower the load. |
| Image pull failures on OpenShift | The image must be pullable by the cluster. Public on quay.io by default; a private image needs a pull secret. |
| `Namespace 'openshift-tuning' not found` | Kruize is not installed on this cluster. Expected on kind; the benchmark continues without it. |
| `No 'kruize' Route in 'openshift-tuning'` | Kruize is installed but not exposed, or this is plain Kubernetes where `Route` does not exist. Use `--kruize-url`. |
| `No recommendation data available yet` | Kruize lacks enough Prometheus history. Run a longer benchmark, then re-run `generateRecommendations`. |
| Kruize recommendations look absurd | Usually too little history, or pod restarts inside the window. See [Kruize output](#output). |

Inspect a running deployment (left behind by `--no-cleanup`):

```bash
kubectl get pods -n quarkus-perf-benchmark                 # kind
oc get pods -n quarkus-perf-benchmark                      # OpenShift
kubectl logs -f deployment/quarkus3-jvm-ootb -n quarkus-perf-benchmark
curl http://<endpoint>/q/metrics                           # Quarkus
curl http://<endpoint>/actuator/prometheus                 # Spring
```

---

## Layout

```
quarkus3-jvm-perf/
├── run-benchmark.sh            # main entry point
├── build-all-images.sh         # builds the application images
├── config.env                  # defaults for every setting
├── create-postgres-data.sql    # benchmark schema and seed data
├── Dockerfile.quarkus3-jvm     # application image
├── Dockerfile.postgres-fruits  # database image
├── manifests/
│   ├── app-template.yaml       # OpenShift: Service + Route + Deployment + ServiceMonitor
│   ├── app-template-kind.yaml  # kind: NodePort Service + Deployment
│   ├── postgresql.yaml         # PostgreSQL, both platforms
│   ├── postgres-seed.sh        # loads the schema into the SCLorg image
│   └── fixed-load-hf.yml       # Hyperfoil benchmark definition
├── scripts/
│   ├── run-load-test.sh
│   ├── measure-startup.sh
│   ├── measure-memory.sh
│   ├── deploy-app.sh
│   ├── common-utils.sh
│   └── results-tools/          # aggregation and reporting
└── results/                    # generated, one directory per session
```

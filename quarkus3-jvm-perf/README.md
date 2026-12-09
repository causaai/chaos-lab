# Spring-Quarkus-Perf-Comparison Benchmark

Benchmark tooling for comparing JVM runtimes (Quarkus 3, Spring Boot) under a
fixed HTTP load, with a PostgreSQL backend. Runs on **Kind / vanilla
Kubernetes** and on **OpenShift**.

> For repository structure and file organisation, see [STRUCTURE.md](STRUCTURE.md).
> For long-running multi-phase load sessions, see [VARIABLE_LOAD_SESSION_GUIDE.md](VARIABLE_LOAD_SESSION_GUIDE.md).

Throughout this document, values you must supply are written as `<like-this>`.

---

## Quick start

The minimum to get running on each platform. Prerequisites are in
[section 2](#2-prerequisites); verification, endpoint discovery and cleanup are
in [Kind](#3-kind) and [OpenShift](#4-openshift).

You do **not** need to edit `config.env` for any of the commands below — they
pass `--image` explicitly.

### How to deploy the application

**Kind**

```bash
# 1. Pick a cluster and a namespace
kind create cluster --name <kind-cluster>          # skip if you already have one
export KUBECTL="kubectl --context kind-<kind-cluster>"
export NS=quarkus-perf-benchmark

# 2. Side-load the images - Kind nodes cannot pull from your local Docker daemon
docker pull quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0
docker pull quay.io/joseph_cho_n/quarkus-postgres:openshift
kind load docker-image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0 --name <kind-cluster>
kind load docker-image quay.io/joseph_cho_n/quarkus-postgres:openshift --name <kind-cluster>

# 3. Deploy PostgreSQL + the application
KUBECTL="$KUBECTL" PLATFORM=kind ./scripts/deploy-app.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0 \
  --image-pull-policy IfNotPresent
```

**OpenShift**

```bash
# 1. Log in and pick a project
oc login --token=<token> --server=<api-url>
export NS=quarkus-perf-benchmark

# 2. Deploy PostgreSQL + the application
#    The cluster pulls the images itself - nothing to side-load, and both
#    images are public, so no pull secret is needed.
./scripts/deploy-app.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0
```

In both cases `deploy-app.sh` creates the namespace if needed, deploys
PostgreSQL and waits for it, then deploys the application and waits for the
rollout. It exits non-zero if either rollout fails. On OpenShift it also
creates the Route and the ServiceMonitor; on Kind it skips both and says why.

Confirm the pods are up:

```bash
$KUBECTL -n "$NS" get pods      # Kind
oc -n "$NS" get pods            # OpenShift
```

```
NAME                                 READY   STATUS    RESTARTS   AGE
postgresql-79bf5f5449-m2w7g          1/1     Running   0          2m
quarkus3-jvm-ootb-6cbb9fd555-4xkq9   1/1     Running   0          1m
```

### How to run the load

Requires `jbang` (`curl -Ls https://sh.jbang.dev | bash -s - app setup`).
Use the **same workload settings on both platforms** so the runs are
comparable.

**Kind** — the script opens and tears down the port-forward itself, so you do
not need a second terminal:

```bash
KUBECTL="$KUBECTL" PLATFORM=kind ./scripts/run-load-test.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --port-forward --local-port 18080 \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

**OpenShift** — the Route is discovered automatically:

```bash
./scripts/run-load-test.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

Both print a parsed summary and exit non-zero if the target is unreachable or
Hyperfoil records no requests:

```
[INFO]   Total Requests:   6355
[INFO]   Throughput:       209.67 req/s
[INFO]   Latency (p50):    204.47ms
[INFO]   Errors:           0
[INFO]   Success (2xx):    6355
```

Add `--result-file <file.json>` to merge the numbers into an existing JSON
file. Full option list, target-selection rules and exit codes are in
[section 5](#5-run-load-testsh-reference).

> Already running your own port-forward in another terminal? Skip
> `--port-forward` and pass the URL instead: `--url http://127.0.0.1:8080`.

---

## 1. Platform compatibility

### Verdict

**The shared manifests work unchanged on both platforms.** Everything required
to run the application — Service, Deployment, PostgreSQL — uses upstream
Kubernetes API groups only. The only platform-specific resources are the
OpenShift Route and the Prometheus Operator ServiceMonitor, and both have been
moved out of the shared manifests into `manifests/openshift/`.

| Resource | File | Kind / vanilla K8s | OpenShift |
|---|---|---|---|
| `Service` (`v1`) | `manifests/app-template.yaml` | works unchanged | works unchanged |
| `Deployment` (`apps/v1`) | `manifests/app-template.yaml` | works unchanged | works unchanged |
| PostgreSQL `Deployment` + `Service` | `manifests/postgresql.yaml` | works unchanged | works unchanged |
| `Route` (`route.openshift.io/v1`) | `manifests/openshift/route-template.yaml` | **not applicable** | applied automatically |
| `ServiceMonitor` (`monitoring.coreos.com/v1`) | `manifests/openshift/servicemonitor-template.yaml` | **not applicable** (CRD absent) | applied automatically |

### What differs, and why

| Concern | Kind / vanilla Kubernetes | OpenShift | Why |
|---|---|---|---|
| **External access** | `kubectl port-forward` | `Route` | `route.openshift.io/v1` does not exist on Kind. Applying the Route there fails with `no matches for kind "Route"`. Kind has no ingress controller by default. |
| **Metrics scraping** | `prometheus.io/*` pod annotations (already on the Deployment) | `ServiceMonitor` | The `monitoring.coreos.com` CRD ships with OpenShift monitoring but is absent from a default Kind cluster. |
| **Image pull policy** | `IfNotPresent` | `Always` | Kind images are side-loaded into the node with `kind load docker-image` and are not in any registry the kubelet can reach, so `Always` would fail with `ErrImagePull`. `deploy-app.sh` picks the right default per platform; override with `--image-pull-policy`. |
| **Namespace creation** | `kubectl create namespace` | `oc new-project` | OpenShift projects are created through the project API. Handled automatically. |

### Pod security

The Deployments carry an explicit security context that satisfies the
`restricted` Pod Security Standard, which is what OpenShift's default
`restricted-v2` SCC enforces:

```yaml
securityContext:              # pod
  runAsNonRoot: true
  seccompProfile: { type: RuntimeDefault }
securityContext:              # container
  allowPrivilegeEscalation: false
  capabilities: { drop: [ALL] }
```

`runAsUser` is deliberately **not** set. OpenShift injects an arbitrary UID
from the project's range; on Kind the image's own numeric `USER` applies
(`185` for the application, `26` for PostgreSQL). Both images keep the
directories they write to (`/deployments`, `/deployments/data`, `/tmp`,
`/var/lib/pgsql`) group-`0` writable, so any UID works.

Verified on a fresh OpenShift project with no SCC grants of any kind:

```
app  SCC=restricted-v2  uid=1000830000
pg   SCC=restricted-v2  uid=1000830000
$ oc exec deploy/quarkus3-jvm-ootb -- id
uid=1000830000(1000830000) gid=0(root) groups=0(root),1000830000
```

**No privileged containers, no `anyuid`, and no custom SCC are required.**

---

## 2. Prerequisites

| Tool | Needed for | Notes |
|---|---|---|
| `kubectl` | Kind / vanilla Kubernetes | |
| `oc` | OpenShift | Also works as a `kubectl` replacement |
| `kind` | Kind only | |
| `docker` or `podman` | Pulling and side-loading images | |
| `jbang` | Load testing | Runs Hyperfoil. Install: `curl -Ls https://sh.jbang.dev \| bash -s - app setup` |
| `jq` | Writing load-test results to a JSON file | Only needed with `--result-file` |
| `curl` | Load-test target pre-flight check | Optional; the check is skipped if absent |

Container images (both public on quay.io):

- Application: `quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0`
- Database: `quay.io/joseph_cho_n/quarkus-postgres:openshift`

There are no application sources or Dockerfiles in this directory — it deploys
pre-built images. The image build tooling is not currently checked out here;
it exists in git history at `spring-quarkus-perf-comparison/image-build/`:

```bash
git show HEAD:spring-quarkus-perf-comparison/image-build/README.md
git show HEAD:spring-quarkus-perf-comparison/image-build/dockerfiles/apps/Dockerfile.quarkus3-jvm
```

### Is `config.env` required?

It depends on which script you run:

| Script | `config.env` | Behaviour without it |
|---|---|---|
| `run-benchmark.sh` | **required** | Exits 1: `ERROR: config.env not found` |
| `scripts/measure-startup.sh`, `scripts/measure-memory.sh` | **required** | Exits 1 |
| `scripts/deploy-app.sh` | optional **if** you pass `--image` | Without both, exits 1: `Could not determine image for runtime` |
| `scripts/run-load-test.sh` | optional | Warns once, then uses built-in defaults identical to the shipped values |

So the copy-pasteable Kind and OpenShift walkthroughs below work with
`config.env` untouched, because they all pass `--image` explicitly.

**One caveat if you do rely on it:** as shipped, `REGISTRY_USER` is the
placeholder `your-username`, so `get_image_name` resolves to the non-existent
`quay.io/your-username/spring-quarkus-perf-<runtime>:v1.0`. Before using
`run-benchmark.sh`, or `deploy-app.sh` without `--image`, set `REGISTRY`,
`REGISTRY_USER` and `IMAGE_TAG` to a registry that actually holds your images.

The values most worth reviewing: `OPENSHIFT_PROJECT` (default namespace),
`CPU_*`/`MEMORY_*` per scenario, and the `LOAD_TEST_*` workload settings.

### Application endpoints

| Path | Purpose |
|---|---|
| `/fruits` | The endpoint under load (returns JSON) |
| `/q/health/live`, `/q/health/ready`, `/q/health/started` | Probes |
| `/q/metrics` | Prometheus metrics (Spring runtimes use `/actuator/prometheus`) |

Resource names follow `<runtime>-<scenario>`, e.g. `quarkus3-jvm-ootb`. The
Service listens on port **8080**.

---

## 3. Kind

### 3.1 Create or select a cluster

```bash
# Create (skip if you already have one)
kind create cluster --name <kind-cluster>

# Or list existing clusters and pick one
kind get clusters
```

Every `kubectl` command below pins the context explicitly, so set this once:

```bash
export KUBECTL="kubectl --context kind-<kind-cluster>"
export NS=quarkus-perf-benchmark
```

> `kind create cluster --name foo` produces the kubecontext `kind-foo` — note
> the `kind-` prefix.

### 3.2 Prepare the images

Kind nodes cannot pull from your local Docker daemon, so images must be
side-loaded into the node:

```bash
docker pull quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0
docker pull quay.io/joseph_cho_n/quarkus-postgres:openshift

kind load docker-image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0 --name <kind-cluster>
kind load docker-image quay.io/joseph_cho_n/quarkus-postgres:openshift --name <kind-cluster>
```

Verify they landed on the node:

```bash
docker exec <kind-cluster>-control-plane crictl images | grep -E 'spring-quarkus-perf|quarkus-postgres'
```

Because the images are side-loaded rather than pulled, the pull policy must be
`IfNotPresent` — which is what `deploy-app.sh` uses by default on a
non-OpenShift cluster.

### 3.3 Deploy

```bash
KUBECTL="$KUBECTL" PLATFORM=kind ./scripts/deploy-app.sh \
  --runtime quarkus3-jvm \
  --scenario ootb \
  --namespace "$NS" \
  --image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0 \
  --image-pull-policy IfNotPresent
```

This creates the namespace if needed, deploys PostgreSQL, waits for it, then
deploys the application and waits for the rollout. It skips the Route and the
ServiceMonitor, reporting why.

### 3.4 Verify the rollout

```bash
$KUBECTL -n "$NS" rollout status deployment/quarkus3-jvm-ootb
$KUBECTL -n "$NS" get pods
$KUBECTL -n "$NS" logs deployment/quarkus3-jvm-ootb | tail -20
```

Expected:

```
NAME                                 READY   STATUS    RESTARTS   AGE
postgresql-79bf5f5449-m2w7g          1/1     Running   0          2m
quarkus3-jvm-ootb-6cbb9fd555-4xkq9   1/1     Running   0          1m
```

### 3.5 Reach the application

Kind has no ingress controller configured here, so use a port-forward.
**This must keep running — open a separate terminal for it:**

```bash
kubectl --context kind-<kind-cluster> -n quarkus-perf-benchmark \
  port-forward svc/quarkus3-jvm-ootb 8080:8080
```

Then, in your original terminal:

```bash
curl -s http://127.0.0.1:8080/q/health/ready
curl -s http://127.0.0.1:8080/fruits | head -c 200
```

### 3.6 Run the load test

With the port-forward running in the other terminal:

```bash
./scripts/run-load-test.sh \
  --url http://127.0.0.1:8080 \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

Or let the script open and close the tunnel for you — no second terminal
needed:

```bash
KUBECTL="$KUBECTL" PLATFORM=kind ./scripts/run-load-test.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --port-forward --local-port 18080 \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

### 3.7 Clean up

```bash
# Remove the workloads but keep the cluster
$KUBECTL -n "$NS" delete deployment,service -l app=quarkus3-jvm-ootb
$KUBECTL -n "$NS" delete -f manifests/postgresql.yaml

# Or drop the whole namespace
$KUBECTL delete namespace "$NS"

# Or delete the cluster
kind delete cluster --name <kind-cluster>
```

---

## 4. OpenShift

### 4.1 Log in and select a project

```bash
oc login --token=<token> --server=<api-url>
oc whoami                      # confirm

export NS=quarkus-perf-benchmark
oc new-project "$NS"           # or: oc project "$NS" for an existing one
```

`deploy-app.sh` creates the project itself if it does not exist, so
`oc new-project` is optional.

### 4.2 Make the image available

The cluster pulls directly from the registry — nothing to side-load. Both
images are **public** on quay.io, so no credentials are required for the
default workflow.

If you push to a private registry instead, create a pull secret and link it to
the namespace's default service account. **Do not commit the secret.**

```bash
oc -n "$NS" create secret docker-registry <pull-secret-name> \
  --docker-server=<registry> \
  --docker-username=<username> \
  --docker-password=<token-or-password>

oc -n "$NS" secrets link default <pull-secret-name> --for=pull
```

Point `config.env` (`REGISTRY`, `REGISTRY_USER`, `IMAGE_TAG`) at your registry,
or pass `--image` explicitly. Prefer a registry token over a password, and
supply it from your environment or a credential helper rather than typing it
into a file under version control.

### 4.3 Deploy

```bash
./scripts/deploy-app.sh \
  --runtime quarkus3-jvm \
  --scenario ootb \
  --namespace "$NS" \
  --image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0
```

On OpenShift this additionally creates the Route and the ServiceMonitor, and
defaults the pull policy to `Always`.

### 4.4 Verify the rollout

```bash
oc -n "$NS" rollout status deployment/quarkus3-jvm-ootb
oc -n "$NS" get pods

# Confirm it runs under the default restricted SCC with an arbitrary UID
oc -n "$NS" get pod -l app=quarkus3-jvm-ootb \
  -o jsonpath='{.items[0].metadata.annotations.openshift\.io/scc}{"\n"}'
oc -n "$NS" exec deploy/quarkus3-jvm-ootb -- id
```

### 4.5 Reach the application

```bash
oc -n "$NS" get route quarkus3-jvm-ootb
ROUTE="http://$(oc -n "$NS" get route quarkus3-jvm-ootb -o jsonpath='{.spec.host}')"
echo "$ROUTE"

curl -s "$ROUTE/q/health/ready"
curl -s "$ROUTE/fruits" | head -c 200
```

A port-forward also works on OpenShift and is useful when the Route is not
reachable from your machine. **It must keep running in a separate terminal:**

```bash
oc -n quarkus-perf-benchmark port-forward svc/quarkus3-jvm-ootb 8080:8080
```

### 4.6 Run the load test

The Route is discovered automatically:

```bash
./scripts/run-load-test.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

Equivalently, with an explicit URL:

```bash
./scripts/run-load-test.sh --url "$ROUTE" \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

Or over a port-forward, for a like-for-like comparison with Kind:

```bash
./scripts/run-load-test.sh \
  --runtime quarkus3-jvm --scenario ootb --namespace "$NS" \
  --port-forward --local-port 18080 \
  --duration 30s --warmup 10s --warmup-pause 5s \
  --connections 50 --threads 2
```

### 4.7 Clean up

```bash
oc -n "$NS" delete deployment,service,route,servicemonitor -l app=quarkus3-jvm-ootb
oc -n "$NS" delete -f manifests/postgresql.yaml

# Or drop the whole project
oc delete project "$NS"
```

---

## 5. `run-load-test.sh` reference

Runs the Hyperfoil benchmark (`load-profiles/fixed-load-hf.yml`) from your machine
via JBang, against a target on either platform. The benchmark file is a
Hyperfoil template using `!param NAME default` tags; the script supplies every
value with `-P`, so the file is used as-is and stays overridable with
`--benchmark`.

```
./scripts/run-load-test.sh [<runtime> <scenario> [result-file]] [OPTIONS]
```

### Target selection (first match wins)

1. `--url` / `$TARGET_URL` — explicit target.
2. `--port-forward` — the script opens a port-forward to
   `svc/<runtime>-<scenario>` for the duration of the run and targets
   `http://127.0.0.1:<local-port>`. Works on both platforms. Requires
   `--runtime` and `--scenario`.
3. **OpenShift only** — the Route named `<runtime>-<scenario>` in `--namespace`
   is discovered automatically.

On Kind with none of these, the script exits non-zero and prints both working
alternatives.

### Options

| Option | Default | Meaning |
|---|---|---|
| `--url URL` | — | Explicit target base URL |
| `--runtime RUNTIME` | — | e.g. `quarkus3-jvm` |
| `--scenario SCENARIO` | — | e.g. `ootb`, `tuned` |
| `--namespace NS` | `$OPENSHIFT_PROJECT`, else `quarkus-perf-benchmark` | Namespace / project |
| `--platform PLATFORM` | `auto` | `auto`, `kind`, `kubernetes`, `openshift` |
| `--port-forward` | off | Script manages the tunnel |
| `--local-port PORT` | `18080` | Local port for `--port-forward` |
| `--result-file FILE` | — | Existing JSON file to merge results into |
| `--duration DURATION` | `$LOAD_TEST_DURATION` (`30s`) | Measured phase |
| `--warmup DURATION` | `$LOAD_TEST_WARMUP` (`10s`) | Warm-up phase |
| `--warmup-pause DURATION` | `30s` | Idle gap after warm-up |
| `--connections N` | `$LOAD_TEST_CONNECTIONS` (`50`) | Concurrent users |
| `--threads N` | `2` | Hyperfoil event-loop threads |
| `--path PATH` | `/fruits` | Endpoint under test |
| `--benchmark FILE` | `load-profiles/fixed-load-hf.yml` | Load profile to run |
| `--keep-output` | off | Keep the Hyperfoil working directory |
| `--help`, `-h` | | Usage |

Environment variables: `TARGET_URL`, `NAMESPACE`, `PLATFORM`, `KUBECTL`,
`LOAD_TEST_DURATION`, `LOAD_TEST_WARMUP`, `LOAD_TEST_WARMUP_PAUSE`,
`LOAD_TEST_CONNECTIONS`, `LOAD_TEST_THREADS`, `LOAD_TEST_PATH`.

Precedence is **flag > environment variable > `config.env` > built-in default**.
`KUBECTL` may carry flags, e.g. `KUBECTL="kubectl --context kind-my-cluster"`.

### Exit status

| Code | Meaning |
|---|---|
| `0` | Load test ran and recorded at least one request |
| `1` | Bad usage, or results could not be parsed / written |
| `2` | Invalid input, missing prerequisite, or the target could not be resolved or reached |
| other | Propagated verbatim from Hyperfoil |

A run in which Hyperfoil records **0 requests** is treated as a failure.
Errors reported during the measured phase are surfaced as a warning.

### Backwards compatibility

The positional form used by `run-benchmark.sh` still works:

```bash
./scripts/run-load-test.sh quarkus3-jvm ootb results/quarkus3-jvm-ootb-1.json
```

---

## 6. Comparing Kind and OpenShift results

Use **identical workload settings** on both platforms — the examples above all
use `--duration 30s --warmup 10s --warmup-pause 5s --connections 50
--threads 2`.

**A port-forward and a Route exercise different network paths**, so their
numbers are not interchangeable:

- A **port-forward** tunnels every request through the Kubernetes API server
  over a single multiplexed connection. It bypasses the cluster's ingress
  entirely and funnels traffic through one hop on your workstation, so it
  constrains concurrency and adds a hop that has nothing to do with the
  application.
- A **Route** goes through the OpenShift ingress router (HAProxy) and the real
  external network path. It allows genuine parallel connections, but adds
  router and WAN latency and makes the result sensitive to anything else
  using that path.

Measured here, three consecutive runs per path, identical settings throughout
(`--duration 15s --warmup 8s --warmup-pause 3s --connections 50 --threads 2`,
500m CPU limit):

| Path | Throughput (3 runs) | p50 latency | Errors |
|---|---|---|---|
| Kind, port-forward | 147.3 / 167.0 / 152.2 req/s | ~300 ms | 0 |
| OpenShift, port-forward | 180.2 / 182.0 / 179.6 req/s | ~272 ms | 0 |
| OpenShift, Route | 170.2 / 172.1 / 170.9 req/s | ~288 ms | 0 |

In this environment the three paths land within roughly 20% of each other, and
each path is highly repeatable. Still:

- **Compare like with like.** Port-forward against port-forward, Route against
  Route. The ~6% gap between the OpenShift port-forward and Route figures is
  the router hop, not the application.
- **Kind is the noisiest of the three** (147-167 req/s across runs) because it
  is a single-node cluster sharing your workstation's CPU with the load
  generator. OpenShift runs vary by well under 2%.
- For absolute throughput figures, prefer the Route or an in-cluster load
  generator on an otherwise idle cluster. The port-forward tunnels through the
  API server and is a convenience for reaching the app, not a path chosen for
  performance realism.

If a run's numbers look wildly different from its neighbours, suspect the
setup rather than the application — see the `0 requests` and `Progress was
blocked` entries under [Troubleshooting](#8-troubleshooting). For real
comparisons use `run-benchmark.sh --iterations <n>` or the multi-phase session
tooling, which aggregate across iterations and report the coefficient of
variation.

---

## 7. Full benchmark suite

### `run-benchmark.sh` (OpenShift)

End-to-end orchestration: sets up the project, deploys PostgreSQL and the
applications, runs startup / memory / load tests across runtimes and scenarios,
and generates comparison reports. **This script targets OpenShift** (it uses
`oc new-project`, Routes and `oc adm top`).

```bash
./run-benchmark.sh [OPTIONS]
```

| Option | Meaning |
|---|---|
| `--scenario <SCENARIO>` | `ootb` (default) or `tuned` |
| `--runtimes <RUNTIMES>` | Comma-separated runtimes |
| `--tests <TESTS>` | Comma-separated tests |
| `--iterations <N>` | Iterations (default: 3) |
| `--output-dir <DIR>` | Results directory |
| `--registry <REGISTRY>` | Container registry |
| `--image-tag <TAG>` | Image tag |
| `--project <PROJECT>` | OpenShift project |
| `--cleanup` / `--no-cleanup` | Clean up after tests |
| `--help` | Usage |

Runtimes: `quarkus3-jvm`, `quarkus3-virtual`, `spring3-jvm`, `spring4-jvm`.
Tests: `measure-startup`, `measure-memory`, `run-load-test`.
Scenarios: `ootb` (default JVM settings), `tuned` (optimised; `JAVA_OPTS_TUNED`
in `config.env`, replaceable with Kruize recommendations).

```bash
./run-benchmark.sh
./run-benchmark.sh --scenario tuned --runtimes quarkus3-jvm,spring4-jvm
./run-benchmark.sh --iterations 5 --tests run-load-test
```

To benchmark on Kind, use `scripts/deploy-app.sh` and
`scripts/run-load-test.sh` directly as shown above.

### Multi-phase variable load

```bash
scripts/perf/perf-test-ootb-vs-tuned.sh        # compares OOTB vs Tuned for quarkus3-jvm
```

Multiple phases with shifting load intensities, session-based iteration
tracking, statistical aggregation (mean, median, stddev, coefficient of
variation) and phase-level cross-session comparison. It accepts `--url`, so it
works against a port-forward as well as a Route. See
[VARIABLE_LOAD_SESSION_GUIDE.md](VARIABLE_LOAD_SESSION_GUIDE.md).

#### The standalone variable-load profiles

`load-profiles/variable-load-4h.hf.yml` and `variable-load-24h.hf.yml` describe
fixed 4-hour and 24-hour traffic shapes. **Nothing in this repo runs them** —
`run-variable-load-multi-phase.sh` generates its own Hyperfoil config inline
and never reads these files. They are kept as reference shapes and as a
starting point for hand-run soak tests.

Three things to know before using one:

1. **Durations are hard-coded, not `!param`.** Only `PROTOCOL`, `HOST`, `PORT`,
   `PATH`, `THREADS` and the per-phase `*_CONNECTIONS` counts can be overridden
   with `-P`. You cannot shorten a run with a flag — a 4h profile runs for 4h.
   Edit the file to make a shorter variant.
2. **`run-load-test.sh --benchmark` will not report results for them.** Its
   parser looks for a summary row named `loadTest`, `main` or `warmup`; these
   profiles name their phases `low`, `peak`, `night` and so on. A run would
   complete and then fail with `Could not find phase results`.
3. Run them directly instead, and read Hyperfoil's own output:

   ```bash
   jbang -Dio.hyperfoil.rootdir=/tmp/hf run@hyperfoil \
     -PHOST=<target-host> -PPORT=<target-port> -PTHREADS=4 \
     load-profiles/variable-load-4h.hf.yml
   ```

> As committed, both files failed to parse: Hyperfoil rejects compound
> durations such as `1h10m`. The 13 affected `maxDuration`/`duration` values
> were converted to exact single-unit equivalents (`1h10m` → `70m`,
> `1h30m` → `90m`, `6h10m` → `370m`, …). Phase lengths and the 4h/24h totals
> are unchanged; both files now parse.

### Components

**`manifests/`** — Kubernetes/OpenShift deployment manifests only

- `app-template.yaml` — shared Service + Deployment (portable)
- `postgresql.yaml` — PostgreSQL Deployment + Service (portable)
- `openshift/route-template.yaml` — OpenShift Route
- `openshift/servicemonitor-template.yaml` — Prometheus Operator ServiceMonitor

**`load-profiles/`** — Hyperfoil load profiles (not deployed to the cluster;
read by the load generator on your machine)

- `fixed-load-hf.yml` — fixed-load profile: warm-up, settle, measured phase.
  The default used by `run-load-test.sh`.
- `variable-load-4h.hf.yml` — 4-hour shape: low → ramp-up → peak → ramp-down → low
- `variable-load-24h.hf.yml` — 24-hour shape: night → morning ramp → peaks →
  evening decline → late night

The two variable-load profiles are **reference traffic shapes, not wired into
any script** — see [Multi-phase variable load](#multi-phase-variable-load).

**`scripts/`**

- `deploy-app.sh` — deploy the application and database (both platforms)
- `run-load-test.sh` — fixed-load Hyperfoil test (both platforms)
- `run-variable-load-multi-phase.sh` — multi-phase variable load
- `measure-startup.sh`, `measure-memory.sh` — startup time and RSS (OpenShift)
- `common-utils.sh` — logging, platform detection, template rendering, Hyperfoil parsing
- `results-tools/` — aggregation, comparison and HTML reporting

---

## 8. Troubleshooting

### Image pull failures

**`ErrImagePull` / `ImagePullBackOff` on Kind.** The image was not side-loaded,
or the pull policy is `Always`.

```bash
docker exec <kind-cluster>-control-plane crictl images | grep spring-quarkus-perf
kind load docker-image <image> --name <kind-cluster>
$KUBECTL -n "$NS" get deploy quarkus3-jvm-ootb \
  -o jsonpath='{.spec.template.spec.containers[0].imagePullPolicy}{"\n"}'
```

`kind load` must name the **same tag** the Deployment references, and the
policy must be `IfNotPresent` or `Never`. Re-run `deploy-app.sh` with
`--image-pull-policy IfNotPresent`.

**`ImagePullBackOff` on OpenShift.** Usually a private registry without a pull
secret:

```bash
oc -n "$NS" describe pod -l app=quarkus3-jvm-ootb | tail -20
oc -n "$NS" get secrets | grep docker
```

See [4.2](#42-make-the-image-available) for linking a pull secret.

### OpenShift security / file permission errors

**`container has runAsNonRoot and image will run as root`.** The image declares
no numeric `USER`. Both images used here do (`185` and `26`), so this points at
a substituted image. Set a numeric `USER` in the image, or add
`runAsUser: <uid>` to the Deployment.

**`unable to validate against any security context constraint`.** The pod asks
for something `restricted-v2` forbids. Check what was rejected:

```bash
oc -n "$NS" get events --sort-by=.lastTimestamp | tail -20
```

The shipped manifests are `restricted`-compliant; this usually means a local
edit added a privileged setting, a host mount or a capability. Do not work
around it with `anyuid` or a custom SCC.

**`Permission denied` writing a file.** OpenShift runs the container as an
arbitrary UID with GID `0`. Any directory the application writes to must be
group-`0` writable:

```bash
oc -n "$NS" exec deploy/quarkus3-jvm-ootb -- id
oc -n "$NS" exec deploy/quarkus3-jvm-ootb -- ls -ln /deployments
```

Expect `drwxrwxr-x ... 0` on writable directories.

### The application starts then crashes with no logs

Check for the Hibernate database version check:

```bash
$KUBECTL -n "$NS" logs deployment/quarkus3-jvm-ootb --previous
```

The bundled PostgreSQL image is **13.7** while the persistence unit declares a
minimum of **14.0**. `app-template.yaml` sets
`QUARKUS_HIBERNATE_ORM_DATABASE_VERSION_CHECK_ENABLED=false` for this reason —
if you render your own manifest, keep that variable.

### Unreachable load-test target

`run-load-test.sh` pre-flights the target and fails early with
`Target not reachable: <url> (HTTP 000)`.

```bash
# Is the pod actually ready?
$KUBECTL -n "$NS" get pods

# Is the port-forward still running? It dies when its terminal closes,
# when the pod restarts, or when the local port is already in use.
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/fruits

# OpenShift: does the Route resolve and admit?
oc -n "$NS" get route quarkus3-jvm-ootb -o jsonpath='{.status.ingress[0].conditions[0]}{"\n"}'
curl -sS -o /dev/null -w '%{http_code}\n' "$ROUTE/fruits"
```

A Route can be admitted but unreachable from your machine if the cluster is
behind a VPN or split-horizon DNS. Use `--port-forward` in that case.

**`Address already in use`** from a port-forward — pick another local port with
`--local-port`, or stop the process holding it.

**`JBang is not installed`** — `curl -Ls https://sh.jbang.dev | bash -s - app setup`,
then restart your shell.

**`Could not find phase results` / `Hyperfoil recorded 0 requests`** — the
target answered the pre-flight check but the run produced no stats row.

Two common causes:

1. **The pod restarted mid-test.** Check for a non-zero restart count with
   `$KUBECTL -n "$NS" get pods` and consider raising the memory limit.
2. **`maxDuration` is too close to `duration`.** `maxDuration` is a hard cap
   that terminates the phase; with no headroom a slow-ramping phase is cut off
   before it reports, giving partial or zero requests. `run-load-test.sh`
   derives `maxDuration` as 2x the requested duration for exactly this reason.
   If you supply your own `--benchmark` file, keep that headroom.

**`Progress was blocked waiting for a free connection`** — Hyperfoil's
connection pool is saturated. The benchmark sets `sharedConnections` equal to
the user count (`--connections`), matching the `wrk -c` behaviour it replaces,
so this means the application cannot keep up rather than that the generator is
misconfigured. Lower `--connections` or raise the application's CPU limit.

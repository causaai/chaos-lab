# quarkus3-jvm-perf

> **Quarkus 3 / OpenJDK 21 JVM-mode performance benchmark** — a Hibernate ORM Panache + PostgreSQL REST application driven by a [Hyperfoil](https://hyperfoil.io) load generator, with Prometheus metrics via Micrometer. Runs on both **kind** and **OpenShift** clusters.

---

## Table of Contents
1. [Overview](#overview)
2. [Project Structure](#project-structure)
3. [Prerequisites](#prerequisites)
4. [API Reference](#api-reference)
5. [Building the Application](#building-the-application)
6. [Container Image](#container-image)
7. [Deployment — kind](#deployment--kind)
8. [Deployment — OpenShift](#deployment--openshift)
9. [Load Generation](#load-generation)
10. [Monitoring](#monitoring)
11. [Configuration Reference](#configuration-reference)
12. [Troubleshooting](#troubleshooting)

---

## Overview

`quarkus3-jvm-perf` measures throughput, latency, startup time and memory
footprint of a Quarkus 3 application running in **JVM mode** (not native).
The workload is a `fruits` catalogue backed by PostgreSQL, exercised over HTTP
by Hyperfoil.

The same manifests and the same driver script cover two targets:

| Platform  | Deployment manifest           | External access          | Image source          |
|-----------|-------------------------------|--------------------------|-----------------------|
| kind      | `manifests/deploy-kind.yaml`  | NodePort 30080 → `localhost:8090` | side-loaded (`kind load`) |
| OpenShift | `manifests/deploy.yaml`       | `Route`                  | pulled from `$REGISTRY`   |

---

## Project Structure

```
quarkus3-jvm-perf/
├── README.md                 This file
├── Dockerfile                Multi-stage: Maven build + UBI OpenJDK 21 runtime
├── .dockerignore
├── pom.xml                   Quarkus 3 application
├── src/                      Application sources
├── mvnw, mvnw.cmd, .mvn/     Maven wrapper
├── build-image.sh            Build (and optionally push) the container image
├── deploy.sh                 Deploy to kind or OpenShift, optionally load-test
├── run-standalone.sh         Local dev / build / prod / test
├── config.env                Shared configuration and helper functions
├── create-postgres-data.sql  Schema + seed rows for PostgreSQL
├── manifests/
│   ├── deploy.yaml           OpenShift: Namespace, ConfigMap, Deployment, Service, Route
│   ├── deploy-kind.yaml      kind: Namespace, ConfigMap, Deployment, Service (NodePort)
│   ├── postgresql.yaml       PostgreSQL (shared by both platforms)
│   ├── kind-cluster.yaml     kind cluster definition with host port mapping
│   ├── monitoring.yaml       ServiceMonitor + PrometheusRule
│   └── fixed-load-hf.yml     Hyperfoil benchmark definition
└── scripts/
    ├── run-load-test.sh      Hyperfoil load generation via JBang
    └── common-utils.sh       Shared logging + Hyperfoil result parsing
```

---

## Prerequisites

| Tool    | Needed for                                  |
|---------|---------------------------------------------|
| Java 21 | Local builds (`run-standalone.sh`)          |
| Maven   | Provided by the `./mvnw` wrapper            |
| Docker  | Image builds, kind                          |
| kind    | Local Kubernetes cluster                    |
| kubectl | kind deployments                            |
| oc      | OpenShift deployments                       |
| jbang   | Hyperfoil load generation                   |
| jq      | Result parsing                              |

---

## API Reference

| Method | Path             | Description             |
|--------|------------------|-------------------------|
| `GET`  | `/fruits`        | List all fruits         |
| `GET`  | `/fruits/{name}` | Look up a fruit by name |
| `POST` | `/fruits`        | Create a fruit          |

Health and metrics:

| Endpoint              | Purpose                            |
|-----------------------|------------------------------------|
| `GET /q/health/live`  | Liveness probe                     |
| `GET /q/health/ready` | Readiness probe (DB reachable)     |
| `GET /q/health/started` | Startup probe                    |
| `GET /q/metrics`      | Prometheus scrape endpoint         |

---

## Building the Application

```bash
# Dev mode with hot reload. Dev Services starts PostgreSQL automatically.
./run-standalone.sh dev

# Build the fast-jar only
./run-standalone.sh build          # -> target/quarkus-app/quarkus-run.jar

# Run the packaged jar
./run-standalone.sh prod

# Run the test suite
./run-standalone.sh test
```

Equivalent raw Maven commands:

```bash
./mvnw clean package                              # JVM mode
java -jar target/quarkus-app/quarkus-run.jar      # run it

./mvnw clean package -Pnative                     # native mode
./target/app-runner                               # run native binary
```

---

## Container Image

The `Dockerfile` is multi-stage and runs Maven **inside** the build, so no
local `mvn package` is needed first.

```bash
# Build quarkus3-jvm-perf:1.0.0 (bare local name, no registry prefix)
./build-image.sh

# Build with a different tag
IMAGE_TAG=dev ./build-image.sh

# Tag and push to a registry
REGISTRY=quay.io/myorg ./build-image.sh --push
#   -> quay.io/myorg/quarkus3-jvm-perf:1.0.0
```

No registry account is baked into the repository. With `REGISTRY` unset the
image stays local, which is all kind needs.

---

## Deployment — kind

One command creates the cluster, builds the image, side-loads it, and deploys
the app with PostgreSQL:

```bash
./deploy.sh kind
```

Then the app is on `http://localhost:8090` (NodePort 30080 published by
`manifests/kind-cluster.yaml`):

```bash
curl http://localhost:8090/q/health
curl http://localhost:8090/fruits
```

Useful variations:

```bash
./deploy.sh kind --skip-build            # reuse the existing local image
./deploy.sh kind --load-test             # deploy, then run load generation
./deploy.sh kind --delete                # delete the kind cluster
```

Manual equivalent:

```bash
kind create cluster --config manifests/kind-cluster.yaml
./build-image.sh
kind load docker-image quarkus3-jvm-perf:1.0.0 --name quarkus3-jvm-perf
kubectl apply -f manifests/deploy-kind.yaml
kubectl create configmap postgres-initdb -n quarkus3-jvm-perf \
  --from-file=create-postgres-data.sql=create-postgres-data.sql
kubectl apply -f manifests/postgresql.yaml
```

---

## Deployment — OpenShift

The cluster must be able to pull the image, so build and push it first:

```bash
oc login ...
REGISTRY=quay.io/myorg ./build-image.sh --push
REGISTRY=quay.io/myorg ./deploy.sh openshift
```

`deploy.sh` substitutes the image reference into `manifests/deploy.yaml`,
applies it along with PostgreSQL, waits for readiness, and resolves the Route
hostname.

```bash
oc get pods -n quarkus3-jvm-perf
oc get route quarkus3-jvm-perf -n quarkus3-jvm-perf

./deploy.sh openshift --delete           # delete the namespace
```

---

## Load Generation

Load is generated by [`scripts/run-load-test.sh`](scripts/run-load-test.sh),
which runs Hyperfoil through JBang against
[`manifests/fixed-load-hf.yml`](manifests/fixed-load-hf.yml).

```bash
# As part of a deploy
./deploy.sh kind --load-test

# Tune the profile
./deploy.sh kind --skip-build --load-test \
  --connections 50 --duration 60s --warmup 15s
```

Standalone, against any reachable target:

```bash
echo '{"tests":{}}' > /tmp/result.json
TARGET_HOST=127.0.0.1 TARGET_PORT=8090 \
  ./scripts/run-load-test.sh quarkus3-jvm ootb /tmp/result.json
```

`TARGET_HOST` / `TARGET_PORT` bypass the OpenShift Route lookup; without them
the script resolves the Route, which is what `deploy.sh openshift` uses.

The benchmark has a `warmup` phase and a measured `main` phase. Only `main`
is reported. Results land in `results/` as JSON:

```json
{ "requests_total": 686, "requests_per_sec": 113.37,
  "latency_p99_ms": 47.97, "errors": 0, "success_2xx": 686 }
```

---

## Monitoring

`manifests/monitoring.yaml` adds a `ServiceMonitor` scraping `/q/metrics` and
a `PrometheusRule` with heap-pressure, error-rate and scrape-failure alerts.

```bash
kubectl apply -f manifests/monitoring.yaml      # or: oc apply -f ...
```

It requires the Prometheus Operator CRDs. OpenShift ships them with cluster
monitoring; on kind install `kube-prometheus-stack` first, or skip this file
(`kubectl apply` will otherwise report `no matches for kind ServiceMonitor`).

---

## Configuration Reference

Defaults live in [`config.env`](config.env); every value honours an existing
environment variable, so exporting one before running any script wins.

| Variable                 | Default             | Description                                    |
|--------------------------|---------------------|------------------------------------------------|
| `REGISTRY`               | *(empty)*           | Registry prefix. Empty = local-only image      |
| `IMAGE_NAME`             | `quarkus3-jvm-perf` | Image name                                     |
| `IMAGE_TAG`              | `1.0.0`             | Image tag                                      |
| `NAMESPACE`              | `quarkus3-jvm-perf` | Kubernetes / OpenShift namespace               |
| `CLUSTER_NAME`           | `quarkus3-jvm-perf` | kind cluster name                              |
| `HOST_PORT`              | `8090`              | Host port kind publishes the app on            |
| `LOAD_TEST_CONNECTIONS`  | `200`               | Hyperfoil concurrent connections               |
| `LOAD_TEST_DURATION`     | `180s`              | Measured phase duration                        |
| `LOAD_TEST_WARMUP`       | `30s`               | Warmup phase duration                          |
| `SKIP_TESTS`             | `false`             | Skip the Maven test phase                      |

Application settings come from the `quarkus3-jvm-perf-config` ConfigMap:

| Key                           | Value                                           |
|-------------------------------|-------------------------------------------------|
| `QUARKUS_PROFILE`             | `prod`                                          |
| `QUARKUS_DATASOURCE_JDBC_URL` | `jdbc:postgresql://postgresql:5432/fruits`      |
| `QUARKUS_DATASOURCE_USERNAME` | `fruits`                                        |
| `QUARKUS_DATASOURCE_PASSWORD` | `fruits`                                        |
| `JAVA_OPTS_APPEND`            | `-XX:MaxRAMPercentage=70 -XX:+UseG1GC`          |

Patch a chaos/tuning value and restart:

```bash
kubectl patch configmap quarkus3-jvm-perf-config -n quarkus3-jvm-perf \
  --type merge -p '{"data":{"JAVA_OPTS_APPEND":"-XX:MaxRAMPercentage=50 -XX:+UseSerialGC"}}'
kubectl rollout restart deployment/quarkus3-jvm-perf -n quarkus3-jvm-perf
```

---

## Troubleshooting

### Pod stuck in `ErrImageNeverPull` (kind)

`manifests/deploy-kind.yaml` sets `imagePullPolicy: Never` so a missing image
fails loudly. Side-load it:

```bash
kind load docker-image quarkus3-jvm-perf:1.0.0 --name quarkus3-jvm-perf
kubectl rollout restart deployment/quarkus3-jvm-perf -n quarkus3-jvm-perf
```

### Readiness probe failing

Readiness depends on PostgreSQL. Check the database first:

```bash
kubectl get pods -n quarkus3-jvm-perf -l app=postgresql
kubectl logs deployment/postgresql -n quarkus3-jvm-perf
kubectl logs deployment/quarkus3-jvm-perf -n quarkus3-jvm-perf --tail=50
```

If the schema is missing, the `postgres-initdb` ConfigMap was absent when the
database first started. The seed SQL only runs on an empty data directory:

```bash
kubectl delete deployment postgresql -n quarkus3-jvm-perf
./deploy.sh kind --skip-build
```

### Load test reports zero requests

Hyperfoil could not reach the target. Verify the endpoint first:

```bash
curl http://localhost:8090/fruits
```

Note `manifests/fixed-load-hf.yml` uses Hyperfoil's `!param NAME default`
template tags. `${NAME}` interpolation is **not** supported and makes
Hyperfoil reject the benchmark.

### Host port already in use (kind)

`manifests/kind-cluster.yaml` binds host port 8090 (8080 is taken by the
sibling quarkus-perf cluster). Two kind clusters cannot share a host port.
Pick another with `HOST_PORT=9099 ./deploy.sh kind`, or free the port and change
`hostPort` there and recreate the cluster.

---

*Made with Bob*

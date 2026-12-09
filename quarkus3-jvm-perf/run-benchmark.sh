#!/usr/bin/env bash
################################################################################
# run-benchmark.sh - Benchmark orchestrator for the Quarkus/Spring perf suite
#
# Deploys a runtime + PostgreSQL, verifies the application is actually serving
# traffic, then drives the test scripts in scripts/ for every combination of
# scenario x runtime x iteration and collects the results as JSON.
#
# Supports three targets, selected with --platform:
#
#   kind        Local kind cluster. The image is side-loaded with
#               `kind load docker-image`, so nothing has to be pushed to a
#               registry. The app is reached over a NodePort mapped to the
#               host, falling back to `kubectl port-forward`.
#
#   openshift   OpenShift cluster via `oc`. The app is reached over a Route.
#               The image must already be pullable by the cluster.
#
#   local       Plain Docker containers on this host, for a quick smoke test
#               of an image before committing a cluster run.
#
# Usage:
#   ./run-benchmark.sh --scenarios ootb --runtimes quarkus3-jvm \
#                      --tests run-load-test --iterations 5 --no-cleanup
#
# See --help for the full option list.
################################################################################

# Not using `set -e`: a failing test for one runtime should not abort the
# remaining combinations. Every significant step checks its own exit status.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ----------------------------------------------------------------------------
# Load configuration and shared helpers
# ----------------------------------------------------------------------------
if [ ! -f "${SCRIPT_DIR}/config.env" ]; then
    echo "ERROR: config.env not found in ${SCRIPT_DIR}" >&2
    exit 1
fi
# shellcheck source=config.env
source "${SCRIPT_DIR}/config.env"

if [ -f "${SCRIPT_DIR}/scripts/common-utils.sh" ]; then
    # shellcheck source=scripts/common-utils.sh
    source "${SCRIPT_DIR}/scripts/common-utils.sh"
else
    echo "ERROR: scripts/common-utils.sh not found" >&2
    exit 1
fi

# ----------------------------------------------------------------------------
# Defaults (config.env values act as the defaults; flags override them)
# ----------------------------------------------------------------------------
PLATFORM=""                                   # kind | openshift | local (auto-detected if empty)
ARG_SCENARIOS="${SCENARIOS:-ootb}"
ARG_RUNTIMES="${RUNTIMES:-quarkus3-jvm}"
ARG_TESTS="${TESTS:-run-load-test}"
ARG_ITERATIONS="${ITERATIONS:-1}"
ARG_NAMESPACE="${OPENSHIFT_PROJECT:-quarkus-perf-benchmark}"
ARG_IMAGE=""                                  # explicit image override
ARG_RESULTS_DIR="${RESULTS_DIR:-${SCRIPT_DIR}/results}"
KIND_CLUSTER="${KIND_CLUSTER:-quarkus3-jvm-perf}"
NODE_PORT="${NODE_PORT:-30080}"
KIND_HOST_PORT="${KIND_HOST_PORT:-8090}"
LOCAL_PORT="${LOCAL_PORT:-8080}"
DO_CLEANUP="true"
CLEANUP_ONLY="false"
SKIP_DEPLOY="false"
SKIP_VERIFY="false"
DRY_RUN="false"
KEEP_POSTGRES="false"
# Default: both kind and OpenShift pull images from the registry configured
# in config.env. Opt in to side-loading a local build with --load-local-image.
LOAD_LOCAL_IMAGE="false"

# Kruize (resource-recommendation) integration.
# Auto-detected from the cluster; see the Kruize section below.
KRUIZE_NAMESPACE="${KRUIZE_NAMESPACE:-openshift-tuning}"
KRUIZE_ROUTE_NAME="${KRUIZE_ROUTE_NAME:-kruize}"
ARG_KRUIZE_URL=""            # --kruize-url, else discovered from the Route
ARG_KRUIZE_EXPERIMENT=""     # --kruize-experiment, else derived per combination
SKIP_KRUIZE="false"          # --no-kruize
KRUIZE_ACTIVE="false"        # set true once detection succeeds
KRUIZE_ENDPOINT=""           # resolved base URL

# Load profile overrides (empty means "use config.env")
OPT_LOAD_DURATION=""
OPT_WARMUP=""
OPT_CONNECTIONS=""
OPT_THREADS=""

# Runtime state
KUBE_CLI=""
PORT_FORWARD_PID=""
SESSION_DIR=""
declare -a RUN_SUMMARY=()
TOTAL_RUNS=0
FAILED_RUNS=0

# ----------------------------------------------------------------------------
# Usage
# ----------------------------------------------------------------------------
usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Deploy a runtime and run the benchmark test suite against it, on kind,
OpenShift, or plain Docker.

Target selection:
  --platform PLATFORM    kind | openshift | local
                         Default: auto-detected (kind cluster > oc login > local)
  --namespace NS         Kubernetes/OpenShift namespace
                         (default: ${ARG_NAMESPACE})
  --kind-cluster NAME    kind cluster name (default: ${KIND_CLUSTER})
                         Created automatically if it does not exist.
  --node-port PORT       NodePort used on kind (default: ${NODE_PORT})
  --kind-host-port PORT  Host port mapped to the NodePort (default: ${KIND_HOST_PORT})

What to run:
  --scenarios LIST       Comma-separated scenarios (default: ${ARG_SCENARIOS})
                         Known: ootb, tuned
  --runtimes LIST        Comma-separated runtimes (default: ${ARG_RUNTIMES})
                         Known: quarkus3-jvm, quarkus3-virtual,
                                quarkus3-spring-compat, spring3-jvm, spring4-jvm
  --tests LIST           Comma-separated tests (default: ${ARG_TESTS})
                         Known: measure-startup, measure-memory, run-load-test
  --iterations N         Iterations per combination (default: ${ARG_ITERATIONS})
  --image IMAGE          Override the container image for every runtime

Images (pulled from the registry on kind and OpenShift alike):
  Application: $(get_image_name '<runtime>')
  PostgreSQL:  ${POSTGRES_IMAGE}
  --load-local-image     kind only. Side-load the locally built image with
                         'kind load docker-image' instead of pulling from the
                         registry. Use for an image you have not pushed.

Load profile (overrides config.env):
  --load-duration DUR    Main load phase duration (default: ${LOAD_TEST_DURATION})
                         Alias: --duration. Accepts 90s, 2m, 1m30s, 1h.
                         Passed on to scripts/run-load-test.sh as its 4th
                         argument.
  --warmup DUR           Warmup phase duration (default: ${LOAD_TEST_WARMUP})
  --connections N        Concurrent HTTP connections (default: ${LOAD_TEST_CONNECTIONS})
  --threads N            Hyperfoil threads (default: 2)

Lifecycle:
  --no-cleanup           Leave the deployment running after the tests finish.
                         Useful for inspecting pods or re-running by hand.
  --keep-postgres        Clean up the app but keep PostgreSQL running.
  --cleanup-only         Delete the benchmark resources and exit.
  --skip-deploy          Assume the app is already deployed and ready.
  --skip-verify          Skip the post-deploy curl smoke test.
  --results-dir DIR      Where to write results (default: ${ARG_RESULTS_DIR})
  --dry-run              Print what would run without deploying or testing.
  --help, -h             Show this help.

Kruize resource recommendations (optional, auto-detected):
  Probed on both kind and OpenShift, in this order:
    '${KRUIZE_NAMESPACE}' namespace -> running kruize pods
      -> '${KRUIZE_ROUTE_NAME}' Route -> GET /listExperiments
  When all four succeed, each deployment is registered as a monitoring
  experiment before the load starts (measurement_duration comes from
  --duration), and recommendations are fetched and printed afterwards.
  Any failure downgrades to a warning; it never fails a run.
  --kruize-url URL       Target Kruize directly, skipping Route discovery.
  --kruize-experiment N  Experiment name (default: monitor_<runtime>_<scenario>)
  --no-kruize            Skip the Kruize integration entirely.

Examples:
  # The headline case: 5 load-test iterations on kind, left running afterwards
  $0 --scenarios ootb --runtimes quarkus3-jvm --tests run-load-test \\
     --iterations 5 --no-cleanup

  # Same on OpenShift
  $0 --platform openshift --scenarios ootb --runtimes quarkus3-jvm \\
     --tests run-load-test --iterations 5 --no-cleanup

  # Full suite, both scenarios, on kind
  $0 --platform kind --scenarios ootb,tuned --runtimes quarkus3-jvm \\
     --tests measure-startup,measure-memory,run-load-test --iterations 3

  # Quick smoke test of a freshly built image, no cluster involved
  $0 --platform local --tests run-load-test --load-duration 30s --iterations 1

  # Tear down whatever a previous --no-cleanup run left behind
  $0 --cleanup-only
EOF
}

# ----------------------------------------------------------------------------
# Argument parsing
# ----------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --platform)       PLATFORM="${2:-}";        shift 2 ;;
            --scenarios)      ARG_SCENARIOS="${2:-}";   shift 2 ;;
            --runtimes)       ARG_RUNTIMES="${2:-}";    shift 2 ;;
            --tests)          ARG_TESTS="${2:-}";       shift 2 ;;
            --iterations)     ARG_ITERATIONS="${2:-}";  shift 2 ;;
            --namespace)      ARG_NAMESPACE="${2:-}";   shift 2 ;;
            --image)          ARG_IMAGE="${2:-}";       shift 2 ;;
            --kind-cluster)   KIND_CLUSTER="${2:-}";    shift 2 ;;
            --node-port)      NODE_PORT="${2:-}";       shift 2 ;;
            --kind-host-port) KIND_HOST_PORT="${2:-}";  shift 2 ;;
            --load-duration|--duration)
                              OPT_LOAD_DURATION="${2:-}"; shift 2 ;;
            --warmup)         OPT_WARMUP="${2:-}";      shift 2 ;;
            --connections)    OPT_CONNECTIONS="${2:-}"; shift 2 ;;
            --threads)        OPT_THREADS="${2:-}";     shift 2 ;;
            --kruize-url)     ARG_KRUIZE_URL="${2:-}";  shift 2 ;;
            --kruize-experiment) ARG_KRUIZE_EXPERIMENT="${2:-}"; shift 2 ;;
            --no-kruize)      SKIP_KRUIZE="true";       shift ;;
            --results-dir)    ARG_RESULTS_DIR="${2:-}"; shift 2 ;;
            --no-cleanup)     DO_CLEANUP="false";       shift ;;
            --keep-postgres)  KEEP_POSTGRES="true";     shift ;;
            --cleanup-only)   CLEANUP_ONLY="true";      shift ;;
            --load-local-image) LOAD_LOCAL_IMAGE="true"; shift ;;
            --skip-deploy)    SKIP_DEPLOY="true";       shift ;;
            --skip-verify)    SKIP_VERIFY="true";       shift ;;
            --dry-run)        DRY_RUN="true";           shift ;;
            --help|-h)        usage; exit 0 ;;
            *)
                log_error_color "Unknown option: $1"
                echo ""
                usage
                exit 1
                ;;
        esac
    done

    # Apply load profile overrides
    [ -n "$OPT_LOAD_DURATION" ] && LOAD_TEST_DURATION="$OPT_LOAD_DURATION"
    [ -n "$OPT_WARMUP" ]        && LOAD_TEST_WARMUP="$OPT_WARMUP"
    [ -n "$OPT_CONNECTIONS" ]   && LOAD_TEST_CONNECTIONS="$OPT_CONNECTIONS"
    LOAD_TEST_THREADS="${OPT_THREADS:-2}"

    if ! [[ "$ARG_ITERATIONS" =~ ^[0-9]+$ ]] || [ "$ARG_ITERATIONS" -lt 1 ]; then
        log_error_color "--iterations must be a positive integer (got: ${ARG_ITERATIONS})"
        exit 1
    fi
}

# ----------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------
print_step() {
    echo ""
    echo "============================================================"
    echo "  $*"
    echo "============================================================"
}

# Split a comma-separated list into the caller's array variable.
# Usage: split_csv <csv> <array_name>
split_csv() {
    local csv="$1" name="$2"
    # shellcheck disable=SC2034
    IFS=',' read -r -a "$name" <<< "${csv// /}"
}

# Convert a Hyperfoil-style duration (90s, 2m, 1m30s, 1h) into seconds.
duration_to_seconds() {
    local d="$1" total=0
    if [[ "$d" =~ ^[0-9]+$ ]]; then
        echo "$d"
        return
    fi
    [[ "$d" =~ ([0-9]+)h ]] && total=$(( total + BASH_REMATCH[1] * 3600 ))
    [[ "$d" =~ ([0-9]+)m ]] && total=$(( total + BASH_REMATCH[1] * 60 ))
    [[ "$d" =~ ([0-9]+)s ]] && total=$(( total + BASH_REMATCH[1] ))
    echo "$total"
}

# Prometheus metrics path for a runtime.
metrics_path_for() {
    case "$1" in
        spring*) echo "/actuator/prometheus" ;;
        *)       echo "/q/metrics" ;;
    esac
}

# Health probe paths for a runtime: "<live> <ready> <started>".
health_paths_for() {
    case "$1" in
        spring*)
            echo "/actuator/health/liveness /actuator/health/readiness /actuator/health"
            ;;
        *)
            echo "/q/health/live /q/health/ready /q/health/started"
            ;;
    esac
}

# Report where an image is coming from, so a run's provenance is visible in
# the log rather than having to be inferred from the manifest.
# Usage: log_image_source <label> <image_ref>
log_image_source() {
    local label="$1" image="$2"
    local registry="${image%%/*}"

    # A reference with no registry component (e.g. "postgres:15") comes from
    # Docker Hub by default.
    if [[ "$registry" != *.* && "$registry" != *:* ]]; then
        registry="docker.io"
    fi

    if [ "$LOAD_LOCAL_IMAGE" = "true" ] && [ "$PLATFORM" = "kind" ]; then
        log_info_color "${label} image: ${image}"
        log_info_color "  source: local Docker daemon, side-loaded into kind (--load-local-image)"
    elif [ "$PLATFORM" = "kind" ] || [ "$PLATFORM" = "openshift" ]; then
        log_info_color "${label} image: ${image}"
        log_info_color "  pulling from registry: ${registry}"
    else
        log_info_color "${label} image: ${image}"
        log_info_color "  source: local Docker daemon (pulled from ${registry} if absent)"
    fi
}

# Resolve the container image for a runtime, honouring --image.
image_for() {
    local runtime="$1"
    if [ -n "$ARG_IMAGE" ]; then
        echo "$ARG_IMAGE"
    else
        get_image_name "$runtime"
    fi
}

# JAVA_OPTS and resource limits for a scenario.
java_opts_for() {
    case "$1" in
        ootb)  echo "${JAVA_OPTS_OOTB}"  ;;
        tuned) echo "${JAVA_OPTS_TUNED}" ;;
        *)     echo "" ;;
    esac
}

# Sets CPU_REQ/CPU_LIM/MEM_REQ/MEM_LIM for the given scenario.
resources_for() {
    case "$1" in
        tuned)
            CPU_REQ="${CPU_REQUEST_TUNED}";  CPU_LIM="${CPU_LIMIT_TUNED}"
            MEM_REQ="${MEMORY_REQUEST_TUNED}"; MEM_LIM="${MEMORY_LIMIT_TUNED}"
            ;;
        ootb|*)
            CPU_REQ="${CPU_REQUEST_OOTB}";   CPU_LIM="${CPU_LIMIT_OOTB}"
            MEM_REQ="${MEMORY_REQUEST_OOTB}"; MEM_LIM="${MEMORY_LIMIT_OOTB}"
            ;;
    esac
}

# ----------------------------------------------------------------------------
# Platform detection and preflight checks
# ----------------------------------------------------------------------------
detect_platform() {
    if [ -n "$PLATFORM" ]; then
        log_info_color "Platform: ${PLATFORM} (explicit)"
        return 0
    fi

    if command -v kind >/dev/null 2>&1 && kind get clusters 2>/dev/null | grep -qx "$KIND_CLUSTER"; then
        PLATFORM="kind"
    elif command -v oc >/dev/null 2>&1 && oc whoami >/dev/null 2>&1; then
        PLATFORM="openshift"
    elif command -v kind >/dev/null 2>&1; then
        PLATFORM="kind"
    else
        PLATFORM="local"
    fi
    log_info_color "Platform: ${PLATFORM} (auto-detected)"
}

preflight() {
    print_step "Preflight checks"

    local missing=0

    require_command jq jq || missing=1

    case "$PLATFORM" in
        kind)
            require_command kind  "kind (https://kind.sigs.k8s.io/)" || missing=1
            require_command kubectl kubectl || missing=1
            require_command docker docker   || missing=1
            KUBE_CLI="kubectl"
            ;;
        openshift)
            require_command oc "OpenShift CLI (oc)" || missing=1
            KUBE_CLI="oc"
            if [ "$DRY_RUN" != "true" ] && ! oc whoami >/dev/null 2>&1; then
                log_error_color "Not logged in to OpenShift. Run 'oc login' first."
                missing=1
            fi
            ;;
        local)
            require_command docker docker || missing=1
            KUBE_CLI=""
            ;;
        *)
            log_error_color "Unknown platform: ${PLATFORM} (expected kind, openshift, or local)"
            exit 1
            ;;
    esac

    # Only the load test needs JBang + Hyperfoil.
    if [[ ",${ARG_TESTS}," == *",run-load-test,"* ]] && [ "$DRY_RUN" != "true" ]; then
        check_jbang || missing=1
    fi

    if [ "$missing" -ne 0 ]; then
        log_error_color "Preflight failed. Install the missing tools and retry."
        exit 1
    fi

    log_info_color "All required tools present"
}

# ----------------------------------------------------------------------------
# kind cluster lifecycle
# ----------------------------------------------------------------------------
ensure_kind_cluster() {
    if kind get clusters 2>/dev/null | grep -qx "$KIND_CLUSTER"; then
        log_info_color "Using existing kind cluster: ${KIND_CLUSTER}"
    else
        log_info_color "Creating kind cluster '${KIND_CLUSTER}' (NodePort ${NODE_PORT} -> localhost:${KIND_HOST_PORT})"
        kind create cluster --name "$KIND_CLUSTER" --config - << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
  extraPortMappings:
  - containerPort: ${NODE_PORT}
    hostPort: ${KIND_HOST_PORT}
    listenAddress: "127.0.0.1"
    protocol: TCP
EOF
        if [ $? -ne 0 ]; then
            log_error_color "Failed to create kind cluster"
            return 1
        fi
    fi

    kubectl config use-context "kind-${KIND_CLUSTER}" >/dev/null 2>&1
    return 0
}

# Side-load an image into the kind cluster so no registry push is needed.
load_image_into_kind() {
    local image="$1"

    if ! docker image inspect "$image" >/dev/null 2>&1; then
        log_warn_color "Image not present locally: ${image}"
        log_warn_color "The cluster will try to pull it. Build it first with:"
        log_warn_color "  ./build-all-images.sh <runtime>"
        return 0
    fi

    log_info_color "Loading ${image} into kind cluster ${KIND_CLUSTER}..."
    if ! kind load docker-image "$image" --name "$KIND_CLUSTER"; then
        log_error_color "Failed to load image into kind"
        return 1
    fi
    return 0
}

# ----------------------------------------------------------------------------
# Deployment
# ----------------------------------------------------------------------------
# NodePorts are allocated cluster-wide, so a port already taken by an
# unrelated Service would make our apply fail. Pick the first free port in the
# NodePort range instead of clobbering someone else's deployment.
select_node_port() {
    local app_name="$1"
    local owner candidate existing

    # Reuse the port this app already holds, so repeat runs stay on one port.
    existing="$(kubectl get svc "$app_name" -n "$ARG_NAMESPACE" \
                 -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null)"
    if [ -n "$existing" ]; then
        NODE_PORT="$existing"
        log_info_color "Reusing NodePort ${NODE_PORT} already assigned to ${app_name}"
        return 0
    fi

    owner="$(kubectl get svc -A \
        -o jsonpath="{range .items[?(@.spec.ports[0].nodePort==${NODE_PORT})]}{.metadata.namespace}/{.metadata.name}{end}" \
        2>/dev/null)"

    if [ -z "$owner" ] || [ "$owner" = "${ARG_NAMESPACE}/${app_name}" ]; then
        return 0
    fi

    log_warn_color "NodePort ${NODE_PORT} is already used by ${owner}"
    for candidate in $(seq 30081 30099); do
        if ! kubectl get svc -A -o jsonpath='{.items[*].spec.ports[*].nodePort}' 2>/dev/null \
                | tr ' ' '\n' | grep -qx "$candidate"; then
            NODE_PORT="$candidate"
            log_info_color "Using NodePort ${NODE_PORT} instead"
            return 0
        fi
    done

    log_error_color "No free NodePort found in 30081-30099"
    return 1
}

# Point the CLI at the cluster this run is meant for.
#
# This matters for safety, not just convenience: the current kubecontext is
# global and may have been changed since the last run (an `oc login`, for
# example, repoints it). Without this, a kind-targeted cleanup would happily
# delete the benchmark's deployments and services from whatever unrelated
# cluster happened to be selected.
use_platform_context() {
    [ "$PLATFORM" = "kind" ] || return 0

    if ! kubectl config use-context "kind-${KIND_CLUSTER}" >/dev/null 2>&1; then
        log_error_color "No kubecontext 'kind-${KIND_CLUSTER}'. Is the cluster running?"
        log_error_color "  kind get clusters"
        return 1
    fi
    log_info_color "Using kubecontext: kind-${KIND_CLUSTER}"
    return 0
}

ensure_namespace() {
    if "$KUBE_CLI" get namespace "$ARG_NAMESPACE" >/dev/null 2>&1; then
        log_info_color "Using existing namespace: ${ARG_NAMESPACE}"
    else
        log_info_color "Creating namespace: ${ARG_NAMESPACE}"
        "$KUBE_CLI" create namespace "$ARG_NAMESPACE" || return 1
    fi
    return 0
}

# Create/refresh the ConfigMap holding the schema and its loader.
#
# Two keys are needed, not one: the SCLorg PostgreSQL image sources only
# '*.sh' from postgresql-start/, so a bare .sql would be ignored and the
# database would come up empty. postgres-seed.sh feeds the SQL to psql.
apply_initdb_configmap() {
    local sql="${SCRIPT_DIR}/create-postgres-data.sql"
    local seed="${SCRIPT_DIR}/manifests/postgres-seed.sh"
    validate_file "$sql"  "PostgreSQL schema"      || return 1
    validate_file "$seed" "PostgreSQL seed loader" || return 1

    log_info_color "Applying postgres-initdb ConfigMap (create-postgres-data.sql + postgres-seed.sh)"
    "$KUBE_CLI" create configmap postgres-initdb \
        --from-file=create-postgres-data.sql="$sql" \
        --from-file=postgres-seed.sh="$seed" \
        -n "$ARG_NAMESPACE" \
        --dry-run=client -o yaml | "$KUBE_CLI" apply -n "$ARG_NAMESPACE" -f - || return 1
    return 0
}

deploy_postgres() {
    print_step "Deploying PostgreSQL"

    # One manifest and one image for every platform, so kind and OpenShift
    # exercise an identical database.
    local manifest="${SCRIPT_DIR}/manifests/postgresql.yaml"
    local image="${POSTGRES_IMAGE}"

    validate_file "$manifest" "PostgreSQL manifest" || return 1

    log_image_source "PostgreSQL" "$image"

    if "$KUBE_CLI" get deployment postgresql -n "$ARG_NAMESPACE" >/dev/null 2>&1; then
        log_info_color "PostgreSQL already deployed, reusing it"
        return 0
    fi

    apply_initdb_configmap || return 1

    if [ "$LOAD_LOCAL_IMAGE" = "true" ] && [ "$PLATFORM" = "kind" ]; then
        load_image_into_kind "$image"
    fi

    log_info_color "Applying ${manifest##*/} (image: ${image})"
    sed -e "s|{{POSTGRES_IMAGE}}|${image}|g" \
        -e "s|{{PG_CPU_REQ}}|${POSTGRES_CPU_REQUEST}|g" \
        -e "s|{{PG_CPU_LIM}}|${POSTGRES_CPU_LIMIT}|g" \
        -e "s|{{PG_MEM_REQ}}|${POSTGRES_MEMORY_REQUEST}|g" \
        -e "s|{{PG_MEM_LIM}}|${POSTGRES_MEMORY_LIMIT}|g" \
        "$manifest" | "$KUBE_CLI" apply -n "$ARG_NAMESPACE" -f - || return 1

    log_info_color "Waiting for PostgreSQL to become available..."
    if ! "$KUBE_CLI" wait --for=condition=available \
            --timeout="${DEPLOYMENT_TIMEOUT}s" \
            deployment/postgresql -n "$ARG_NAMESPACE"; then
        log_error_color "PostgreSQL did not become ready"
        "$KUBE_CLI" logs deployment/postgresql -n "$ARG_NAMESPACE" --tail=40 2>/dev/null
        return 1
    fi

    log_info_color "PostgreSQL ready"
    return 0
}

deploy_app() {
    local runtime="$1" scenario="$2"
    local app_name="${runtime}-${scenario}"

    print_step "Deploying ${app_name} on ${PLATFORM}"

    local image java_opts metrics_path paths live_path ready_path started_path
    image="$(image_for "$runtime")"
    java_opts="$(java_opts_for "$scenario")"
    metrics_path="$(metrics_path_for "$runtime")"
    read -r live_path ready_path started_path <<< "$(health_paths_for "$runtime")"
    resources_for "$scenario"

    if [ -z "$image" ]; then
        log_error_color "Could not resolve an image for runtime ${runtime}"
        return 1
    fi

    log_image_source "Application" "$image"
    log_info_color "JAVA_OPTS: ${java_opts:-<JVM defaults>}"
    log_info_color "Resources: CPU ${CPU_REQ}/${CPU_LIM}, Memory ${MEM_REQ}/${MEM_LIM}"
    log_info_color "Metrics:   ${metrics_path}"

    local manifest
    if [ "$PLATFORM" = "kind" ]; then
        manifest="${SCRIPT_DIR}/manifests/app-template-kind.yaml"
    else
        manifest="${SCRIPT_DIR}/manifests/app-template.yaml"
    fi
    validate_file "$manifest" "Application manifest" || return 1

    if [ "$PLATFORM" = "kind" ]; then
        # By default the kind node pulls from the registry, same as OpenShift.
        # --load-local-image side-loads a locally built image instead, for
        # offline work or testing a build that has not been pushed.
        if [ "$LOAD_LOCAL_IMAGE" = "true" ]; then
            load_image_into_kind "$image" || return 1
        fi
        select_node_port "$app_name" || return 1
    fi

    # A side-loaded image is not in any registry, so Always would fail to pull.
    local pull_policy="Always"
    [ "$LOAD_LOCAL_IMAGE" = "true" ] && [ "$PLATFORM" = "kind" ] && pull_policy="Never"

    local rendered
    rendered="$(sed -e "s|{{PULL_POLICY}}|${pull_policy}|g" \
                    -e "s|{{RUNTIME}}|${runtime}|g" \
                    -e "s|{{SCENARIO}}|${scenario}|g" \
                    -e "s|{{IMAGE}}|${image}|g" \
                    -e "s|{{CONTAINER_NAME}}|${CONTAINER_NAME}|g" \
                    -e "s|{{JAVA_OPTS}}|${java_opts}|g" \
                    -e "s|{{CPU_REQ}}|${CPU_REQ}|g" \
                    -e "s|{{CPU_LIM}}|${CPU_LIM}|g" \
                    -e "s|{{MEM_REQ}}|${MEM_REQ}|g" \
                    -e "s|{{MEM_LIM}}|${MEM_LIM}|g" \
                    -e "s|{{METRICS_PATH}}|${metrics_path}|g" \
                    -e "s|{{LIVE_PATH}}|${live_path}|g" \
                    -e "s|{{READY_PATH}}|${ready_path}|g" \
                    -e "s|{{STARTED_PATH}}|${started_path}|g" \
                    -e "s|{{NODE_PORT}}|${NODE_PORT}|g" \
                    "$manifest")"

    if ! echo "$rendered" | "$KUBE_CLI" apply -n "$ARG_NAMESPACE" -f -; then
        log_error_color "Failed to apply the deployment manifest"
        return 1
    fi

    # Force a fresh pod so startup measurements reflect this run, not a pod
    # left over from a previous --no-cleanup invocation.
    "$KUBE_CLI" rollout restart "deployment/${app_name}" -n "$ARG_NAMESPACE" >/dev/null 2>&1

    log_info_color "Waiting for ${app_name} to become available..."
    if ! "$KUBE_CLI" rollout status "deployment/${app_name}" \
            -n "$ARG_NAMESPACE" --timeout="${DEPLOYMENT_TIMEOUT}s"; then
        log_error_color "Deployment ${app_name} did not become ready"
        "$KUBE_CLI" describe "deployment/${app_name}" -n "$ARG_NAMESPACE" 2>/dev/null | tail -20
        "$KUBE_CLI" logs "deployment/${app_name}" -n "$ARG_NAMESPACE" --tail=40 2>/dev/null
        return 1
    fi

    log_info_color "${app_name} is ready"
    return 0
}

# ----------------------------------------------------------------------------
# Local (plain Docker) deployment
# ----------------------------------------------------------------------------
LOCAL_NETWORK="quarkus-perf-net"
LOCAL_PG_CONTAINER="quarkus-perf-postgres"
LOCAL_APP_CONTAINER="quarkus-perf-app"

deploy_local() {
    local runtime="$1" scenario="$2"
    local image java_opts
    image="$(image_for "$runtime")"
    java_opts="$(java_opts_for "$scenario")"

    print_step "Starting ${runtime}-${scenario} with Docker"

    docker network inspect "$LOCAL_NETWORK" >/dev/null 2>&1 || \
        docker network create "$LOCAL_NETWORK" >/dev/null

    if ! docker ps --format '{{.Names}}' | grep -qx "$LOCAL_PG_CONTAINER"; then
        docker rm -f "$LOCAL_PG_CONTAINER" >/dev/null 2>&1
        log_image_source "PostgreSQL" "${POSTGRES_IMAGE}"
        log_info_color "Starting PostgreSQL container..."
        # Same SCLorg image and conventions as the cluster platforms:
        # POSTGRESQL_* env, and the seed loader mounted into postgresql-start.
        docker run -d --name "$LOCAL_PG_CONTAINER" --network "$LOCAL_NETWORK" \
            -e POSTGRESQL_DATABASE=fruits \
            -e POSTGRESQL_USER=fruits \
            -e POSTGRESQL_PASSWORD=fruits \
            -e POSTGRESQL_ADMIN_PASSWORD=fruits \
            -v "${SCRIPT_DIR}/create-postgres-data.sql:/opt/app-root/src/postgresql-start/create-postgres-data.sql:ro" \
            -v "${SCRIPT_DIR}/manifests/postgres-seed.sh:/opt/app-root/src/postgresql-start/postgres-seed.sh:ro" \
            "${POSTGRES_IMAGE}" >/dev/null || return 1

        log_info_color "Waiting for PostgreSQL to accept connections..."
        local i
        for i in $(seq 1 60); do
            docker exec "$LOCAL_PG_CONTAINER" pg_isready -U fruits -d fruits >/dev/null 2>&1 && break
            sleep 1
        done
    else
        log_info_color "Reusing running PostgreSQL container"
    fi

    docker rm -f "$LOCAL_APP_CONTAINER" >/dev/null 2>&1
    log_image_source "Application" "$image"
    log_info_color "Starting application container from ${image}..."
    docker run -d --name "$LOCAL_APP_CONTAINER" --network "$LOCAL_NETWORK" \
        -p "${LOCAL_PORT}:8080" \
        -e JAVA_OPTS="${java_opts}" \
        -e QUARKUS_HIBERNATE_ORM_DATABASE_VERSION_CHECK_ENABLED=false \
        -e QUARKUS_DATASOURCE_JDBC_URL="jdbc:postgresql://${LOCAL_PG_CONTAINER}:5432/fruits" \
        -e QUARKUS_DATASOURCE_USERNAME=fruits \
        -e QUARKUS_DATASOURCE_PASSWORD=fruits \
        -e SPRING_DATASOURCE_URL="jdbc:postgresql://${LOCAL_PG_CONTAINER}:5432/fruits" \
        -e SPRING_DATASOURCE_USERNAME=fruits \
        -e SPRING_DATASOURCE_PASSWORD=fruits \
        "$image" >/dev/null || return 1

    log_info_color "Waiting for the application to respond..."
    local i
    for i in $(seq 1 "${STARTUP_TIMEOUT}"); do
        if curl -sf -m 3 "http://localhost:${LOCAL_PORT}/fruits" >/dev/null 2>&1; then
            log_info_color "Application is up"
            return 0
        fi
        sleep 1
    done

    log_error_color "Application did not respond within ${STARTUP_TIMEOUT}s"
    docker logs --tail 40 "$LOCAL_APP_CONTAINER" 2>&1
    return 1
}

# ----------------------------------------------------------------------------
# Endpoint resolution
# ----------------------------------------------------------------------------
stop_port_forward() {
    if [ -n "$PORT_FORWARD_PID" ]; then
        kill "$PORT_FORWARD_PID" >/dev/null 2>&1
        wait "$PORT_FORWARD_PID" 2>/dev/null
        PORT_FORWARD_PID=""
    fi
}

# Find a route to the app on kind, in descending order of fidelity. The first
# two options put no proxy in the request path, which matters here:
# port-forward funnels every connection through a single stream and would cap
# the very throughput the benchmark is trying to measure.
resolve_endpoint_kind() {
    local app_name="$1"
    local mapping host_port node_ip

    # 1. NodePort published on the host by the kind node container.
    mapping="$(docker port "${KIND_CLUSTER}-control-plane" "${NODE_PORT}/tcp" 2>/dev/null | head -1)"
    host_port="${mapping##*:}"
    if [ -n "$host_port" ]; then
        BENCH_TARGET_HOST="127.0.0.1"
        BENCH_TARGET_PORT="$host_port"
        log_info_color "Reaching the app over the kind host port mapping (${NODE_PORT} -> ${host_port})"
        return 0
    fi

    # 2. The kind node's address on the Docker bridge network, routable
    #    directly from the host on Linux/WSL. Covers a NodePort the cluster
    #    was not created with an extraPortMapping for.
    node_ip="$(kubectl get node "${KIND_CLUSTER}-control-plane" \
                -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)"
    if [ -n "$node_ip" ]; then
        local code
        code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
                 "http://${node_ip}:${NODE_PORT}/q/health/ready" 2>/dev/null)"
        if [ -z "$code" ] || [ "$code" = "000" ]; then
            # Non-Quarkus runtimes have no /q/health; any HTTP response at all
            # proves the port is routable.
            code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
                     "http://${node_ip}:${NODE_PORT}/" 2>/dev/null)"
        fi
        if [ -n "$code" ] && [ "$code" != "000" ]; then
            BENCH_TARGET_HOST="$node_ip"
            BENCH_TARGET_PORT="${NODE_PORT}"
            log_info_color "Reaching the app directly on the kind node IP (${node_ip}:${NODE_PORT})"
            return 0
        fi
    fi

    # 3. Last resort.
    log_warn_color "NodePort ${NODE_PORT} is neither published on the host nor reachable"
    log_warn_color "on the node IP. Falling back to 'kubectl port-forward', which proxies"
    log_warn_color "all traffic through a single stream and will cap measured throughput."
    log_warn_color "For accurate numbers, recreate the cluster so the port is mapped:"
    log_warn_color "  kind delete cluster --name ${KIND_CLUSTER}"

    stop_port_forward
    kubectl port-forward -n "$ARG_NAMESPACE" "svc/${app_name}" \
        "${KIND_HOST_PORT}:8080" >/dev/null 2>&1 &
    PORT_FORWARD_PID=$!
    sleep 3
    if ! kill -0 "$PORT_FORWARD_PID" 2>/dev/null; then
        log_error_color "port-forward failed to start"
        return 1
    fi
    BENCH_TARGET_HOST="127.0.0.1"
    BENCH_TARGET_PORT="${KIND_HOST_PORT}"
    return 0
}

# Sets BENCH_TARGET_HOST / BENCH_TARGET_PORT / BENCH_TARGET_URL for the app.
resolve_endpoint() {
    local runtime="$1" scenario="$2"
    local app_name="${runtime}-${scenario}"

    case "$PLATFORM" in
        local)
            BENCH_TARGET_HOST="localhost"
            BENCH_TARGET_PORT="${LOCAL_PORT}"
            ;;

        openshift)
            local route_host
            route_host="$(oc get route "$app_name" -n "$ARG_NAMESPACE" \
                            -o jsonpath='{.spec.host}' 2>/dev/null)"
            if [ -z "$route_host" ]; then
                log_error_color "No Route found for ${app_name} in ${ARG_NAMESPACE}"
                return 1
            fi
            BENCH_TARGET_HOST="$route_host"
            BENCH_TARGET_PORT="80"
            ;;

        kind)
            resolve_endpoint_kind "$app_name" || return 1
            ;;
    esac

    BENCH_TARGET_URL="http://${BENCH_TARGET_HOST}:${BENCH_TARGET_PORT}"
    # Port 80 is implicit in a URL and some tooling dislikes the explicit form.
    [ "$BENCH_TARGET_PORT" = "80" ] && BENCH_TARGET_URL="http://${BENCH_TARGET_HOST}"

    export BENCH_TARGET_HOST BENCH_TARGET_PORT BENCH_TARGET_URL
    log_info_color "Endpoint: ${BENCH_TARGET_URL}"
    return 0
}

# ----------------------------------------------------------------------------
# Post-deploy verification
#
# This is the `curl http://localhost:8080/q/metrics` smoke test, run against
# whichever endpoint the platform resolved to. Catching a broken metrics
# endpoint here saves a 20-minute load test that produces unusable data.
# ----------------------------------------------------------------------------
verify_endpoints() {
    local runtime="$1"

    if [ "$SKIP_VERIFY" = "true" ]; then
        log_warn_color "Skipping endpoint verification (--skip-verify)"
        return 0
    fi

    print_step "Verifying endpoints"

    local metrics_path code ok=0
    metrics_path="$(metrics_path_for "$runtime")"

    # The load test hammers /fruits, so that endpoint must work.
    log_info_color "GET ${BENCH_TARGET_URL}/fruits"
    local attempt
    for attempt in $(seq 1 30); do
        code="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "${BENCH_TARGET_URL}/fruits" 2>/dev/null)"
        [ "$code" = "200" ] && break
        sleep 2
    done
    if [ "$code" = "200" ]; then
        local count
        count="$(curl -s -m 10 "${BENCH_TARGET_URL}/fruits" | jq 'length' 2>/dev/null)"
        log_info_color "  HTTP 200 - ${count:-?} fruits returned"
    else
        log_error_color "  /fruits returned HTTP ${code:-no response}"
        ok=1
    fi

    # Metrics endpoint: /q/metrics for Quarkus, /actuator/prometheus for Spring.
    log_info_color "GET ${BENCH_TARGET_URL}${metrics_path}"
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "${BENCH_TARGET_URL}${metrics_path}" 2>/dev/null)"
    if [ "$code" = "200" ]; then
        local lines
        lines="$(curl -s -m 10 "${BENCH_TARGET_URL}${metrics_path}" | wc -l)"
        log_info_color "  HTTP 200 - ${lines} lines of Prometheus metrics"
    else
        log_error_color "  ${metrics_path} returned HTTP ${code:-no response}"
        ok=1
    fi

    if [ "$ok" -ne 0 ]; then
        log_error_color "Endpoint verification failed - not running the tests."
        log_error_color "Re-run with --skip-verify to proceed anyway."
        return 1
    fi

    log_info_color "Endpoints verified"
    return 0
}

# ----------------------------------------------------------------------------
# Kruize integration (optional)
#
# If a Kruize install is reachable, each benchmarked deployment is registered
# as a monitoring experiment before the load starts, and resource
# recommendations are pulled once it finishes.
#
# This is strictly best-effort: every failure downgrades to a warning and the
# benchmark carries on. A missing or broken Kruize must never fail a run.
#
# Detection runs on kind and OpenShift alike. On a cluster without the
# openshift-tuning namespace (the normal kind case) it simply reports that
# Kruize was not found and moves on.
# ----------------------------------------------------------------------------

# Turn a runtime/scenario pair into a Kruize-safe experiment name,
# e.g. quarkus3-jvm + ootb -> monitor_quarkus3_jvm_ootb
kruize_experiment_name() {
    local runtime="$1" scenario="$2"

    if [ -n "$ARG_KRUIZE_EXPERIMENT" ]; then
        echo "$ARG_KRUIZE_EXPERIMENT"
        return
    fi
    echo "monitor_$(echo "${runtime}_${scenario}" | tr -c '[:alnum:]_' '_' | sed 's/_*$//')"
}

# Kruize expects measurement_duration like "15min". Convert the load duration,
# rounding up to whole minutes with a floor of 1.
kruize_measurement_duration() {
    local secs mins
    secs="$(duration_to_seconds "${LOAD_TEST_DURATION}")"
    [[ "$secs" =~ ^[0-9]+$ ]] || secs=0
    mins=$(( (secs + 59) / 60 ))
    [ "$mins" -lt 1 ] && mins=1
    echo "${mins}min"
}

# Locate Kruize and confirm its API answers. Sets KRUIZE_ACTIVE / KRUIZE_ENDPOINT.
kruize_detect() {
    KRUIZE_ACTIVE="false"

    if [ "$SKIP_KRUIZE" = "true" ]; then
        log_info_color "Kruize integration disabled (--no-kruize)"
        return 0
    fi
    if [ "$PLATFORM" = "local" ]; then
        return 0
    fi

    print_step "Checking for Kruize"

    local base=""

    # An explicit URL short-circuits discovery.
    if [ -n "$ARG_KRUIZE_URL" ]; then
        base="${ARG_KRUIZE_URL%/}"
        log_info_color "Using Kruize URL from --kruize-url: ${base}"
    else
        # 1. Namespace
        if ! "$KUBE_CLI" get namespace "$KRUIZE_NAMESPACE" >/dev/null 2>&1; then
            log_info_color "Namespace '${KRUIZE_NAMESPACE}' not found - skipping Kruize integration"
            return 0
        fi
        log_info_color "Namespace '${KRUIZE_NAMESPACE}' found"

        # 2. A running kruize pod
        local kruize_pods
        kruize_pods="$("$KUBE_CLI" get pods -n "$KRUIZE_NAMESPACE" \
                        --field-selector=status.phase=Running \
                        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
                       | grep -c '^kruize' || true)"
        if [ "${kruize_pods:-0}" -eq 0 ]; then
            log_warn_color "No running Kruize pods in '${KRUIZE_NAMESPACE}' - skipping Kruize integration"
            return 0
        fi
        log_info_color "Found ${kruize_pods} running Kruize pod(s)"

        # 3. The Route. Absent on a plain Kubernetes cluster, where the Route
        #    kind does not exist at all - hence --kruize-url as the escape hatch.
        local host
        host="$("$KUBE_CLI" get route "$KRUIZE_ROUTE_NAME" -n "$KRUIZE_NAMESPACE" \
                 -o jsonpath='{.spec.host}' 2>/dev/null)"
        if [ -z "$host" ]; then
            log_warn_color "No '${KRUIZE_ROUTE_NAME}' Route in '${KRUIZE_NAMESPACE}' - skipping Kruize integration"
            log_warn_color "  (pass --kruize-url http://host:port to target it directly)"
            return 0
        fi
        base="http://${host}"
        log_info_color "Kruize route: ${base}"
    fi

    # 4. The API actually answers
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 30 "${base}/listExperiments" 2>/dev/null)"
    if [ "$code" != "200" ]; then
        log_warn_color "GET ${base}/listExperiments returned HTTP ${code:-no response} - skipping Kruize integration"
        return 0
    fi
    log_info_color "GET ${base}/listExperiments - HTTP 200"

    KRUIZE_ENDPOINT="$base"
    KRUIZE_ACTIVE="true"
    log_info_color "Kruize integration enabled"
    return 0
}

# Register the deployment as a monitoring experiment.
kruize_create_experiment() {
    local runtime="$1" scenario="$2"
    [ "$KRUIZE_ACTIVE" = "true" ] || return 0

    local app_name exp image duration body response
    app_name="${runtime}-${scenario}"
    exp="$(kruize_experiment_name "$runtime" "$scenario")"
    image="$(image_for "$runtime")"
    duration="$(kruize_measurement_duration)"

    print_step "Kruize: creating experiment ${exp}"
    log_info_color "measurement_duration: ${duration} (from --duration ${LOAD_TEST_DURATION})"
    log_info_color "target: deployment/${app_name} in ${ARG_NAMESPACE}, container ${CONTAINER_NAME}"

    body=$(cat << EOF
[
  {
    "version": "v2.0",
    "experiment_name": "${exp}",
    "cluster_name": "${KRUIZE_CLUSTER_NAME:-default}",
    "performance_profile": "${KRUIZE_PERFORMANCE_PROFILE:-resource-optimization-local-monitoring}",
    "metadata_profile": "${KRUIZE_METADATA_PROFILE:-cluster-metadata-local-monitoring}",
    "mode": "monitor",
    "target_cluster": "local",
    "datasource": "${KRUIZE_DATASOURCE:-prometheus-1}",
    "kubernetes_objects": [
      {
        "type": "deployment",
        "name": "${app_name}",
        "namespace": "${ARG_NAMESPACE}",
        "containers": [
          {
            "container_image_name": "${image}",
            "container_name": "${CONTAINER_NAME}"
          }
        ]
      }
    ],
    "trial_settings": {
      "measurement_duration": "${duration}"
    },
    "recommendation_settings": {
      "threshold": "${KRUIZE_THRESHOLD:-0.1}"
    }
  }
]
EOF
)

    response="$(curl -s -m 60 -H 'Accept: application/json' -H 'Content-Type: application/json' \
                  -X POST --data "$body" "${KRUIZE_ENDPOINT}/createExperiment" 2>/dev/null)"

    local status message
    status="$(echo "$response"  | jq -r '.status  // empty' 2>/dev/null)"
    message="$(echo "$response" | jq -r '.message // empty' 2>/dev/null)"

    if [ "$status" = "SUCCESS" ]; then
        log_info_color "Experiment created: ${exp}"
    elif echo "$message" | grep -qi "already exists"; then
        # Re-running the same benchmark is normal; reuse the experiment.
        log_info_color "Experiment ${exp} already exists - reusing it"
    else
        log_warn_color "createExperiment did not succeed: ${message:-$response}"
        log_warn_color "Continuing without Kruize recommendations"
        KRUIZE_ACTIVE="false"
    fi
    return 0
}

# Render current vs recommended resources as a table.
kruize_print_comparison() {
    local file="$1"
    local ts

    ts="$(jq -r '.[0].kubernetes_objects[0].containers[0].recommendations.data
                 | if type == "object" then (keys | last) else empty end' "$file" 2>/dev/null)"

    if [ -z "$ts" ] || [ "$ts" = "null" ]; then
        log_warn_color "No recommendation data available yet."
        log_warn_color "Kruize needs enough Prometheus history to produce a recommendation;"
        log_warn_color "a short benchmark may not provide it. Re-run generateRecommendations later."
        jq -r '.[0].kubernetes_objects[0].containers[0].recommendations.notifications[]?.message
               | "  note: " + .' "$file" 2>/dev/null | sort -u
        return 0
    fi

    echo ""
    echo "Resource configuration (recommendation timestamp: ${ts})"
    echo ""
    {
        printf 'CONFIGURATION\tCPU REQUEST\tCPU LIMIT\tMEM REQUEST\tMEM LIMIT\n'
        jq -r --arg ts "$ts" '
          def cpu($v): if $v == null then "-" else (($v*1000)|round|tostring)+"m"  end;
          def mem($v): if $v == null then "-" else (($v/1048576)|round|tostring)+"Mi" end;
          def row($label; $cfg):
            [ $label,
              cpu($cfg.requests.cpu.amount),    cpu($cfg.limits.cpu.amount),
              mem($cfg.requests.memory.amount), mem($cfg.limits.memory.amount) ] | @tsv;
          .[0].kubernetes_objects[0].containers[0].recommendations.data[$ts] as $d
          | row("current (deployed)"; $d.current),
            ( $d.recommendation_terms | to_entries[] as $t
              | ($t.value.recommendation_engines // {}) | to_entries[] as $e
              | row($t.key + " / " + $e.key; $e.value.config) )
        ' "$file" 2>/dev/null
    } | column -t -s $'\t' | sed 's/^/  /'
    echo ""

    jq -r '.[0].kubernetes_objects[0].containers[0].recommendations.data[].recommendation_terms[]?
           .recommendation_engines[]?.pods_count // empty' "$file" 2>/dev/null | head -1 \
      | while read -r pods; do [ -n "$pods" ] && echo "  pods observed: ${pods}"; done
}

# Ask Kruize for recommendations and report them.
kruize_generate_recommendations() {
    local runtime="$1" scenario="$2"
    [ "$KRUIZE_ACTIVE" = "true" ] || return 0

    local exp code out_dir rec_file
    exp="$(kruize_experiment_name "$runtime" "$scenario")"
    out_dir="${SESSION_DIR}/${runtime}/${scenario}"
    rec_file="${out_dir}/kruize-recommendations.json"
    mkdir -p "$out_dir"

    print_step "Kruize: generating recommendations for ${exp}"

    code="$(curl -s -o /dev/null -w '%{http_code}' -m 120 -X POST \
             "${KRUIZE_ENDPOINT}/generateRecommendations?experiment_name=${exp}" 2>/dev/null)"
    if [ "$code" != "200" ] && [ "$code" != "201" ]; then
        log_warn_color "POST /generateRecommendations returned HTTP ${code:-no response}"
        return 0
    fi
    log_info_color "POST /generateRecommendations - HTTP ${code}"

    if ! curl -s -m 120 "${KRUIZE_ENDPOINT}/listRecommendations?experiment_name=${exp}" \
            -o "$rec_file" 2>/dev/null; then
        log_warn_color "Could not fetch recommendations"
        return 0
    fi
    if ! jq empty "$rec_file" 2>/dev/null; then
        log_warn_color "Recommendation response was not valid JSON; raw output kept at ${rec_file}"
        return 0
    fi

    echo ""
    echo "----------------------- Kruize recommendations (JSON) -----------------------"
    jq '.' "$rec_file"
    echo "-----------------------------------------------------------------------------"

    kruize_print_comparison "$rec_file"

    log_info_color "Recommendations saved: ${rec_file}"
    return 0
}

# ----------------------------------------------------------------------------
# Test execution
# ----------------------------------------------------------------------------
init_result_file() {
    local file="$1" runtime="$2" scenario="$3" iteration="$4"

    mkdir -p "$(dirname "$file")"
    cat > "$file" << EOF
{
  "metadata": {
    "runtime": "${runtime}",
    "scenario": "${scenario}",
    "iteration": ${iteration},
    "platform": "${PLATFORM}",
    "namespace": "${ARG_NAMESPACE}",
    "image": "$(image_for "$runtime")",
    "endpoint": "${BENCH_TARGET_URL}",
    "java_version": "${JAVA_VERSION}",
    "quarkus_version": "${QUARKUS_VERSION}",
    "spring_boot_version": "${SPRING_BOOT_VERSION}",
    "java_opts": "$(java_opts_for "$scenario")",
    "cpu_request": "${CPU_REQ}",
    "cpu_limit": "${CPU_LIM}",
    "memory_request": "${MEM_REQ}",
    "memory_limit": "${MEM_LIM}",
    "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  },
  "tests": {}
}
EOF
}

run_single_test() {
    local test_name="$1" runtime="$2" scenario="$3" result_file="$4"
    local test_script="${SCRIPT_DIR}/scripts/${test_name}.sh"

    if [ ! -f "$test_script" ]; then
        log_error_color "Unknown test '${test_name}' (no such script: ${test_script})"
        return 1
    fi

    log_info_color "--- ${test_name} ---"

    # The load duration is passed as a 4th positional argument as well as an
    # environment variable. The argument is the explicit contract; the env
    # vars carry the rest of the load profile and the cluster/endpoint
    # details, which is what makes the test scripts platform-agnostic.
    # Scripts that do not take a duration (measure-startup, measure-memory)
    # simply ignore the extra argument.
    KUBE_CLI="$KUBE_CLI" \
    BENCH_PLATFORM="$PLATFORM" \
    BENCH_NAMESPACE="$ARG_NAMESPACE" \
    BENCH_TARGET_HOST="$BENCH_TARGET_HOST" \
    BENCH_TARGET_PORT="$BENCH_TARGET_PORT" \
    BENCH_TARGET_URL="$BENCH_TARGET_URL" \
    BENCH_LOAD_DURATION="$LOAD_TEST_DURATION" \
    BENCH_LOAD_WARMUP="$LOAD_TEST_WARMUP" \
    BENCH_LOAD_CONNECTIONS="$LOAD_TEST_CONNECTIONS" \
    BENCH_LOAD_THREADS="$LOAD_TEST_THREADS" \
        bash "$test_script" "$runtime" "$scenario" "$result_file" "$LOAD_TEST_DURATION"

    local rc=$?
    if [ $rc -ne 0 ]; then
        log_error_color "${test_name} failed (exit ${rc})"
        return 1
    fi
    return 0
}

# Restart the pod so the next iteration measures a genuinely cold start.
# Without this every iteration past the first would re-measure the same
# long-running pod and report an identical startup time.
restart_for_cold_start() {
    local runtime="$1" scenario="$2"
    local app_name="${runtime}-${scenario}"

    log_info_color "Restarting ${app_name} for a cold-start measurement..."
    "$KUBE_CLI" rollout restart "deployment/${app_name}" -n "$ARG_NAMESPACE" >/dev/null 2>&1
    if ! "$KUBE_CLI" rollout status "deployment/${app_name}" \
            -n "$ARG_NAMESPACE" --timeout="${DEPLOYMENT_TIMEOUT}s" >/dev/null 2>&1; then
        log_error_color "Restart of ${app_name} did not complete"
        return 1
    fi

    # A new pod invalidates any active port-forward, so re-resolve.
    resolve_endpoint "$runtime" "$scenario"
}

run_combination() {
    local runtime="$1" scenario="$2"
    local -a tests
    split_csv "$ARG_TESTS" tests

    local iteration
    for iteration in $(seq 1 "$ARG_ITERATIONS"); do
        print_step "${runtime}/${scenario} - iteration ${iteration} of ${ARG_ITERATIONS}"

        # measure-startup needs a cold pod each time it runs. The deployment
        # is already fresh for iteration 1.
        if [[ ",${ARG_TESTS}," == *",measure-startup,"* ]] \
           && [ "$iteration" -gt 1 ] && [ "$PLATFORM" != "local" ]; then
            restart_for_cold_start "$runtime" "$scenario" || true
        fi

        local result_file="${SESSION_DIR}/${runtime}/${scenario}/iteration-${iteration}.json"
        init_result_file "$result_file" "$runtime" "$scenario" "$iteration"

        local iteration_failed=0
        local test_name
        for test_name in "${tests[@]}"; do
            [ -z "$test_name" ] && continue
            TOTAL_RUNS=$(( TOTAL_RUNS + 1 ))
            if ! run_single_test "$test_name" "$runtime" "$scenario" "$result_file"; then
                FAILED_RUNS=$(( FAILED_RUNS + 1 ))
                iteration_failed=1
            fi
        done

        if [ "$iteration_failed" -eq 0 ]; then
            RUN_SUMMARY+=("OK    ${runtime}/${scenario} iteration ${iteration} -> ${result_file}")
        else
            RUN_SUMMARY+=("FAIL  ${runtime}/${scenario} iteration ${iteration} -> ${result_file}")
        fi

        log_info_color "Results: ${result_file}"
    done
}

# ----------------------------------------------------------------------------
# Cleanup
# ----------------------------------------------------------------------------
cleanup_app() {
    local runtime="$1" scenario="$2"
    local app_name="${runtime}-${scenario}"

    log_info_color "Removing ${app_name}..."
    case "$PLATFORM" in
        local)
            docker rm -f "$LOCAL_APP_CONTAINER" >/dev/null 2>&1
            ;;
        openshift)
            oc delete deployment,service,route,servicemonitor \
                -l "app=${app_name}" -n "$ARG_NAMESPACE" --ignore-not-found >/dev/null 2>&1
            ;;
        kind)
            kubectl delete deployment,service \
                -l "app=${app_name}" -n "$ARG_NAMESPACE" --ignore-not-found >/dev/null 2>&1
            ;;
    esac
}

cleanup_postgres() {
    if [ "$KEEP_POSTGRES" = "true" ]; then
        log_info_color "Keeping PostgreSQL running (--keep-postgres)"
        return 0
    fi

    log_info_color "Removing PostgreSQL..."
    if [ "$PLATFORM" = "local" ]; then
        docker rm -f "$LOCAL_PG_CONTAINER" >/dev/null 2>&1
        docker network rm "$LOCAL_NETWORK" >/dev/null 2>&1
    else
        "$KUBE_CLI" delete deployment,service -l app=postgresql \
            -n "$ARG_NAMESPACE" --ignore-not-found >/dev/null 2>&1
        "$KUBE_CLI" delete configmap postgres-initdb \
            -n "$ARG_NAMESPACE" --ignore-not-found >/dev/null 2>&1
    fi
}

cleanup_everything() {
    print_step "Cleaning up"

    # Never delete from whatever cluster happens to be selected.
    use_platform_context || {
        log_error_color "Refusing to clean up: cannot select the kind context"
        return 1
    }

    local -a runtimes scenarios
    split_csv "$ARG_RUNTIMES" runtimes
    split_csv "$ARG_SCENARIOS" scenarios

    local runtime scenario
    for runtime in "${runtimes[@]}"; do
        for scenario in "${scenarios[@]}"; do
            [ -z "$runtime" ] && continue
            [ -z "$scenario" ] && continue
            cleanup_app "$runtime" "$scenario"
        done
    done

    cleanup_postgres
    stop_port_forward
    log_info_color "Cleanup complete"
}

# Always release the port-forward, however the script exits.
on_exit() {
    stop_port_forward
}
trap on_exit EXIT INT TERM

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
print_summary() {
    print_step "Summary"

    echo "Platform:    ${PLATFORM}"
    echo "Namespace:   ${ARG_NAMESPACE}"
    echo "Scenarios:   ${ARG_SCENARIOS}"
    echo "Runtimes:    ${ARG_RUNTIMES}"
    echo "Tests:       ${ARG_TESTS}"
    echo "Iterations:  ${ARG_ITERATIONS}"
    echo "Results:     ${SESSION_DIR}"
    echo ""

    local line
    for line in "${RUN_SUMMARY[@]}"; do
        echo "  ${line}"
    done
    echo ""

    # Throughput table, when load tests ran and produced parseable output.
    if [[ ",${ARG_TESTS}," == *",run-load-test,"* ]]; then
        local files
        files="$(find "$SESSION_DIR" -name 'iteration-*.json' 2>/dev/null | sort)"
        if [ -n "$files" ]; then
            echo "Load test results:"
            printf "  %-14s %-9s %-5s %12s %10s %10s %10s %8s\n" \
                   "RUNTIME" "SCENARIO" "ITER" "REQ/S" "MEAN ms" "P90 ms" "P99 ms" "ERRORS"
            local f
            for f in $files; do
                jq -r '
                  select(.tests.load_test != null) |
                  [ .metadata.runtime, .metadata.scenario, (.metadata.iteration|tostring),
                    (.tests.load_test.requests_per_sec|tostring),
                    (.tests.load_test.latency_mean_ms|tostring),
                    (.tests.load_test.latency_p90_ms|tostring),
                    (.tests.load_test.latency_p99_ms|tostring),
                    (.tests.load_test.errors|tostring) ] | @tsv' "$f" 2>/dev/null |
                while IFS=$'\t' read -r rt sc it rps mean p90 p99 err; do
                    printf "  %-14s %-9s %-5s %12s %10s %10s %10s %8s\n" \
                           "$rt" "$sc" "$it" "$rps" "$mean" "$p90" "$p99" "$err"
                done
            done
            echo ""
        fi
    fi

    if [ "$FAILED_RUNS" -gt 0 ]; then
        log_error_color "${FAILED_RUNS} of ${TOTAL_RUNS} test executions failed"
    else
        log_info_color "All ${TOTAL_RUNS} test executions succeeded"
    fi

    if [ "$DO_CLEANUP" = "false" ]; then
        echo ""
        log_info_color "Deployment left running (--no-cleanup). To inspect it:"
        case "$PLATFORM" in
            local)
                echo "  docker logs -f ${LOCAL_APP_CONTAINER}"
                echo "  curl ${BENCH_TARGET_URL}/q/metrics"
                ;;
            *)
                echo "  ${KUBE_CLI} get pods -n ${ARG_NAMESPACE}"
                echo "  ${KUBE_CLI} logs -f deployment/<runtime>-<scenario> -n ${ARG_NAMESPACE}"
                echo "  curl ${BENCH_TARGET_URL}/q/metrics"
                ;;
        esac
        echo ""
        echo "  To tear it down later: $0 --platform ${PLATFORM} --cleanup-only"
    fi
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
    parse_args "$@"

    echo "========================================================================"
    echo "  Quarkus / Spring Performance Benchmark Runner"
    echo "========================================================================"

    detect_platform

    if [ "$CLEANUP_ONLY" = "true" ]; then
        case "$PLATFORM" in
            kind)      KUBE_CLI="kubectl" ;;
            openshift) KUBE_CLI="oc" ;;
            local)     KUBE_CLI="" ;;
        esac
        cleanup_everything
        exit 0
    fi

    preflight

    local -a runtimes scenarios
    split_csv "$ARG_RUNTIMES" runtimes
    split_csv "$ARG_SCENARIOS" scenarios

    SESSION_DIR="${ARG_RESULTS_DIR}/session-$(date +%Y%m%d-%H%M%S)"

    echo ""
    echo "Platform:    ${PLATFORM}"
    echo "Namespace:   ${ARG_NAMESPACE}"
    echo "Scenarios:   ${ARG_SCENARIOS}"
    echo "Runtimes:    ${ARG_RUNTIMES}"
    echo "Tests:       ${ARG_TESTS}"
    echo "Iterations:  ${ARG_ITERATIONS}"
    echo "Load:        ${LOAD_TEST_DURATION} @ ${LOAD_TEST_CONNECTIONS} connections, ${LOAD_TEST_THREADS} threads (warmup ${LOAD_TEST_WARMUP})"
    echo "Cleanup:     ${DO_CLEANUP}"
    echo "Results:     ${SESSION_DIR}"

    if [ "$DRY_RUN" = "true" ]; then
        print_step "Dry run - nothing will be deployed or executed"
        local runtime scenario iteration test_name
        local -a tests
        split_csv "$ARG_TESTS" tests
        for scenario in "${scenarios[@]}"; do
            for runtime in "${runtimes[@]}"; do
                echo "  deploy ${runtime}-${scenario} (image: $(image_for "$runtime"))"
                for iteration in $(seq 1 "$ARG_ITERATIONS"); do
                    for test_name in "${tests[@]}"; do
                        echo "    iteration ${iteration}: scripts/${test_name}.sh ${runtime} ${scenario}"
                    done
                done
                [ "$DO_CLEANUP" = "true" ] && echo "  cleanup ${runtime}-${scenario}"
            done
        done
        exit 0
    fi

    mkdir -p "$SESSION_DIR"

    # Cluster-level setup
    if [ "$PLATFORM" != "local" ] && [ "$SKIP_DEPLOY" != "true" ]; then
        if [ "$PLATFORM" = "kind" ]; then
            ensure_kind_cluster || exit 1
        fi
        use_platform_context || exit 1
        ensure_namespace || exit 1
        deploy_postgres  || exit 1
    elif [ "$PLATFORM" != "local" ]; then
        # --skip-deploy still needs the CLI pointed at the right cluster.
        use_platform_context || exit 1
    fi

    # Optional: resource recommendations. Best-effort, never fatal.
    kruize_detect

    local scenario runtime
    for scenario in "${scenarios[@]}"; do
        [ -z "$scenario" ] && continue
        for runtime in "${runtimes[@]}"; do
            [ -z "$runtime" ] && continue

            resources_for "$scenario"

            if [ "$SKIP_DEPLOY" != "true" ]; then
                if [ "$PLATFORM" = "local" ]; then
                    if ! deploy_local "$runtime" "$scenario"; then
                        log_error_color "Skipping ${runtime}/${scenario}: deployment failed"
                        FAILED_RUNS=$(( FAILED_RUNS + 1 ))
                        RUN_SUMMARY+=("FAIL  ${runtime}/${scenario} - deployment failed")
                        continue
                    fi
                elif ! deploy_app "$runtime" "$scenario"; then
                    log_error_color "Skipping ${runtime}/${scenario}: deployment failed"
                    FAILED_RUNS=$(( FAILED_RUNS + 1 ))
                    RUN_SUMMARY+=("FAIL  ${runtime}/${scenario} - deployment failed")
                    continue
                fi
            else
                log_info_color "Skipping deployment of ${runtime}-${scenario} (--skip-deploy)"
            fi

            if ! resolve_endpoint "$runtime" "$scenario"; then
                FAILED_RUNS=$(( FAILED_RUNS + 1 ))
                RUN_SUMMARY+=("FAIL  ${runtime}/${scenario} - endpoint not resolvable")
                continue
            fi

            if ! verify_endpoints "$runtime"; then
                FAILED_RUNS=$(( FAILED_RUNS + 1 ))
                RUN_SUMMARY+=("FAIL  ${runtime}/${scenario} - endpoint verification failed")
                continue
            fi

            # Register the experiment before the load starts, so Kruize's
            # measurement window covers the benchmark itself.
            kruize_create_experiment "$runtime" "$scenario"

            run_combination "$runtime" "$scenario"

            # ...and collect recommendations once the load has finished.
            kruize_generate_recommendations "$runtime" "$scenario"

            if [ "$DO_CLEANUP" = "true" ]; then
                cleanup_app "$runtime" "$scenario"
                stop_port_forward
            fi
        done
    done

    if [ "$DO_CLEANUP" = "true" ]; then
        cleanup_postgres
    fi

    print_summary

    [ "$FAILED_RUNS" -gt 0 ] && exit 1
    exit 0
}

main "$@"

# Made with Bob

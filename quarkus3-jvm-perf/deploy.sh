#!/usr/bin/env bash
# =============================================================================
# deploy.sh — Run the chaos-lab demos on a kind or OpenShift cluster
#
# Images are ALWAYS built from source in this repository. Nothing is pulled
# from quay.io or any other external registry:
#   kind      -> docker build  + kind load docker-image
#   openshift -> oc binary build (Docker strategy) into the cluster's own
#                internal image registry
#
# USAGE
#   ./deploy.sh <kind|openshift> <demo1|demo2> [options]
#   ./deploy.sh <kind|openshift> --delete
#   ./deploy.sh --help
#
# DEMOS
#   demo1   ShopFast Pricing Quote API — memory-leak incident.
#           An unbounded quote cache drives heap past the 80% threshold in
#           well under two minutes, firing the Prometheus alert
#           QuarkusPerfHighHeapUsage. This is the Causa incident demo.
#
#   demo2   quarkus3-jvm perf benchmark — Hyperfoil load generation.
#           Deploys the fruits benchmark and drives it with Hyperfoil,
#           writing a results JSON under results/.
#
# OPTIONS
#   --skip-build          Reuse the existing local image instead of rebuilding
#   --delete              Tear down (kind: delete cluster, openshift: delete ns)
#   --no-wait             Deploy only; skip the ramp watch / load test
#   --connections <n>     demo2: Hyperfoil concurrent connections
#   --duration <time>     demo2: measured load duration (e.g. 60s)
#   --warmup <time>       demo2: warmup duration
#   -h, --help            Show this help
#
# ENVIRONMENT
#   NAMESPACE     Kubernetes/OpenShift namespace   (default quarkus3-jvm-perf)
#   CLUSTER_NAME  kind cluster name                (default quarkus3-jvm-perf)
#   HOST_PORT     host port for the kind NodePort  (default 8090)
#
# EXAMPLES
#   ./deploy.sh kind demo1
#   ./deploy.sh kind demo2 --skip-build --connections 50 --duration 60s
#   ./deploy.sh openshift demo1
#   ./deploy.sh kind --delete
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# shellcheck source=/dev/null
[ -f config.env ] && source config.env

NAMESPACE="${NAMESPACE:-quarkus3-jvm-perf}"
CLUSTER_NAME="${CLUSTER_NAME:-quarkus3-jvm-perf}"
# Host port the kind node publishes NodePort 30080 on (demo2).
# 8090 avoids two known conflicts: the sibling quarkus-perf kind cluster binds
# 8080, and 8081 is Quarkus's default @QuarkusTest port, so a cluster squatting
# there breaks `./mvnw test`.
HOST_PORT="${HOST_PORT:-8090}"

PLATFORM=""
DEMO=""
SKIP_BUILD="false"
DELETE="false"
NO_WAIT="false"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
print_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }
print_step() {
    echo ""
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}"
}

usage() { sed -n '2,48p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ── Arguments ────────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        kind|openshift) PLATFORM="$1"; shift ;;
        demo1|demo2)    DEMO="$1"; shift ;;
        --skip-build)   SKIP_BUILD="true"; shift ;;
        --delete)       DELETE="true"; shift ;;
        --no-wait)      NO_WAIT="true"; shift ;;
        --load-test)    DEMO="demo2"; shift ;;   # backwards compatible alias
        --connections)  export LOAD_TEST_CONNECTIONS="$2"; shift 2 ;;
        --duration)     export LOAD_TEST_DURATION="$2"; shift 2 ;;
        --warmup)       export LOAD_TEST_WARMUP="$2"; shift 2 ;;
        -h|--help)      usage 0 ;;
        *) print_error "Unknown option: $1"; echo ""; usage 1 ;;
    esac
done

if [ -z "${PLATFORM}" ]; then
    print_error "Platform required: kind or openshift"
    echo ""; usage 1
fi
if [ "${DELETE}" = "false" ] && [ -z "${DEMO}" ]; then
    print_error "Demo required: demo1 (memory leak) or demo2 (load generation)"
    echo ""; usage 1
fi

# ── Platform bindings ────────────────────────────────────────────────────────
if [ "${PLATFORM}" = "kind" ]; then
    KUBECTL="kubectl"
else
    KUBECTL="oc"
fi

# ── Demo bindings ────────────────────────────────────────────────────────────
# Each demo pins its own Dockerfile, image, manifests and Deployment name.
if [ "${DEMO}" = "demo1" ]; then
    APP_NAME="quarkus-perf"
    IMAGE_NAME="shopfast/pricing-quote"
    IMAGE_TAG="1.0.0"
    DOCKERFILE="src/main/docker/Dockerfile.jvm"
    APP_MANIFESTS=(k8s/deployment.yaml k8s/service.yaml)
    DEMO_LABEL="ShopFast Pricing Quote API — memory-leak incident"
elif [ "${DEMO}" = "demo2" ]; then
    APP_NAME="quarkus3-jvm-perf"
    IMAGE_NAME="quarkus3-jvm-perf"
    IMAGE_TAG="1.0.0"
    DOCKERFILE="Dockerfile"
    if [ "${PLATFORM}" = "kind" ]; then
        APP_MANIFESTS=(manifests/deploy-kind.yaml)
    else
        APP_MANIFESTS=(manifests/deploy.yaml)
    fi
    DEMO_LABEL="quarkus3-jvm benchmark — Hyperfoil load generation"
fi
LOCAL_IMAGE="${IMAGE_NAME}:${IMAGE_TAG}"
# Set by build_image(): what the manifests should actually reference.
DEPLOY_IMAGE="${LOCAL_IMAGE}"

check_prerequisites() {
    print_step "Checking Prerequisites"
    local missing=() tools=("${KUBECTL}")
    [ "${PLATFORM}" = "kind" ] && tools+=(kind docker)
    [ "${SKIP_BUILD}" = "false" ] && [ "${PLATFORM}" = "kind" ] && tools+=(docker)
    [ "${DEMO}" = "demo2" ] && tools+=(jbang jq)
    [ "${DEMO}" = "demo1" ] && tools+=(jq)

    for t in "${tools[@]}"; do
        command -v "$t" &> /dev/null || missing+=("$t")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        print_error "Missing required tools: ${missing[*]}"
        exit 1
    fi

    if [ "${PLATFORM}" = "openshift" ] && ! oc whoami &> /dev/null; then
        print_error "Not logged in to OpenShift. Run 'oc login' first."
        exit 1
    fi
    print_success "All prerequisites met"
}

delete_all() {
    print_step "Tearing Down"
    if [ "${PLATFORM}" = "kind" ]; then
        if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
            kind delete cluster --name "${CLUSTER_NAME}"
            print_success "kind cluster ${CLUSTER_NAME} deleted"
        else
            print_info "kind cluster ${CLUSTER_NAME} does not exist"
        fi
    else
        oc delete namespace "${NAMESPACE}" --ignore-not-found=true
        print_success "Namespace ${NAMESPACE} deleted"
    fi
}

ensure_cluster() {
    print_step "Step 1: Cluster and Namespace"
    if [ "${PLATFORM}" = "kind" ]; then
        if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
            print_info "Cluster ${CLUSTER_NAME} already exists, reusing it"
        else
            # Fail early and readably instead of letting docker report
            # "Bind for 127.0.0.1:PORT failed: port is already allocated".
            if (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) \
                 | grep -q "127.0.0.1:${HOST_PORT}[[:space:]]"; then
                print_error "Host port ${HOST_PORT} is already in use."
                print_error "Free it, or choose another: HOST_PORT=9099 $0 ${PLATFORM} ${DEMO}"
                exit 1
            fi
            print_info "Creating cluster ${CLUSTER_NAME}..."
            sed "s|hostPort: 8090|hostPort: ${HOST_PORT}|" manifests/kind-cluster.yaml \
                | kind create cluster --config -
            print_success "Cluster ${CLUSTER_NAME} created"
        fi
        kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null
    fi

    ${KUBECTL} get namespace "${NAMESPACE}" &>/dev/null \
        || ${KUBECTL} create namespace "${NAMESPACE}" >/dev/null
    print_success "Namespace ${NAMESPACE} ready"
}

# Builds the image from source. Never pulls an application image from an
# external registry.
build_image() {
    print_step "Step 2: Building Image from Source (${DOCKERFILE})"

    if [ "${PLATFORM}" = "kind" ]; then
        if [ "${SKIP_BUILD}" = "true" ]; then
            print_info "--skip-build set, reusing ${LOCAL_IMAGE}"
            docker image inspect "${LOCAL_IMAGE}" &>/dev/null || {
                print_error "Image ${LOCAL_IMAGE} not found locally - drop --skip-build"
                exit 1; }
        else
            docker build -f "${DOCKERFILE}" -t "${LOCAL_IMAGE}" .
            print_success "Built ${LOCAL_IMAGE}"
        fi
        print_info "Side-loading ${LOCAL_IMAGE} into cluster ${CLUSTER_NAME}..."
        kind load docker-image "${LOCAL_IMAGE}" --name "${CLUSTER_NAME}"
        DEPLOY_IMAGE="${LOCAL_IMAGE}"
    else
        # OpenShift: build inside the cluster with a binary Docker-strategy
        # build, so the image lands in the cluster's internal registry and is
        # never fetched from an external one.
        local bc="${APP_NAME}-build"
        if [ "${SKIP_BUILD}" = "true" ]; then
            print_info "--skip-build set, reusing existing ImageStream ${APP_NAME}"
        else
            if ! oc get buildconfig "${bc}" -n "${NAMESPACE}" &>/dev/null; then
                print_info "Creating binary BuildConfig ${bc}..."
                oc new-build --name "${bc}" --binary --strategy=docker \
                    -n "${NAMESPACE}" >/dev/null
                oc patch buildconfig "${bc}" -n "${NAMESPACE}" --type=json -p \
                    "[{\"op\":\"replace\",\"path\":\"/spec/strategy/dockerStrategy/dockerfilePath\",\"value\":\"${DOCKERFILE}\"},
                      {\"op\":\"replace\",\"path\":\"/spec/output/to/name\",\"value\":\"${APP_NAME}:${IMAGE_TAG}\"}]" >/dev/null
            fi
            print_info "Starting in-cluster build from source (this takes a few minutes)..."
            oc start-build "${bc}" --from-dir=. --follow -n "${NAMESPACE}"
        fi
        DEPLOY_IMAGE="image-registry.openshift-image-registry.svc:5000/${NAMESPACE}/${APP_NAME}:${IMAGE_TAG}"
        print_success "Image available in-cluster: ${DEPLOY_IMAGE}"
    fi
}

deploy_postgresql() {
    print_step "Step 3: Deploying PostgreSQL"
    ${KUBECTL} create configmap postgres-initdb -n "${NAMESPACE}" \
        --from-file=create-postgres-data.sql=create-postgres-data.sql \
        --dry-run=client -o yaml | ${KUBECTL} apply -f - >/dev/null
    ${KUBECTL} apply -f manifests/postgresql.yaml >/dev/null
    print_info "Waiting for PostgreSQL..."
    ${KUBECTL} wait --for=condition=available --timeout=300s \
        deployment/postgresql -n "${NAMESPACE}" >/dev/null
    print_success "PostgreSQL ready"
}

# The two demos deploy separate workloads into one namespace. Leaving the other
# one running skews results badly: demo1 leaks at ~50 req/s and starves demo2's
# benchmark pod of node CPU (measured: 19 req/s and 6 connection errors instead
# of a clean run). Scale the other demo to zero rather than silently competing.
scale_down_other_demo() {
    local other
    [ "${DEMO}" = "demo1" ] && other="quarkus3-jvm-perf" || other="quarkus-perf"
    if ${KUBECTL} get deployment "${other}" -n "${NAMESPACE}" &>/dev/null; then
        print_info "Scaling down the other demo's deployment (${other}) to free node CPU"
        ${KUBECTL} scale deployment "${other}" -n "${NAMESPACE}" --replicas=0 >/dev/null
    fi
}

deploy_app() {
    print_step "Step 4: Deploying ${APP_NAME}"
    scale_down_other_demo

    # Record whether the Deployment already exists BEFORE applying: a redeploy
    # of a rebuilt image under an unchanged tag needs an explicit restart,
    # whereas restarting a first deploy spawns a second ReplicaSet while the
    # first pod is still starting and makes `rollout status` time out.
    local app_existed="false"
    ${KUBECTL} get deployment "${APP_NAME}" -n "${NAMESPACE}" &>/dev/null && app_existed="true"

    local f
    for f in "${APP_MANIFESTS[@]}"; do
        sed -e "s|image: ${LOCAL_IMAGE}|image: ${DEPLOY_IMAGE}|" \
            -e "s|namespace: quarkus3-jvm-perf|namespace: ${NAMESPACE}|" \
            "$f" | ${KUBECTL} apply -f - >/dev/null
        print_info "Applied $f"
    done

    if [ "${app_existed}" = "true" ]; then
        print_info "Existing deployment found, restarting to pick up the image"
        ${KUBECTL} rollout restart "deployment/${APP_NAME}" -n "${NAMESPACE}" >/dev/null
    fi

    if ! ${KUBECTL} rollout status "deployment/${APP_NAME}" -n "${NAMESPACE}" --timeout=300s; then
        print_error "Deployment did not become ready. Recent logs:"
        ${KUBECTL} logs "deployment/${APP_NAME}" -n "${NAMESPACE}" --tail=50 || true
        exit 1
    fi
    print_success "${APP_NAME} ready"
}

# Applies the Prometheus alert rule when the operator CRDs are present.
apply_monitoring() {
    local rule="$1"
    if ${KUBECTL} get crd prometheusrules.monitoring.coreos.com &>/dev/null; then
        ${KUBECTL} apply -f "${rule}" >/dev/null
        print_success "Applied ${rule}"
    else
        print_warning "PrometheusRule CRD not found — skipping ${rule}."
        print_warning "Install the operator to get the alert:"
        print_warning "  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts"
        print_warning "  helm install kps prometheus-community/kube-prometheus-stack -n monitoring --create-namespace"
    fi
}

# ── demo1: watch heap climb until the alert threshold is crossed ─────────────
run_demo1() {
    apply_monitoring k8s/prometheus-rule.yaml

    if [ "${NO_WAIT}" = "true" ]; then
        print_info "--no-wait set; skipping the ramp watch"
        return 0
    fi

    print_step "Step 5: Reproducing the Memory Leak"
    ${KUBECTL} port-forward -n "${NAMESPACE}" "svc/${APP_NAME}" 8080:8080 >/tmp/deploy-pf.log 2>&1 &
    local pf=$!
    # shellcheck disable=SC2064
    trap "kill ${pf} 2>/dev/null || true" RETURN

    local i
    for i in $(seq 1 30); do
        curl -sf --max-time 3 http://127.0.0.1:8080/demo/status >/dev/null 2>&1 && break
        sleep 2
    done

    local start elapsed status pct
    start=$(date +%s)
    printf "  %8s  %8s  %10s  %s\n" "elapsed" "heap" "cache" "state"
    while :; do
        elapsed=$(( $(date +%s) - start ))
        status=$(curl -s --max-time 5 http://127.0.0.1:8080/demo/status) || {
            print_error "Lost contact with the application"; break; }
        pct=$(echo "$status" | jq -r '.heapUsedPct' | tr -d '%')
        printf "  %7ss  %7s%%  %10s  %s\n" "$elapsed" "$pct" \
            "$(echo "$status" | jq -r '.cacheEntries')" \
            "$(echo "$status" | jq -r 'if .ticksSkippedBySafetyBrake > 0 then "safety brake engaged" else "leaking" end')"
        if awk -v p="$pct" 'BEGIN{exit !(p>=80)}'; then
            echo ""
            print_success "Heap crossed 80% after ${elapsed}s — alert condition met"
            print_info "QuarkusPerfHighHeapUsage has for:1m, so it fires ~60s later"
            break
        fi
        [ "$elapsed" -gt 300 ] && { print_warning "Still below 80% after ${elapsed}s"; break; }
        sleep 5
    done

    echo ""
    echo "  Reconnect:  ${KUBECTL} port-forward -n ${NAMESPACE} svc/${APP_NAME} 8080:8080"
    echo "  Status:     curl -s localhost:8080/demo/status | jq"
    echo "  Metrics:    curl -s localhost:8080/q/metrics | grep pricing_quote"
    echo "  Replay:     curl -XPOST localhost:8080/demo/reset"
}

# ── demo2: Hyperfoil load generation ────────────────────────────────────────
run_demo2() {
    apply_monitoring manifests/monitoring.yaml

    if [ "${PLATFORM}" = "kind" ]; then
        TARGET_HOST="127.0.0.1"; TARGET_PORT="${HOST_PORT}"
    else
        TARGET_HOST="$(oc get route "${APP_NAME}" -n "${NAMESPACE}" -o jsonpath='{.spec.host}')"
        TARGET_PORT="80"
        [ -z "${TARGET_HOST}" ] && { print_error "Could not resolve Route host"; exit 1; }
    fi
    export TARGET_HOST TARGET_PORT

    print_step "Step 5: Verifying http://${TARGET_HOST}:${TARGET_PORT}"
    local i
    for i in $(seq 1 60); do
        if curl -sf "http://${TARGET_HOST}:${TARGET_PORT}/q/health/ready" >/dev/null 2>&1; then
            print_success "Serving on http://${TARGET_HOST}:${TARGET_PORT}"
            break
        fi
        [ "$i" -eq 60 ] && { print_error "No response after 120s"; exit 1; }
        sleep 2
    done

    if [ "${NO_WAIT}" = "true" ]; then
        print_info "--no-wait set; skipping load generation"
        return 0
    fi

    print_step "Step 6: Load Generation"
    mkdir -p results
    local result_file
    result_file="results/${PLATFORM}-${APP_NAME}-$(date +%Y%m%d-%H%M%S).json"
    cat > "${result_file}" <<EOF
{
  "runtime": "quarkus3-jvm",
  "scenario": "ootb",
  "platform": "${PLATFORM}",
  "namespace": "${NAMESPACE}",
  "image": "${DEPLOY_IMAGE}",
  "timestamp": "$(date -Iseconds)",
  "tests": {}
}
EOF
    print_info "connections=${LOAD_TEST_CONNECTIONS} duration=${LOAD_TEST_DURATION} warmup=${LOAD_TEST_WARMUP}"
    ./scripts/run-load-test.sh quarkus3-jvm ootb "${result_file}"
    echo ""
    print_success "Results: ${result_file}"
    jq '.tests.load_test | {requests_total, requests_per_sec, latency_p99_ms, errors}' \
        "${result_file}" 2>/dev/null || true
}

main() {
    echo "========================================================================"
    if [ "${DELETE}" = "true" ]; then
        echo "  chaos-lab — Teardown (${PLATFORM})"
    else
        echo "  chaos-lab — ${DEMO} on ${PLATFORM}"
        echo "  ${DEMO_LABEL}"
    fi
    echo "========================================================================"

    if [ "${DELETE}" = "true" ]; then
        check_prerequisites
        delete_all
        exit 0
    fi

    check_prerequisites
    ensure_cluster
    build_image
    deploy_postgresql
    deploy_app

    if [ "${DEMO}" = "demo1" ]; then run_demo1; else run_demo2; fi

    echo ""
    echo "========================================================================"
    print_success "${DEMO} complete"
    echo "========================================================================"
    echo "  Tear down:  $0 ${PLATFORM} --delete"
    echo ""
}

main "$@"

# Made with Bob

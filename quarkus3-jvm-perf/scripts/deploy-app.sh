#!/bin/bash
################################################################################
# Application Deployment Script
#
# Deploys the benchmark application and its PostgreSQL database to Kind /
# vanilla Kubernetes or to OpenShift, then prints the application endpoint.
#
# The shared manifests (manifests/app-template.yaml, manifests/postgresql.yaml)
# use upstream API groups only and apply unchanged on both platforms.
# OpenShift-only extras in manifests/openshift/ (Route, ServiceMonitor) are
# applied only where the corresponding API exists.
################################################################################

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=./common-utils.sh
source "${SCRIPT_DIR}/common-utils.sh"

# Default configuration
RUNTIME="quarkus3-jvm"
SCENARIO="ootb"
NAMESPACE="${NAMESPACE:-quarkus-perf-benchmark}"
IMAGE=""
CONTAINER_NAME="app"
JAVA_OPTS=""
IMAGE_PULL_POLICY=""
DEPLOY_ROUTE="auto"
DEPLOY_SERVICEMONITOR="auto"
DEPLOY_POSTGRES="true"
WAIT_TIMEOUT="300"

# Default resource requests and limits
CPU_REQUEST="500m"
CPU_LIMIT="3000m"
MEMORY_REQUEST="512Mi"
MEMORY_LIMIT="2Gi"

usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Deploy the benchmark application and database to Kind / Kubernetes or OpenShift.

Options:
  --runtime RUNTIME      Runtime to deploy (default: ${RUNTIME})
                         Options: quarkus3-jvm, quarkus3-virtual, quarkus3-spring-compat,
                                  spring3-jvm, spring3-virtual, spring4-jvm, spring4-virtual
  --scenario SCENARIO    Deployment scenario (default: ${SCENARIO})
                          Common options: ootb (out-of-the-box), tuned (optimized)
                          Can be any custom name when using --java-opts
  --namespace NS         Namespace / OpenShift project (default: ${NAMESPACE})
  --image IMAGE          Container image (optional, uses config.env if not specified)
  --container-name NAME  Container name (default: ${CONTAINER_NAME})
  --java-opts OPTS       Custom JAVA_OPTS (optional, uses scenario defaults)

  Platform:
  --platform PLATFORM    auto | kind | kubernetes | openshift (default: auto)
  --image-pull-policy P  Always | IfNotPresent | Never
                         Default: IfNotPresent on Kind/Kubernetes (so an image
                         side-loaded with \`kind load docker-image\` is used),
                         Always on OpenShift.
  --route / --no-route   Create the OpenShift Route (default: on OpenShift only).
                         --route on a cluster without the Route API is an error.
  --servicemonitor / --no-servicemonitor
                         Create the Prometheus Operator ServiceMonitor
                         (default: only when the CRD is present).
  --no-postgres          Skip deploying PostgreSQL
  --timeout SECONDS      Rollout wait timeout (default: ${WAIT_TIMEOUT})

  Resource Configuration:
  --cpu-request CPU      CPU request (default: ${CPU_REQUEST})
  --cpu-limit CPU        CPU limit (default: ${CPU_LIMIT})
  --memory-request MEM   Memory request (default: ${MEMORY_REQUEST})
  --memory-limit MEM     Memory limit (default: ${MEMORY_LIMIT})

  --help, -h             Show this help message

Environment variables:
  NAMESPACE, PLATFORM, KUBECTL
  KUBECTL may carry flags, e.g. KUBECTL="kubectl --context kind-my-cluster".

Examples:
  # Kind: image side-loaded with 'kind load docker-image'
  KUBECTL="kubectl --context kind-quarkus3-jvm-perf" \\
    $0 --runtime quarkus3-jvm --scenario ootb \\
       --namespace quarkus-perf-benchmark \\
       --image quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0 \\
       --image-pull-policy IfNotPresent

  # OpenShift: pulls from the registry and creates a Route
  $0 --runtime quarkus3-jvm --scenario ootb --namespace quarkus-perf-benchmark

  # Deploy with custom JAVA_OPTS and scenario name
  $0 --runtime quarkus3-jvm --scenario custom --java-opts "-Xmx1g -Xms512m -XX:+UseG1GC"

  # Deploy with Kruize recommendations
  $0 --runtime quarkus3-jvm --scenario tuned --cpu-request 750m --cpu-limit 2500m \\
     --memory-request 768Mi --memory-limit 1536Mi --java-opts "-Xmx1200m -Xms768m"
EOF
    exit "${1:-0}"
}

# Parse arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --runtime)             RUNTIME="$2"; shift 2 ;;
            --scenario)            SCENARIO="$2"; shift 2 ;;
            --namespace)           NAMESPACE="$2"; shift 2 ;;
            --image)               IMAGE="$2"; shift 2 ;;
            --container-name)      CONTAINER_NAME="$2"; shift 2 ;;
            --java-opts)           JAVA_OPTS="$2"; shift 2 ;;
            --platform)            PLATFORM="$2"; shift 2 ;;
            --image-pull-policy)   IMAGE_PULL_POLICY="$2"; shift 2 ;;
            --route)               DEPLOY_ROUTE="true"; shift ;;
            --no-route)            DEPLOY_ROUTE="false"; shift ;;
            --servicemonitor)      DEPLOY_SERVICEMONITOR="true"; shift ;;
            --no-servicemonitor)   DEPLOY_SERVICEMONITOR="false"; shift ;;
            --no-postgres)         DEPLOY_POSTGRES="false"; shift ;;
            --timeout)             WAIT_TIMEOUT="$2"; shift 2 ;;
            --cpu-request)         CPU_REQUEST="$2"; shift 2 ;;
            --cpu-limit)           CPU_LIMIT="$2"; shift 2 ;;
            --memory-request)      MEMORY_REQUEST="$2"; shift 2 ;;
            --memory-limit)        MEMORY_LIMIT="$2"; shift 2 ;;
            --help|-h)             usage 0 ;;
            *)
                log_error_color "Unknown option: $1"
                usage 1
                ;;
        esac
    done
}

# Get image name from config
get_image_name_from_config() {
    if [ -n "$IMAGE" ]; then
        echo "$IMAGE"
        return
    fi

    local config_file="${SCRIPT_DIR}/../config.env"
    if [ -f "$config_file" ]; then
        # shellcheck source=../config.env
        source "$config_file"
        if type get_image_name &>/dev/null; then
            get_image_name "$RUNTIME"
        else
            log_error_color "get_image_name function not found in config.env"
            echo ""
        fi
    else
        log_error_color "Config file not found: $config_file"
        echo ""
    fi
}

# Get JAVA_OPTS based on scenario
get_java_opts_from_config() {
    if [ -n "$JAVA_OPTS" ]; then
        echo "$JAVA_OPTS"
        return
    fi

    local config_file="${SCRIPT_DIR}/../config.env"
    if [ -f "$config_file" ]; then
        # shellcheck source=../config.env
        source "$config_file"
        if type get_java_opts &>/dev/null; then
            get_java_opts "$SCENARIO"
            return
        fi
    fi

    case "$SCENARIO" in
        ootb)  echo "" ;;
        tuned) echo "-Xmx512m -Xms512m -XX:+UseParallelGC -XX:+UseNUMA" ;;
        *)     echo "" ;;
    esac
}

# Get resource configuration based on scenario (updates globals)
get_resources_from_config() {
    local config_file="${SCRIPT_DIR}/../config.env"
    if [ -f "$config_file" ]; then
        # shellcheck source=../config.env
        source "$config_file"
    fi

    case "$SCENARIO" in
        ootb)
            CPU_REQUEST="${CPU_REQUEST_OOTB:-${CPU_REQUEST}}"
            CPU_LIMIT="${CPU_LIMIT_OOTB:-${CPU_LIMIT}}"
            MEMORY_REQUEST="${MEMORY_REQUEST_OOTB:-${MEMORY_REQUEST}}"
            MEMORY_LIMIT="${MEMORY_LIMIT_OOTB:-${MEMORY_LIMIT}}"
            ;;
        tuned)
            CPU_REQUEST="${CPU_REQUEST_TUNED:-${CPU_REQUEST}}"
            CPU_LIMIT="${CPU_LIMIT_TUNED:-${CPU_LIMIT}}"
            MEMORY_REQUEST="${MEMORY_REQUEST_TUNED:-${MEMORY_REQUEST}}"
            MEMORY_LIMIT="${MEMORY_LIMIT_TUNED:-${MEMORY_LIMIT}}"
            ;;
        *)
            # Custom scenario: keep defaults / command-line values
            ;;
    esac
}

# Deploy PostgreSQL
deploy_postgresql() {
    log_info_color "Deploying PostgreSQL database..."

    if $KUBE_CLI -n "${NAMESPACE}" get deployment postgresql >/dev/null 2>&1; then
        log_info_color "PostgreSQL already deployed"
        return 0
    fi

    local manifest_file="${SCRIPT_DIR}/../manifests/postgresql.yaml"
    validate_file "$manifest_file" "PostgreSQL manifest" || return 1

    $KUBE_CLI apply -f "$manifest_file" -n "${NAMESPACE}" || return 1

    log_info_color "Waiting for PostgreSQL to be ready..."
    if ! $KUBE_CLI wait --for=condition=available --timeout="${WAIT_TIMEOUT}s" \
            deployment/postgresql -n "${NAMESPACE}"; then
        log_error_color "PostgreSQL deployment failed"
        log_error_color "Inspect it with:  ${KUBE_CLI} -n ${NAMESPACE} describe deployment/postgresql"
        return 1
    fi

    log_info_color "PostgreSQL deployed successfully"
}

# Deploy application (Service + Deployment, plus OpenShift extras)
deploy_application() {
    local image
    image=$(get_image_name_from_config)
    local java_opts
    java_opts=$(get_java_opts_from_config)

    get_resources_from_config

    if [ -z "$image" ]; then
        log_error_color "Could not determine image for runtime: $RUNTIME"
        log_error_color "Specify --image, or set REGISTRY/REGISTRY_USER/IMAGE_TAG in config.env"
        return 1
    fi

    # Metrics path depends on the runtime family
    local metrics_path
    case "$RUNTIME" in
        quarkus*) metrics_path="/q/metrics" ;;
        spring*)  metrics_path="/actuator/prometheus" ;;
        *)        metrics_path="/q/metrics" ;;
    esac

    local app_name="${RUNTIME}-${SCENARIO}"
    local manifest_file="${SCRIPT_DIR}/../manifests/app-template.yaml"
    validate_file "$manifest_file" "Application manifest" || return 1

    log_info_color "Deploying ${RUNTIME} with ${SCENARIO} scenario..."
    log_info "  Platform:           ${PLATFORM_DETECTED}"
    log_info "  Image:              ${image}"
    log_info "  Image pull policy:  ${IMAGE_PULL_POLICY}"
    log_info "  Container name:     ${CONTAINER_NAME}"
    log_info "  JAVA_OPTS:          ${java_opts:-(none - using JVM defaults)}"
    log_info "  Metrics path:       ${metrics_path}"
    log_info "  CPU:                request ${CPU_REQUEST}, limit ${CPU_LIMIT}"
    log_info "  Memory:             request ${MEMORY_REQUEST}, limit ${MEMORY_LIMIT}"

    local rendered
    rendered=$(mktemp)
    render_template "$manifest_file" \
        "RUNTIME=${RUNTIME}" \
        "SCENARIO=${SCENARIO}" \
        "IMAGE=${image}" \
        "IMAGE_PULL_POLICY=${IMAGE_PULL_POLICY}" \
        "CONTAINER_NAME=${CONTAINER_NAME}" \
        "JAVA_OPTS=${java_opts}" \
        "CPU_REQ=${CPU_REQUEST}" \
        "CPU_LIM=${CPU_LIMIT}" \
        "MEM_REQ=${MEMORY_REQUEST}" \
        "MEM_LIM=${MEMORY_LIMIT}" \
        "METRICS_PATH=${metrics_path}" > "$rendered" || { rm -f "$rendered"; return 1; }
    check_rendered "$rendered" "Application manifest" || { rm -f "$rendered"; return 1; }

    $KUBE_CLI apply -n "${NAMESPACE}" -f "$rendered" || { rm -f "$rendered"; return 1; }
    rm -f "$rendered"

    # --- OpenShift-only extras -------------------------------------------
    if [ "$DEPLOY_ROUTE" = "true" ]; then
        local route_tmpl="${SCRIPT_DIR}/../manifests/openshift/route-template.yaml"
        validate_file "$route_tmpl" "Route manifest" || return 1
        log_info_color "Creating OpenShift Route ${app_name}"
        render_template "$route_tmpl" "RUNTIME=${RUNTIME}" "SCENARIO=${SCENARIO}" \
            | $KUBE_CLI apply -n "${NAMESPACE}" -f - || return 1
    else
        log_info_color "Skipping OpenShift Route (not applicable on this cluster)"
    fi

    if [ "$DEPLOY_SERVICEMONITOR" = "true" ]; then
        local sm_tmpl="${SCRIPT_DIR}/../manifests/openshift/servicemonitor-template.yaml"
        validate_file "$sm_tmpl" "ServiceMonitor manifest" || return 1
        log_info_color "Creating ServiceMonitor ${app_name}"
        render_template "$sm_tmpl" "RUNTIME=${RUNTIME}" "SCENARIO=${SCENARIO}" \
            "METRICS_PATH=${metrics_path}" \
            | $KUBE_CLI apply -n "${NAMESPACE}" -f - || return 1
    else
        log_info_color "Skipping ServiceMonitor (monitoring.coreos.com CRD not available)"
    fi

    log_info_color "Waiting for ${app_name} to be ready..."
    if ! $KUBE_CLI rollout status "deployment/${app_name}" -n "${NAMESPACE}" \
            --timeout="${WAIT_TIMEOUT}s"; then
        log_error_color "Application deployment failed"
        log_error_color "Inspect it with:"
        log_error_color "  ${KUBE_CLI} -n ${NAMESPACE} describe deployment/${app_name}"
        log_error_color "  ${KUBE_CLI} -n ${NAMESPACE} logs deployment/${app_name}"
        return 1
    fi

    log_info_color "Application deployed successfully"
}

# Print how to reach the application
print_endpoint() {
    local app_name="${RUNTIME}-${SCENARIO}"

    if [ "$DEPLOY_ROUTE" = "true" ]; then
        local route_host
        route_host=$($KUBE_CLI -n "${NAMESPACE}" get route "${app_name}" \
            -o jsonpath='{.spec.host}' 2>/dev/null)
        if [ -n "$route_host" ]; then
            ENDPOINT="http://${route_host}"
            ENDPOINT_KIND="route"
            return 0
        fi
    fi

    ENDPOINT="http://127.0.0.1:8080"
    ENDPOINT_KIND="port-forward"
}

# Main execution
main() {
    parse_args "$@"

    # PLATFORM is read by detect_platform() in common-utils.sh.
    PLATFORM="${PLATFORM:-auto}"
    KUBE_CLI=$(resolve_kube_cli) || exit 2
    PLATFORM_DETECTED=$(detect_platform "$KUBE_CLI") || exit 2

    log_info_color "=========================================="
    log_info_color "Application Deployment"
    log_info_color "=========================================="
    log_info "CLI:       ${KUBE_CLI}"
    log_info "Platform:  ${PLATFORM_DETECTED}"
    log_info "Runtime:   ${RUNTIME}"
    log_info "Scenario:  ${SCENARIO}"
    log_info "Namespace: ${NAMESPACE}"
    log_info_color "=========================================="

    check_cluster_connection "$KUBE_CLI" "$PLATFORM_DETECTED" || exit 2

    # Resolve platform-dependent defaults
    if [ -z "$IMAGE_PULL_POLICY" ]; then
        if [ "$PLATFORM_DETECTED" = "openshift" ]; then
            IMAGE_PULL_POLICY="Always"
        else
            # Kind: prefer a side-loaded image over a registry pull
            IMAGE_PULL_POLICY="IfNotPresent"
        fi
    fi
    case "$IMAGE_PULL_POLICY" in
        Always|IfNotPresent|Never) ;;
        *)
            log_error_color "Invalid --image-pull-policy '${IMAGE_PULL_POLICY}'"
            log_error_color "Expected one of: Always, IfNotPresent, Never"
            exit 2
            ;;
    esac

    if [ "$DEPLOY_ROUTE" = "auto" ]; then
        if [ "$PLATFORM_DETECTED" = "openshift" ]; then
            DEPLOY_ROUTE="true"
        else
            DEPLOY_ROUTE="false"
        fi
    elif [ "$DEPLOY_ROUTE" = "true" ] && [ "$PLATFORM_DETECTED" != "openshift" ]; then
        log_error_color "--route requested but this cluster has no route.openshift.io API"
        log_error_color "On Kind / vanilla Kubernetes use a port-forward instead:"
        log_error_color "  ${KUBE_CLI} -n ${NAMESPACE} port-forward svc/${RUNTIME}-${SCENARIO} 8080:8080"
        exit 2
    fi

    if [ "$DEPLOY_SERVICEMONITOR" = "auto" ]; then
        if has_servicemonitor_crd "$KUBE_CLI"; then
            DEPLOY_SERVICEMONITOR="true"
        else
            DEPLOY_SERVICEMONITOR="false"
        fi
    elif [ "$DEPLOY_SERVICEMONITOR" = "true" ] && ! has_servicemonitor_crd "$KUBE_CLI"; then
        log_error_color "--servicemonitor requested but the monitoring.coreos.com CRD is not installed"
        log_error_color "Install the Prometheus Operator, or drop the flag."
        exit 2
    fi

    ensure_namespace "$KUBE_CLI" "$PLATFORM_DETECTED" "$NAMESPACE" || exit 1

    if [ "$DEPLOY_POSTGRES" = "true" ]; then
        deploy_postgresql || exit 1
    else
        log_info_color "Skipping PostgreSQL deployment (--no-postgres)"
    fi

    deploy_application || exit 1

    print_endpoint

    log_info_color "=========================================="
    log_info_color "Deployment Complete!"
    log_info_color "=========================================="
    log_info "Application: ${RUNTIME}-${SCENARIO}"
    log_info "Namespace:   ${NAMESPACE}"
    log_info "Endpoint:    ${ENDPOINT}  (${ENDPOINT_KIND})"
    log_info_color "=========================================="

    if [ "$ENDPOINT_KIND" = "port-forward" ]; then
        log_info ""
        log_info "There is no Route on this cluster. Start a port-forward in a SEPARATE"
        log_info "terminal and leave it running:"
        log_info "  ${KUBE_CLI} -n ${NAMESPACE} port-forward svc/${RUNTIME}-${SCENARIO} 8080:8080"
        log_info ""
        log_info "Then run the load test:"
        log_info "  scripts/run-load-test.sh --url ${ENDPOINT}"
        log_info ""
        log_info "Or let the load test manage the tunnel itself:"
        log_info "  scripts/run-load-test.sh --runtime ${RUNTIME} --scenario ${SCENARIO} \\"
        log_info "    --namespace ${NAMESPACE} --port-forward"
    else
        log_info ""
        log_info "To run the load test:"
        log_info "  scripts/run-load-test.sh --runtime ${RUNTIME} --scenario ${SCENARIO} \\"
        log_info "    --namespace ${NAMESPACE}"
    fi

    log_info ""
    log_info "To check application status:"
    log_info "  ${KUBE_CLI} -n ${NAMESPACE} get pods"
    log_info ""
    log_info "To view logs:"
    log_info "  ${KUBE_CLI} -n ${NAMESPACE} logs -f deployment/${RUNTIME}-${SCENARIO}"
}

main "$@"

# Made with Bob

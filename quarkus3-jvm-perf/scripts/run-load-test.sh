#!/bin/bash

# ============================================================================
# Run Load Test - JBang + Hyperfoil
# ============================================================================
# Runs the fixed-load Hyperfoil benchmark from the client machine against an
# application deployed on Kind / vanilla Kubernetes or on OpenShift.
#
# The load generator is unchanged (JBang + Hyperfoil, load-profiles/fixed-load-hf.yml);
# only target discovery is platform neutral:
#
#   1. --url / $TARGET_URL        explicit target (Kind port-forward, OpenShift
#                                 Route, or an OpenShift port-forward)
#   2. --port-forward             this script opens a port-forward to the
#                                 Service and targets 127.0.0.1 (both platforms)
#   3. OpenShift Route            auto-discovered when running against OpenShift
#
# Backwards compatible with the positional form used by run-benchmark.sh:
#   run-load-test.sh <runtime> <scenario> <result-file>

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common utilities (logging, Hyperfoil parsing, platform helpers)
# shellcheck source=./common-utils.sh
source "${SCRIPT_DIR}/common-utils.sh"

# ----------------------------------------------------------------------------
# Capture caller-supplied values BEFORE sourcing config.env, which exports
# unconditionally and would otherwise clobber them. Precedence ends up being:
#   command-line flag  >  environment variable  >  config.env  >  built-in
# ----------------------------------------------------------------------------
ENV_TARGET_URL="${TARGET_URL}"
ENV_NAMESPACE="${NAMESPACE}"
ENV_OPENSHIFT_PROJECT="${OPENSHIFT_PROJECT}"
ENV_LOAD_TEST_DURATION="${LOAD_TEST_DURATION}"
ENV_LOAD_TEST_WARMUP="${LOAD_TEST_WARMUP}"
ENV_LOAD_TEST_WARMUP_PAUSE="${LOAD_TEST_WARMUP_PAUSE}"
ENV_LOAD_TEST_CONNECTIONS="${LOAD_TEST_CONNECTIONS}"
ENV_LOAD_TEST_THREADS="${LOAD_TEST_THREADS}"
ENV_LOAD_TEST_PATH="${LOAD_TEST_PATH}"

# Positional form: <runtime> <scenario> [result-file]
RUNTIME=""
SCENARIO=""
RESULT_FILE=""
if [[ $# -ge 1 && "$1" != -* ]]; then
    RUNTIME="$1"
    shift
    if [[ $# -ge 1 && "$1" != -* ]]; then
        SCENARIO="$1"
        shift
    fi
    if [[ $# -ge 1 && "$1" != -* ]]; then
        RESULT_FILE="$1"
        shift
    fi
fi

# config.env is optional here: it only supplies defaults, and every one of them
# is also hard-coded below. Without it the script still runs; it just falls back
# to the built-ins and to --namespace / $NAMESPACE for the target namespace.
CONFIG_ENV="${SCRIPT_DIR}/../config.env"
if [ -f "$CONFIG_ENV" ]; then
    # shellcheck source=../config.env
    source "$CONFIG_ENV"
else
    log_warn_color "config.env not found at ${CONFIG_ENV} - using built-in defaults"
fi

# ----------------------------------------------------------------------------
# Defaults
# ----------------------------------------------------------------------------
TARGET_URL="${ENV_TARGET_URL}"
NAMESPACE="${ENV_NAMESPACE:-${ENV_OPENSHIFT_PROJECT:-${OPENSHIFT_PROJECT:-quarkus-perf-benchmark}}}"
LOAD_TEST_DURATION="${ENV_LOAD_TEST_DURATION:-${LOAD_TEST_DURATION:-30s}}"
LOAD_TEST_WARMUP="${ENV_LOAD_TEST_WARMUP:-${LOAD_TEST_WARMUP:-10s}}"
LOAD_TEST_WARMUP_PAUSE="${ENV_LOAD_TEST_WARMUP_PAUSE:-30s}"
LOAD_TEST_CONNECTIONS="${ENV_LOAD_TEST_CONNECTIONS:-${LOAD_TEST_CONNECTIONS:-50}}"
LOAD_TEST_THREADS="${ENV_LOAD_TEST_THREADS:-2}"
LOAD_TEST_PATH="${ENV_LOAD_TEST_PATH:-/fruits}"

BENCHMARK_FILE="${SCRIPT_DIR}/../load-profiles/fixed-load-hf.yml"
USE_PORT_FORWARD="false"
LOCAL_PORT="18080"
KEEP_OUTPUT="false"

usage() {
    cat << EOF
Usage: $0 [<runtime> <scenario> [result-file]] [OPTIONS]

Run the fixed-load Hyperfoil benchmark (via JBang) against an application
deployed on Kind / vanilla Kubernetes or on OpenShift.

Target selection (first match wins):
  --url URL                 Explicit target base URL. Use this for a Kind
                            port-forward (http://127.0.0.1:8080), an OpenShift
                            Route (http://<route-host>) or an OpenShift
                            port-forward. Also settable as \$TARGET_URL.
  --port-forward            Open a port-forward to svc/<runtime>-<scenario>
                            for the duration of the run and target
                            http://127.0.0.1:\$LOCAL_PORT. Works on both
                            platforms. Requires --runtime/--scenario.
  (default)                 On OpenShift only, auto-discover the Route named
                            <runtime>-<scenario> in --namespace.

Options:
  --runtime RUNTIME         Runtime name, e.g. quarkus3-jvm
  --scenario SCENARIO       Scenario name, e.g. ootb or tuned
  --namespace NS            Namespace / OpenShift project
                            (default: ${NAMESPACE})
  --platform PLATFORM       auto | kind | kubernetes | openshift
                            (default: auto, detected from the cluster)
  --result-file FILE        Existing JSON file to merge results into. When
                            omitted, results are only printed.
  --local-port PORT         Local port used by --port-forward (default: ${LOCAL_PORT})

Workload options (defaults come from config.env):
  --duration DURATION       Measured phase length (default: ${LOAD_TEST_DURATION})
  --warmup DURATION         Warm-up phase length (default: ${LOAD_TEST_WARMUP})
  --warmup-pause DURATION   Idle gap after warm-up (default: ${LOAD_TEST_WARMUP_PAUSE})
  --connections N           Concurrent users / shared connections (default: ${LOAD_TEST_CONNECTIONS})
  --threads N               Hyperfoil event-loop threads (default: ${LOAD_TEST_THREADS})
  --path PATH               Endpoint under test (default: ${LOAD_TEST_PATH})
  --benchmark FILE          Hyperfoil benchmark template
                            (default: load-profiles/fixed-load-hf.yml)

  --keep-output             Keep the Hyperfoil working directory
  --help, -h                Show this help message

Environment variables:
  TARGET_URL, NAMESPACE, PLATFORM, KUBECTL,
  LOAD_TEST_DURATION, LOAD_TEST_WARMUP, LOAD_TEST_WARMUP_PAUSE,
  LOAD_TEST_CONNECTIONS, LOAD_TEST_THREADS, LOAD_TEST_PATH

  KUBECTL may carry flags, e.g. KUBECTL="kubectl --context kind-my-cluster".

Prerequisites:
  jbang   https://www.jbang.dev/        (runs Hyperfoil)
  jq      JSON processing
  kubectl or oc, when a target has to be discovered or port-forwarded

Examples:
  # Kind: port-forward opened and torn down by this script
  $0 --runtime quarkus3-jvm --scenario ootb --namespace quarkus-perf-benchmark \\
     --platform kind --port-forward

  # Kind: against a port-forward you are already running in another terminal
  $0 --url http://127.0.0.1:8080 --duration 30s --connections 50 --threads 2

  # OpenShift: Route discovered automatically
  $0 --runtime quarkus3-jvm --scenario ootb --namespace quarkus-perf-benchmark

  # OpenShift: explicit Route URL
  $0 --url http://quarkus3-jvm-ootb-quarkus-perf-benchmark.apps.example.com

  # Positional form used by run-benchmark.sh
  $0 quarkus3-jvm ootb results/quarkus3-jvm-ootb-1.json
EOF
    exit "${1:-0}"
}

# ----------------------------------------------------------------------------
# Parse flags
# ----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case $1 in
        --url)            TARGET_URL="$2"; shift 2 ;;
        --runtime)        RUNTIME="$2"; shift 2 ;;
        --scenario)       SCENARIO="$2"; shift 2 ;;
        --namespace)      NAMESPACE="$2"; shift 2 ;;
        --platform)       PLATFORM="$2"; shift 2 ;;
        --result-file)    RESULT_FILE="$2"; shift 2 ;;
        --port-forward)   USE_PORT_FORWARD="true"; shift ;;
        --local-port)     LOCAL_PORT="$2"; shift 2 ;;
        --duration)       LOAD_TEST_DURATION="$2"; shift 2 ;;
        --warmup)         LOAD_TEST_WARMUP="$2"; shift 2 ;;
        --warmup-pause)   LOAD_TEST_WARMUP_PAUSE="$2"; shift 2 ;;
        --connections)    LOAD_TEST_CONNECTIONS="$2"; shift 2 ;;
        --threads)        LOAD_TEST_THREADS="$2"; shift 2 ;;
        --path)           LOAD_TEST_PATH="$2"; shift 2 ;;
        --benchmark)      BENCHMARK_FILE="$2"; shift 2 ;;
        --keep-output)    KEEP_OUTPUT="true"; shift ;;
        --help|-h)        usage 0 ;;
        *)
            log_error_color "Unknown option: $1"
            usage 1
            ;;
    esac
done

# PLATFORM is read by detect_platform() in common-utils.sh.
PLATFORM="${PLATFORM:-auto}"

# ----------------------------------------------------------------------------
# Validate inputs
# ----------------------------------------------------------------------------
validate_inputs() {
    local errors=0

    local duration_re='^[0-9]+(ms|s|m|h)$'
    local field
    for field in LOAD_TEST_DURATION LOAD_TEST_WARMUP LOAD_TEST_WARMUP_PAUSE; do
        if ! [[ "${!field}" =~ $duration_re ]]; then
            log_error_color "Invalid duration for ${field}: '${!field}' (expected e.g. 30s, 5m, 1h)"
            errors=$((errors + 1))
        fi
    done

    for field in LOAD_TEST_CONNECTIONS LOAD_TEST_THREADS LOCAL_PORT; do
        if ! [[ "${!field}" =~ ^[0-9]+$ ]] || [ "${!field}" -lt 1 ]; then
            log_error_color "Invalid value for ${field}: '${!field}' (expected a positive integer)"
            errors=$((errors + 1))
        fi
    done

    if [[ "$LOAD_TEST_PATH" != /* ]]; then
        log_error_color "Invalid --path '${LOAD_TEST_PATH}': must start with '/'"
        errors=$((errors + 1))
    fi

    if ! validate_file "$BENCHMARK_FILE" "Hyperfoil benchmark template"; then
        errors=$((errors + 1))
    fi

    if [ -n "$RESULT_FILE" ] && [ ! -f "$RESULT_FILE" ]; then
        log_error_color "Result file not found: ${RESULT_FILE}"
        log_error_color "It must already exist and contain a JSON object; run-benchmark.sh creates it."
        errors=$((errors + 1))
    fi

    if [ "$USE_PORT_FORWARD" = "true" ] && { [ -z "$RUNTIME" ] || [ -z "$SCENARIO" ]; }; then
        log_error_color "--port-forward requires --runtime and --scenario (to locate the Service)"
        errors=$((errors + 1))
    fi

    [ "$errors" -eq 0 ]
}

check_prerequisites() {
    local errors=0

    check_jbang || errors=$((errors + 1))

    if [ -n "$RESULT_FILE" ]; then
        require_command jq "jq (https://jqlang.github.io/jq/)" || errors=$((errors + 1))
    fi

    [ "$errors" -eq 0 ]
}

# ----------------------------------------------------------------------------
# Target resolution
# ----------------------------------------------------------------------------
PF_PID=""

cleanup() {
    if [ -n "$PF_PID" ] && kill -0 "$PF_PID" 2>/dev/null; then
        log_info_color "Stopping port-forward (pid ${PF_PID})"
        kill "$PF_PID" 2>/dev/null
        wait "$PF_PID" 2>/dev/null
    fi
}
trap cleanup EXIT INT TERM

start_port_forward() {
    local cli=$1
    local svc="${RUNTIME}-${SCENARIO}"

    if ! $cli -n "$NAMESPACE" get "svc/${svc}" >/dev/null 2>&1; then
        log_error_color "Service '${svc}' not found in namespace '${NAMESPACE}'"
        log_error_color "Check the deployment:  ${cli} -n ${NAMESPACE} get svc"
        return 1
    fi

    local pf_log
    pf_log=$(mktemp)
    log_info_color "Opening port-forward ${LOCAL_PORT} -> svc/${svc}:8080 in ${NAMESPACE}"
    $cli -n "$NAMESPACE" port-forward "svc/${svc}" "${LOCAL_PORT}:8080" > "$pf_log" 2>&1 &
    PF_PID=$!

    # Wait for the tunnel to accept connections.
    for _ in $(seq 1 30); do
        if ! kill -0 "$PF_PID" 2>/dev/null; then
            log_error_color "Port-forward exited immediately:"
            cat "$pf_log" >&2
            rm -f "$pf_log"
            return 1
        fi
        if (exec 3<>"/dev/tcp/127.0.0.1/${LOCAL_PORT}") 2>/dev/null; then
            exec 3<&- 3>&-
            rm -f "$pf_log"
            TARGET_URL="http://127.0.0.1:${LOCAL_PORT}"
            log_info_color "Port-forward ready: ${TARGET_URL}"
            return 0
        fi
        sleep 1
    done

    log_error_color "Port-forward did not become ready within 30s"
    cat "$pf_log" >&2
    rm -f "$pf_log"
    return 1
}

resolve_target() {
    # 1. Explicit URL
    if [ -n "$TARGET_URL" ]; then
        log_info_color "Using explicit target URL: ${TARGET_URL}"
        return 0
    fi

    local cli
    cli=$(resolve_kube_cli) || return 1

    local platform
    platform=$(detect_platform "$cli") || return 1
    log_info_color "Detected platform: ${platform}"

    check_cluster_connection "$cli" "$platform" || return 1

    # 2. Script-managed port-forward
    if [ "$USE_PORT_FORWARD" = "true" ]; then
        start_port_forward "$cli"
        return $?
    fi

    # 3. OpenShift Route
    if [ "$platform" = "openshift" ]; then
        if [ -z "$RUNTIME" ] || [ -z "$SCENARIO" ]; then
            log_error_color "Cannot discover a Route without --runtime and --scenario"
            log_error_color "Pass --url explicitly, or supply --runtime/--scenario."
            return 1
        fi
        local route="${RUNTIME}-${SCENARIO}"
        local route_host
        route_host=$($cli -n "$NAMESPACE" get route "$route" -o jsonpath='{.spec.host}' 2>/dev/null)
        if [ -z "$route_host" ]; then
            log_error_color "Route '${route}' not found in namespace '${NAMESPACE}'"
            log_error_color "Create it with:"
            log_error_color "  scripts/deploy-app.sh --runtime ${RUNTIME} --scenario ${SCENARIO} --namespace ${NAMESPACE}"
            log_error_color "Or target the Service directly with --port-forward."
            return 1
        fi
        TARGET_URL="http://${route_host}"
        log_info_color "Discovered OpenShift Route: ${TARGET_URL}"
        return 0
    fi

    # Vanilla Kubernetes / Kind without a URL: nothing to discover.
    log_error_color "No target URL and no Route API on this cluster (platform: ${platform})"
    log_error_color "On Kind / vanilla Kubernetes, pick one of:"
    log_error_color "  a) let this script manage the tunnel:  $0 --runtime <r> --scenario <s> --namespace ${NAMESPACE} --port-forward"
    log_error_color "  b) run a port-forward in a separate terminal and pass its URL:"
    log_error_color "       kubectl -n ${NAMESPACE} port-forward svc/<runtime>-<scenario> 8080:8080"
    log_error_color "       $0 --url http://127.0.0.1:8080"
    return 1
}

# Split TARGET_URL into PROTOCOL / HOST / PORT for the Hyperfoil template.
parse_target_url() {
    if [[ $TARGET_URL =~ ^(https?)://([^:/]+)(:([0-9]+))?(/.*)?$ ]]; then
        PROTOCOL="${BASH_REMATCH[1]}"
        HOST="${BASH_REMATCH[2]}"
        PORT="${BASH_REMATCH[4]}"
        if [ -z "$PORT" ]; then
            if [ "$PROTOCOL" = "https" ]; then PORT=443; else PORT=80; fi
        fi
        return 0
    fi
    log_error_color "Invalid target URL: '${TARGET_URL}'"
    log_error_color "Expected http://host[:port] or https://host[:port]"
    return 1
}

# Fail fast if the target is not actually serving the endpoint under test.
probe_target() {
    command -v curl >/dev/null 2>&1 || return 0

    local code
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "${TARGET_URL}${LOAD_TEST_PATH}" 2>/dev/null)
    if [ "$code" = "200" ]; then
        log_info_color "Target reachable: ${TARGET_URL}${LOAD_TEST_PATH} -> HTTP ${code}"
        return 0
    fi

    log_error_color "Target not reachable: ${TARGET_URL}${LOAD_TEST_PATH} (HTTP ${code:-no response})"
    log_error_color "Check that:"
    log_error_color "  - the pod is ready:   kubectl -n ${NAMESPACE} get pods"
    log_error_color "  - a port-forward is still running, if you are using one"
    log_error_color "  - the Route/URL is correct and reachable from this machine"
    return 1
}

# ----------------------------------------------------------------------------
# Load test
# ----------------------------------------------------------------------------
run_load_test() {
    local label="${RUNTIME:-app}${SCENARIO:+-${SCENARIO}}"

    log_info_color "Running load test for ${label} using JBang + Hyperfoil..."
    log_info "  Target URL:    ${TARGET_URL}"
    log_info "  Request path:  ${LOAD_TEST_PATH}"
    log_info "  Warmup:        ${LOAD_TEST_WARMUP}"
    log_info "  Warmup pause:  ${LOAD_TEST_WARMUP_PAUSE}"
    log_info "  Load duration: ${LOAD_TEST_DURATION}"
    log_info "  Connections:   ${LOAD_TEST_CONNECTIONS}"
    log_info "  Threads:       ${LOAD_TEST_THREADS}"

    local tempdir
    tempdir=$(mktemp -d)
    log_info "Hyperfoil working directory: ${tempdir}"

    # The benchmark is a Hyperfoil template using `!param NAME default` tags,
    # so every value is supplied with -P and the file itself is untouched.
    #
    # maxDuration is a hard cap that terminates the phase. It must keep
    # headroom over the requested duration, otherwise a slow-ramping phase
    # (notably over an OpenShift Route) is cut off and Hyperfoil reports
    # partial or zero requests. The upstream template uses a 2:1 ratio
    # (30s duration / 1m max); derive the same ratio from whatever the caller
    # asked for, rather than inheriting the template's fixed 1m/4m defaults.
    local warmup_max load_max
    warmup_max=$(scale_duration "${LOAD_TEST_WARMUP}" 2)
    load_max=$(scale_duration "${LOAD_TEST_DURATION}" 2)

    log_info_color "Starting Hyperfoil load test..."
    jbang \
      -Dio.hyperfoil.rootdir="${tempdir}" \
      -Dio.hyperfoil.cpu.watchdog.idle.threshold=0.0 \
      run@hyperfoil \
        -PPROTOCOL="${PROTOCOL}" \
        -PHOST="${HOST}" \
        -PPORT="${PORT}" \
        -PPATH="${LOAD_TEST_PATH}" \
        -PCONNECTIONS="${LOAD_TEST_CONNECTIONS}" \
        -PTHREADS="${LOAD_TEST_THREADS}" \
        -PWARMUP_DURATION="${LOAD_TEST_WARMUP}" \
        -PWARMUP_MAX_DURATION="${warmup_max}" \
        -PWARMUP_PAUSE_DURATION="${LOAD_TEST_WARMUP_PAUSE}" \
        -PLOAD_DURATION="${LOAD_TEST_DURATION}" \
        -PLOAD_MAX_DURATION="${load_max}" \
        -PHIDE_WARMUP_PHASE=true \
        "$BENCHMARK_FILE" \
      > "${tempdir}/hf.log" 2>&1
    local hf_status=$?

    echo "-------------------------------------------------"
    cat "${tempdir}/hf.log"
    echo "-------------------------------------------------"

    if [ "$hf_status" -ne 0 ]; then
        log_error_color "Hyperfoil exited with status ${hf_status}"
        log_error_color "Full output: ${tempdir}/hf.log"
        HF_LOG="${tempdir}/hf.log"
        return "$hf_status"
    fi

    log_info_color "Load test completed"
    HF_LOG="${tempdir}/hf.log"
    HF_DIR="${tempdir}"
    return 0
}

# Parse results, print them, and merge into $RESULT_FILE when one was given.
parse_and_report_results() {
    local log_file=$1

    local parsed_json
    parsed_json=$(parse_hyperfoil_results "$log_file" "loadTest" \
        "${LOAD_TEST_THREADS}" "${LOAD_TEST_CONNECTIONS}" "${LOAD_TEST_DURATION}") || return 1

    local throughput total_requests latency_mean latency_p50 latency_p90 latency_p99
    local errors success_2xx duration_sec
    throughput=$(echo "$parsed_json"     | jq -r '.results.requests_per_sec')
    total_requests=$(echo "$parsed_json" | jq -r '.results.requests_total')
    latency_mean=$(echo "$parsed_json"   | jq -r '.results.latency_mean_ms')
    latency_p50=$(echo "$parsed_json"    | jq -r '.results.latency_p50_ms')
    latency_p90=$(echo "$parsed_json"    | jq -r '.results.latency_p90_ms')
    latency_p99=$(echo "$parsed_json"    | jq -r '.results.latency_p99_ms')
    errors=$(echo "$parsed_json"         | jq -r '.results.errors')
    success_2xx=$(echo "$parsed_json"    | jq -r '.results.success_2xx')
    duration_sec=$(echo "$parsed_json"   | jq -r '.configuration.duration_seconds')

    log_info_color "Parsed Results:"
    log_info "  Total Requests:   ${total_requests}"
    log_info "  Throughput:       ${throughput} req/s"
    log_info "  Latency (mean):   ${latency_mean}ms"
    log_info "  Latency (p50):    ${latency_p50}ms"
    log_info "  Latency (p90):    ${latency_p90}ms"
    log_info "  Latency (p99):    ${latency_p99}ms"
    log_info "  Errors:           ${errors}"
    log_info "  Success (2xx):    ${success_2xx}"

    if [ "$total_requests" = "0" ]; then
        log_error_color "Hyperfoil recorded 0 requests - treating the run as failed"
        return 1
    fi

    if [ "$errors" != "0" ]; then
        log_warn_color "Hyperfoil reported ${errors} error(s) during the measured phase"
    fi

    [ -n "$RESULT_FILE" ] || return 0

    local temp_file
    temp_file=$(mktemp)
    if ! jq ".tests.load_test = {
        \"tool\": \"hyperfoil-jbang\",
        \"target_url\": \"${TARGET_URL}\",
        \"request_path\": \"${LOAD_TEST_PATH}\",
        \"duration_s\": ${duration_sec},
        \"warmup_duration\": \"${LOAD_TEST_WARMUP}\",
        \"cooldown_duration\": \"${LOAD_TEST_WARMUP_PAUSE}\",
        \"connections\": ${LOAD_TEST_CONNECTIONS},
        \"threads\": ${LOAD_TEST_THREADS},
        \"requests_total\": ${total_requests},
        \"requests_per_sec\": ${throughput},
        \"latency_mean_ms\": ${latency_mean},
        \"latency_p50_ms\": ${latency_p50},
        \"latency_p90_ms\": ${latency_p90},
        \"latency_p99_ms\": ${latency_p99},
        \"errors\": ${errors},
        \"success_2xx\": ${success_2xx}
    }" "$RESULT_FILE" > "$temp_file"; then
        log_error_color "Failed to update result file: ${RESULT_FILE}"
        rm -f "$temp_file"
        return 1
    fi
    mv "$temp_file" "$RESULT_FILE"
    log_info_color "Results written to ${RESULT_FILE}"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
    validate_inputs    || exit 2
    check_prerequisites || exit 2
    resolve_target     || exit 2
    parse_target_url   || exit 2
    probe_target       || exit 2

    run_load_test || exit $?
    parse_and_report_results "$HF_LOG" || exit 1

    if [ "$KEEP_OUTPUT" = "true" ]; then
        log_info_color "Hyperfoil output kept in: ${HF_DIR}"
    else
        rm -rf "$HF_DIR"
    fi
    return 0
}

main

# Made with Bob

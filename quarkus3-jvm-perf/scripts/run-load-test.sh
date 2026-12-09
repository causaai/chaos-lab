#!/bin/bash

# ============================================================================
# Run Load Test - Using JBang + Hyperfoil (Same as Original Repository)
# ============================================================================
# This script runs load tests using JBang + Hyperfoil CLI from the client
# machine, exactly matching the original repository's approach.
# The only difference: targets OpenShift route URL instead of localhost

set -e

# Usage: run-load-test.sh <runtime> <scenario> <result_file> [load_duration]
#
# Capture parameters BEFORE sourcing config.env to avoid overwriting
RUNTIME_PARAM=$1
SCENARIO_PARAM=$2
RESULT_FILE=$3
DURATION_PARAM="${4:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common utilities
source "${SCRIPT_DIR}/common-utils.sh"

source "${SCRIPT_DIR}/../config.env"

# Use the parameters passed to the script, not the defaults from config.env
RUNTIME="$RUNTIME_PARAM"
SCENARIO="$SCENARIO_PARAM"

# Re-apply the caller's load profile here, AFTER config.env has been sourced,
# so the file defaults do not silently overwrite it.
#
# Duration precedence, highest first:
#   1. the 4th positional argument  (explicit, e.g. run-load-test.sh ... 60s)
#   2. $BENCH_LOAD_DURATION         (exported by run-benchmark.sh)
#   3. $LOAD_TEST_DURATION          (default from config.env)
LOAD_TEST_DURATION="${DURATION_PARAM:-${BENCH_LOAD_DURATION:-${LOAD_TEST_DURATION}}}"
LOAD_TEST_WARMUP="${BENCH_LOAD_WARMUP:-${LOAD_TEST_WARMUP}}"
LOAD_TEST_CONNECTIONS="${BENCH_LOAD_CONNECTIONS:-${LOAD_TEST_CONNECTIONS}}"
LOAD_TEST_THREADS="${BENCH_LOAD_THREADS:-2}"

# Cluster CLI and namespace, also supplied by run-benchmark.sh.
KUBE_CLI="${KUBE_CLI:-oc}"
BENCH_NAMESPACE="${BENCH_NAMESPACE:-${OPENSHIFT_PROJECT}}"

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

# Resolve the target host/port.
#
# run-benchmark.sh exports BENCH_TARGET_HOST/PORT for whichever platform it is
# driving (kind NodePort, OpenShift Route, or a local container). When this
# script is invoked directly, fall back to looking up the OpenShift Route so
# the original standalone usage keeps working.
resolve_target() {
    local app_name="${RUNTIME}-${SCENARIO}"

    if [ -n "${BENCH_TARGET_HOST:-}" ]; then
        TARGET_HOST="${BENCH_TARGET_HOST}"
        TARGET_PORT="${BENCH_TARGET_PORT:-8080}"
        return 0
    fi

    local route_host
    route_host=$(${KUBE_CLI} get route "${app_name}" -n "${BENCH_NAMESPACE}" \
                   -o jsonpath='{.spec.host}' 2>/dev/null)
    if [ -z "$route_host" ]; then
        log_error "Route not found for ${app_name} in namespace ${BENCH_NAMESPACE}"
        log_error "Set BENCH_TARGET_HOST/BENCH_TARGET_PORT, or run via ./run-benchmark.sh"
        return 1
    fi

    TARGET_HOST="${route_host}"
    TARGET_PORT="80"
    return 0
}

run_load_test() {
    local app_name="${RUNTIME}-${SCENARIO}"

    log_info "Running load test for ${app_name} using JBang + Hyperfoil..."

    # Check JBang installation
    if ! check_jbang; then
        log_error "Cannot run load test without JBang"
        return 1
    fi

    if ! resolve_target; then
        return 1
    fi

    local url="http://${TARGET_HOST}:${TARGET_PORT}"
    log_info "Target URL: ${url}"

    local benchmark_file="${SCRIPT_DIR}/../manifests/fixed-load-hf.yml"
    if ! validate_file "$benchmark_file" "Hyperfoil benchmark"; then
        return 1
    fi

    # Create temporary directory for Hyperfoil results
    local tempdir=$(mktemp -d)
    log_info "Hyperfoil results directory: ${tempdir}"

    # The benchmark's MAX_DURATION defaults (4m warmup / 1m load) are hard caps:
    # a phase is cut short when it hits them. Derive them from the configured
    # durations so a load phase longer than a minute is not silently truncated.
    local load_sec warmup_sec load_max warmup_max
    load_sec=$(duration_to_seconds "${LOAD_TEST_DURATION}")
    warmup_sec=$(duration_to_seconds "${LOAD_TEST_WARMUP}")
    load_max=$(( load_sec + 60 ))
    warmup_max=$(( warmup_sec + 60 ))

    # Run Hyperfoil load test using JBang.
    # Same command as the original repository's stress.sh; only the target
    # host/port change depending on the platform being benchmarked.
    log_info "Starting Hyperfoil load test..."
    log_info "  Warmup: ${LOAD_TEST_WARMUP} (max ${warmup_max}s)"
    log_info "  Cooldown: 30s"
    log_info "  Load test duration: ${LOAD_TEST_DURATION} (max ${load_max}s)"
    log_info "  Connections: ${LOAD_TEST_CONNECTIONS}"
    log_info "  Threads: ${LOAD_TEST_THREADS}"

    jbang \
      -Dio.hyperfoil.rootdir=${tempdir} \
      -Dio.hyperfoil.cpu.watchdog.idle.threshold=0.0 \
      run@hyperfoil \
        -PPROTOCOL=http \
        -PHOST=${TARGET_HOST} \
        -PPORT=${TARGET_PORT} \
        -PLOAD_DURATION=${LOAD_TEST_DURATION} \
        -PLOAD_MAX_DURATION=${load_max}s \
        -PWARMUP_DURATION=${LOAD_TEST_WARMUP} \
        -PWARMUP_MAX_DURATION=${warmup_max}s \
        -PWARMUP_PAUSE_DURATION=30s \
        -PCONNECTIONS=${LOAD_TEST_CONNECTIONS} \
        -PTHREADS=${LOAD_TEST_THREADS} \
        "${benchmark_file}" \
        &> ${tempdir}/hf.log

    log_info "Load test completed"

    # Display results
    echo "-------------------------------------------------"
    cat ${tempdir}/hf.log
    echo "-------------------------------------------------"
    
    # Parse and save results
    parse_and_update_results "${tempdir}/hf.log"
    
    log_info "Hyperfoil output saved in: ${tempdir}"
    log_info "You can review detailed results in ${tempdir}/hf.log"
    
    return 0
}

# Parse results and update JSON file
# Note: parse_hyperfoil_results() is now in common-utils.sh
parse_and_update_results() {
    local log_file=$1
    
    # Parse using common function
    local parsed_json=$(parse_hyperfoil_results "$log_file" "loadTest" ${LOAD_TEST_THREADS} ${LOAD_TEST_CONNECTIONS} "${LOAD_TEST_DURATION}")
    
    # Extract values from parsed JSON
    local throughput=$(echo "$parsed_json" | jq -r '.results.requests_per_sec')
    local total_requests=$(echo "$parsed_json" | jq -r '.results.requests_total')
    local latency_mean=$(echo "$parsed_json" | jq -r '.results.latency_mean_ms')
    local latency_p50=$(echo "$parsed_json" | jq -r '.results.latency_p50_ms')
    local latency_p90=$(echo "$parsed_json" | jq -r '.results.latency_p90_ms')
    local latency_p99=$(echo "$parsed_json" | jq -r '.results.latency_p99_ms')
    local errors=$(echo "$parsed_json" | jq -r '.results.errors')
    local success_2xx=$(echo "$parsed_json" | jq -r '.results.success_2xx')
    local duration_sec=$(echo "$parsed_json" | jq -r '.configuration.duration_seconds')
    
    log_info "Parsed Results:"
    log_info "  Total Requests: ${total_requests}"
    log_info "  Throughput: ${throughput} req/s"
    log_info "  Latency (mean): ${latency_mean}ms"
    log_info "  Latency (p50): ${latency_p50}ms"
    log_info "  Latency (p90): ${latency_p90}ms"
    log_info "  Latency (p99): ${latency_p99}ms"
    log_info "  Errors: ${errors}"
    log_info "  Success (2xx): ${success_2xx}"
    
    # Update result file with load test results
    local temp_file=$(mktemp)
    jq ".tests.load_test = {
        \"tool\": \"hyperfoil-jbang\",
        \"approach\": \"Same as original repository - JBang + Hyperfoil CLI\",
        \"duration_s\": ${duration_sec},
        \"warmup_duration\": \"${LOAD_TEST_WARMUP}\",
        \"cooldown_duration\": \"30s\",
        \"connections\": ${LOAD_TEST_CONNECTIONS},
        \"threads\": ${LOAD_TEST_THREADS},
        \"target_url\": \"http://${TARGET_HOST}:${TARGET_PORT}\",
        \"requests_total\": ${total_requests},
        \"requests_per_sec\": ${throughput},
        \"latency_mean_ms\": ${latency_mean},
        \"latency_p50_ms\": ${latency_p50},
        \"latency_p90_ms\": ${latency_p90},
        \"latency_p99_ms\": ${latency_p99},
        \"errors\": ${errors},
        \"success_2xx\": ${success_2xx}
    }" "$RESULT_FILE" > "$temp_file" && mv "$temp_file" "$RESULT_FILE"
}

# Main execution
run_load_test

# Made with Bob

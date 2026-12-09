#!/bin/bash

# ============================================================================
# Common Utilities for Benchmark Scripts
# ============================================================================
# Shared functions used across multiple benchmark scripts

# Color codes for terminal output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'  # No Color

# Basic logging functions (no color)
log_info() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] [INFO] $@"
}

log_error() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] [ERROR] $@" >&2
}

log_warn() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] [WARN] $@" >&2
}

# Colored logging functions (for interactive use)
log_info_color() {
    echo -e "${GREEN}[$(date +'%Y-%m-%d %H:%M:%S')] [INFO]${NC} $@"
}

log_error_color() {
    echo -e "${RED}[$(date +'%Y-%m-%d %H:%M:%S')] [ERROR]${NC} $@" >&2
}

log_warn_color() {
    echo -e "${YELLOW}[$(date +'%Y-%m-%d %H:%M:%S')] [WARN]${NC} $@" >&2
}

log_debug() {
    if [ "${DEBUG:-false}" = "true" ]; then
        echo -e "${CYAN}[$(date +'%Y-%m-%d %H:%M:%S')] [DEBUG]${NC} $@" >&2
    fi
}

# Validate that a directory exists and is readable
# Usage: validate_directory <path> <description>
# Returns: 0 on success, 1 on failure
validate_directory() {
    local dir_path=$1
    local description=${2:-"Directory"}
    
    if [ -z "$dir_path" ]; then
        log_error_color "$description path is empty"
        return 1
    fi
    
    if [ ! -d "$dir_path" ]; then
        log_error_color "$description not found: $dir_path"
        return 1
    fi
    
    if [ ! -r "$dir_path" ]; then
        log_error_color "$description is not readable: $dir_path"
        return 1
    fi
    
    return 0
}

# Validate that a file exists and is readable
# Usage: validate_file <path> <description>
# Returns: 0 on success, 1 on failure
validate_file() {
    local file_path=$1
    local description=${2:-"File"}
    
    if [ -z "$file_path" ]; then
        log_error_color "$description path is empty"
        return 1
    fi
    
    if [ ! -f "$file_path" ]; then
        log_error_color "$description not found: $file_path"
        return 1
    fi
    
    if [ ! -r "$file_path" ]; then
        log_error_color "$description is not readable: $file_path"
        return 1
    fi
    
    return 0
}

# Check if jbang is installed
# Returns: 0 if installed, 1 if not
check_jbang() {
    if ! command -v jbang >/dev/null 2>&1; then
        log_error_color "JBang is not installed"
        log_error_color "Please install JBang from https://www.jbang.dev/"
        log_error_color ""
        log_error_color "Quick install:"
        log_error_color "  curl -Ls https://sh.jbang.dev | bash -s - app setup"
        return 1
    fi
    log_info_color "JBang found: $(jbang version)"
    return 0
}

# Check if required command exists
# Usage: require_command <command> <package_name>
# Returns: 0 if exists, 1 if not
require_command() {
    local cmd=$1
    local pkg=${2:-$1}
    
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error_color "Required command not found: $cmd"
        log_error_color "Please install: $pkg"
        return 1
    fi
    return 0
}

# Scale a Hyperfoil duration string ("30s", "5m", "500ms") by an integer factor.
# Used to derive maxDuration from duration: maxDuration is a hard cap that
# terminates the phase, so it needs headroom over the requested duration or a
# slow-ramping phase gets truncated and reports partial (or zero) results.
# The upstream benchmark template uses a 2:1 ratio (30s duration / 1m max).
# Usage: scale_duration <duration> <factor>
scale_duration() {
    local duration=$1
    local factor=${2:-2}

    if [[ "$duration" =~ ^([0-9]+)(ms|s|m|h)$ ]]; then
        echo "$(( ${BASH_REMATCH[1]} * factor ))${BASH_REMATCH[2]}"
        return 0
    fi

    # Unrecognised format: hand it back unchanged rather than guessing.
    echo "$duration"
    return 1
}

# Read a Hyperfoil latency column and normalise it to milliseconds.
# Hyperfoil prints "<value> <unit>" and picks the unit per value, so the unit
# token has to be read together with the value.
# Usage: hf_latency_ms <phase_line> <offset-from-req/s-token>
hf_latency_ms() {
    local line=$1
    local offset=$2

    echo "$line" | awk -v off="$offset" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i == "req/s") {
                    value = $(i + off)
                    unit  = $(i + off + 1)
                    if (value !~ /^[0-9]+(\.[0-9]+)?$/) { print 0; exit }
                    if      (unit == "ns")                 factor = 0.000001
                    else if (unit ~ /^(us|\xc2\xb5s|\xce\xbcs)$/) factor = 0.001
                    else if (unit == "ms")                 factor = 1
                    else if (unit == "s")                  factor = 1000
                    else if (unit == "m")                  factor = 60000
                    else                                   { print 0; exit }
                    printf "%.2f\n", value * factor
                    exit
                }
            }
            print 0
        }'
}

# Parse Hyperfoil results and generate JSON
# Usage: parse_hyperfoil_results <log_file> <phase_name> <threads> <connections> <duration>
parse_hyperfoil_results() {
    local log_file=$1
    local phase_name=$2
    local threads=$3
    local connections=$4
    local duration=$5
    
    if [ ! -f "$log_file" ]; then
        log_error "Log file not found: $log_file"
        echo "{}"
        return 1
    fi
    
    # Hyperfoil colours the summary table and wraps each phase row over two
    # physical lines:
    #
    #   PHASE   METRIC   THROUGHPUT  REQUESTS  MEAN  STD_DEV  MAX  p50 ... ERRORS
    #                    BLOCKED     2xx       3xx   4xx      5xx  CACHE
    #   loadTest getFruits 59.22 req/s 302 81.32 ms ... 0  0  0
    #                      5.75 ms  297  0  0  0  0
    #
    # So: strip ANSI escapes first (a highlighted row would otherwise not
    # match "^loadTest"), then splice the continuation line back onto the
    # phase row so BLOCKED/2xx are available to the field offsets below.
    local plain_log
    plain_log=$(mktemp)
    sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' -e 's/\r//g' "$log_file" > "$plain_log"

    # Prefer the measured phase. The benchmark's warm-up phase is literally
    # named "warmup", and it is printed above "loadTest", so taking the first
    # matching row would report warm-up numbers. run-load-test.sh also passes
    # -PHIDE_WARMUP_PHASE=true, which normally keeps it out of the table
    # entirely; this ordering is the backstop.
    local phase_lineno
    phase_lineno=$(grep -nE "^(loadTest|main)[[:space:]]" "$plain_log" | head -1 | cut -d: -f1)
    if [ -z "$phase_lineno" ]; then
        phase_lineno=$(grep -nE "^warmup[[:space:]]" "$plain_log" | head -1 | cut -d: -f1)
        [ -n "$phase_lineno" ] && log_warn "Only a warmup row found in ${log_file}; reporting warm-up numbers"
    fi

    if [ -z "$phase_lineno" ]; then
        log_error "Could not find phase results in log: $log_file"
        log_error "Expected a summary row starting with 'main', 'loadTest' or 'warmup'"
        rm -f "$plain_log"
        echo "{}"
        return 1
    fi

    # Row plus its continuation line (the continuation is indented).
    local phase_line=$(awk -v n="$phase_lineno" '
        NR == n { row = $0 }
        NR == n + 1 && $0 ~ /^[[:space:]]+[0-9]/ { row = row " " $0 }
        END { print row }
    ' "$plain_log")
    rm -f "$plain_log"

    # Field offsets relative to the "req/s" token. Every latency column is two
    # tokens (value + unit), which keeps the offsets stable whether a value is
    # reported in ns, ms or s.
    #   +1 REQUESTS   +2 MEAN   +4 STD_DEV  +6 MAX    +8 p50   +10 p90
    #   +12 p99       +14 p99.9 +16 p99.99  +18 INVALID +19 TIMEOUTS +20 ERRORS
    #   +21 BLOCKED   +23 2xx   +24 3xx     +25 4xx   +26 5xx  +27 CACHE
    local throughput=$(echo "$phase_line" | awk '{for(i=1;i<=NF;i++) if($i=="req/s") print $(i-1)}')
    local total_requests=$(echo "$phase_line" | awk '{for(i=1;i<=NF;i++) if($i=="req/s") print $(i+1)}')
    local errors=$(echo "$phase_line" | awk '{for(i=1;i<=NF;i++) if($i=="req/s") print $(i+20)}')
    local success_2xx=$(echo "$phase_line" | awk '{for(i=1;i<=NF;i++) if($i=="req/s") print $(i+23)}')

    # Latency columns carry their own unit, which Hyperfoil scales per value
    # (ns / us / ms / s). Read the unit alongside the value and normalise to
    # milliseconds, otherwise a slow run reporting "1.24 s" would be recorded
    # as 1.24 ms and the two platforms would not be comparable.
    local latency_mean latency_p50 latency_p90 latency_p99
    latency_mean=$(hf_latency_ms "$phase_line" 2)
    latency_p50=$(hf_latency_ms "$phase_line" 8)
    latency_p90=$(hf_latency_ms "$phase_line" 10)
    latency_p99=$(hf_latency_ms "$phase_line" 12)

    # Guard against non-numeric captures so the generated JSON stays valid.
    local field
    for field in throughput total_requests latency_mean latency_p50 \
                 latency_p90 latency_p99 errors success_2xx; do
        if ! [[ "${!field}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            printf -v "$field" '%s' 0
        fi
    done

    # Convert duration to seconds (handle formats like "1h", "30m", "1h30m", "60s")
    local duration_sec=$(echo "$duration" | awk '
        {
            total = 0
            if (match($0, /([0-9]+)h/, arr)) total += arr[1] * 3600
            if (match($0, /([0-9]+)m/, arr)) total += arr[1] * 60
            if (match($0, /([0-9]+)s/, arr)) total += arr[1]
            print total
        }
    ')
    
    # If duration_sec is 0, try simple conversion (remove 's' suffix)
    if [ "$duration_sec" = "0" ]; then
        duration_sec=$(echo "$duration" | sed 's/s$//')
    fi
    
    # Generate JSON
    cat << EOF
{
    "phase_name": "${phase_name}",
    "configuration": {
        "threads": ${threads},
        "connections": ${connections},
        "duration": "${duration}",
        "duration_seconds": ${duration_sec}
    },
    "results": {
        "tool": "hyperfoil-jbang",
        "requests_total": ${total_requests},
        "requests_per_sec": ${throughput},
        "latency_mean_ms": ${latency_mean},
        "latency_p50_ms": ${latency_p50},
        "latency_p90_ms": ${latency_p90},
        "latency_p99_ms": ${latency_p99},
        "errors": ${errors},
        "success_2xx": ${success_2xx}
    }
}
EOF
    
    return 0
}

# ============================================================================
# Platform helpers (Kind / vanilla Kubernetes vs OpenShift)
# ============================================================================
# The shared manifests use upstream API groups only, so the same apply works
# on both platforms. These helpers pick the right CLI and decide whether the
# OpenShift-only extras in manifests/openshift/ may be applied.

# Resolve the kube CLI to use.
# Honours $KUBECTL, which may carry flags, e.g.
#   KUBECTL="kubectl --context kind-quarkus3-jvm-perf"
# Falls back to oc, then kubectl.
# Echoes the command; returns 1 if neither CLI is installed.
resolve_kube_cli() {
    if [ -n "${KUBECTL}" ]; then
        echo "${KUBECTL}"
        return 0
    fi
    if command -v oc >/dev/null 2>&1; then
        echo "oc"
        return 0
    fi
    if command -v kubectl >/dev/null 2>&1; then
        echo "kubectl"
        return 0
    fi
    log_error_color "Neither 'oc' nor 'kubectl' found on PATH"
    log_error_color "Install kubectl (https://kubernetes.io/docs/tasks/tools/)"
    log_error_color "or the OpenShift CLI (https://docs.openshift.com/container-platform/latest/cli_reference/openshift_cli/getting-started-cli.html),"
    log_error_color "or set KUBECTL to the command to use."
    return 1
}

# Detect the cluster platform. Echoes "openshift" or "kubernetes".
# Honours $PLATFORM when set to openshift|ocp|kubernetes|k8s|kind.
# Usage: detect_platform [kube_cli]
detect_platform() {
    local cli=${1:-}
    case "${PLATFORM:-auto}" in
        openshift|ocp)
            echo "openshift"
            return 0
            ;;
        kubernetes|k8s|kind)
            echo "kubernetes"
            return 0
            ;;
        auto)
            ;;
        *)
            log_error_color "Invalid PLATFORM '${PLATFORM}'"
            log_error_color "Expected one of: auto, kind, kubernetes, openshift"
            return 1
            ;;
    esac

    if [ -z "$cli" ]; then
        cli=$(resolve_kube_cli) || return 1
    fi

    # The Route API group exists only on OpenShift.
    if $cli get --raw /apis/route.openshift.io/v1 >/dev/null 2>&1; then
        echo "openshift"
    else
        echo "kubernetes"
    fi
}

# True when the cluster has the Prometheus Operator ServiceMonitor CRD.
# Usage: has_servicemonitor_crd [kube_cli]
has_servicemonitor_crd() {
    local cli=${1:-}
    if [ -z "$cli" ]; then
        cli=$(resolve_kube_cli) || return 1
    fi
    $cli get --raw /apis/monitoring.coreos.com/v1 >/dev/null 2>&1
}

# Verify the cluster is reachable, with an actionable message if not.
# Usage: check_cluster_connection <kube_cli> [platform]
check_cluster_connection() {
    local cli=$1
    local platform=${2:-kubernetes}

    if $cli version >/dev/null 2>&1 || $cli get --raw /version >/dev/null 2>&1; then
        return 0
    fi

    log_error_color "Cannot reach the cluster using: ${cli}"
    if [ "$platform" = "openshift" ]; then
        log_error_color "Log in first:  oc login --token=<token> --server=<api-url>"
    else
        log_error_color "Check your kubeconfig context:  kubectl config get-contexts"
        log_error_color "For Kind:  kubectl cluster-info --context kind-<cluster-name>"
    fi
    return 1
}

# Render a {{PLACEHOLDER}} template to stdout.
# Usage: render_template <template-file> KEY=VALUE [KEY=VALUE ...]
# Note: values must not contain the '|' character (sed delimiter).
render_template() {
    local template=$1
    shift

    validate_file "$template" "Template" || return 1

    local -a sed_args=()
    local pair key value
    for pair in "$@"; do
        key="${pair%%=*}"
        value="${pair#*=}"
        if [[ "$value" == *"|"* ]]; then
            log_error_color "Template value for ${key} contains '|', which is not supported: ${value}"
            return 1
        fi
        sed_args+=(-e "s|{{${key}}}|${value}|g")
    done

    sed "${sed_args[@]}" "$template"
}

# Warn about any placeholder left unsubstituted in rendered output.
# Usage: check_rendered <file> <description>
check_rendered() {
    local file=$1
    local description=${2:-"Rendered template"}
    # Comment lines are skipped: both the manifest and Hyperfoil templates
    # document their own placeholders in header comments.
    local leftovers
    leftovers=$(grep -v '^[[:space:]]*#' "$file" 2>/dev/null \
        | grep -oE '\{\{[A-Z_]+\}\}' | sort -u | tr '\n' ' ')
    if [ -n "$leftovers" ]; then
        log_error_color "${description} still contains unsubstituted placeholders: ${leftovers}"
        return 1
    fi
    return 0
}

# Ensure a namespace/project exists, creating it if necessary.
# Usage: ensure_namespace <kube_cli> <platform> <namespace>
ensure_namespace() {
    local cli=$1
    local platform=$2
    local namespace=$3

    if [ -z "$namespace" ]; then
        log_error_color "Namespace is empty"
        return 1
    fi

    if $cli get namespace "$namespace" >/dev/null 2>&1; then
        log_info_color "Using existing namespace: ${namespace}"
        return 0
    fi

    log_info_color "Creating namespace: ${namespace}"
    if [ "$platform" = "openshift" ]; then
        $cli new-project "$namespace" >/dev/null
    else
        $cli create namespace "$namespace" >/dev/null
    fi
}

# Made with Bob
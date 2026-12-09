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
    
    # Extract the phase line from Hyperfoil output.
    # Order matters: Hyperfoil prints phases in execution order, so "warmup"
    # appears BEFORE "main". Grepping for all three and taking head -1 would
    # report the warmup numbers as the benchmark result. Prefer the measured
    # phase and only fall back to warmup if there is nothing else.
    local phase_lineno=""
    local candidate
    for candidate in main loadTest warmup; do
        phase_lineno=$(grep -nE "^${candidate}[[:space:]]" "$log_file" | head -1 | cut -d: -f1)
        [ -n "$phase_lineno" ] && break
    done

    if [ -z "$phase_lineno" ]; then
        log_error "Could not find phase results in log: $log_file"
        echo "{}"
        return 1
    fi

    # Hyperfoil colourises its output, so rows carry ANSI escapes. Strip them:
    # the reset sequence is glued to the final column and would otherwise end
    # up inside a JSON number (e.g. "success_2xx": 1837<ESC>[0m).
    local strip_ansi='s/\x1b\[[0-9;]*m//g'

    local phase_line
    phase_line=$(sed -n "${phase_lineno}p" "$log_file" | sed "$strip_ansi")

    # Hyperfoil wraps each phase row: the 2xx/3xx/4xx/5xx counts land on the
    # following line, so they are not reachable from $phase_line.
    local cont_line
    cont_line=$(sed -n "$((phase_lineno + 1))p" "$log_file" | sed "$strip_ansi")
    
    # Parse values from the Hyperfoil stats row.
    #
    # The row has a fixed COLUMN layout, but a variable TOKEN layout, because
    # every duration is printed as "<value> <unit>" and the unit changes with
    # magnitude (ns / us / ms / s). Anchoring on literal tokens is therefore
    # unsafe: the previous implementation keyed off "ns" to find ERRORS, which
    # silently produced empty fields (and invalid JSON) as soon as BLOCKED was
    # non-zero and printed as "6.81 ms". It also assumed every latency was in
    # ms, so a run reporting "2.39 s" was recorded as 2.39 ms - off by 1000x.
    #
    # Columns, in order:
    #   1 PHASE  2 METRIC  3-4 THROUGHPUT  5 REQUESTS  6-7 MEAN  8-9 STD_DEV
    #   10-11 MAX  12-13 p50  14-15 p90  16-17 p99  18-19 p99.9  20-21 p99.99
    #   22 INVALID  23 TIMEOUTS  24 ERRORS  25-26 BLOCKED  27 2xx (if unwrapped)
    local parsed
    parsed=$(echo "$phase_line" | awk '
        function toms(v, u) {
            if (u == "ns")               return v / 1000000.0
            if (u == "us" || u == "\xc2\xb5s") return v / 1000.0
            if (u == "ms")               return v
            if (u == "s")                return v * 1000.0
            return v
        }
        {
            printf "%s %s %.2f %.2f %.2f %.2f %s %s\n",
                   $3, $5, toms($6,$7), toms($12,$13), toms($14,$15), toms($16,$17),
                   $24, ($27 == "" ? "-" : $27)
        }')

    local throughput total_requests latency_mean latency_p50 latency_p90 latency_p99 errors success_2xx
    read -r throughput total_requests latency_mean latency_p50 latency_p90 latency_p99 errors success_2xx <<< "$parsed"

    # When the terminal is narrow Hyperfoil wraps the row and the 2xx/3xx/4xx/5xx
    # counts land on the following line instead of in column 27.
    success_2xx=$(echo "$success_2xx" | grep -oE '^[0-9]+$' || true)
    if [ -z "$success_2xx" ]; then
        success_2xx=$(echo "$cont_line" | awk '{print $1}' | grep -oE '^[0-9]+$' || true)
    fi

    # Set defaults if parsing failed
    throughput=${throughput:-0}
    total_requests=${total_requests:-0}
    latency_mean=${latency_mean:-0}
    latency_p50=${latency_p50:-0}
    latency_p90=${latency_p90:-0}
    latency_p99=${latency_p99:-0}
    errors=${errors:-0}
    success_2xx=${success_2xx:-0}
    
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

# Made with Bob
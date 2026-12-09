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
#
# Hyperfoil prints one block per phase, each spanning two lines:
#
#   PHASE     METRIC        THROUGHPUT  REQUESTS  MEAN     STD_DEV  MAX  p50 ... ERRORS  BLOCKED
#                           2xx         3xx       4xx      5xx      CACHE
#   loadTest  getAllFruits  27.99 req/s      613  6.88 s   1.26 s   ...       0    0 ns
#                                     613        0        0       0        0
#
# Two things make naive parsing wrong, and both produced bad numbers before:
#
#   1. The warmup phase is printed first, so taking the first matching line
#      reports warmup throughput as the load test result.
#   2. Each latency carries its own unit (ns/us/ms/s/m). Under load Hyperfoil
#      switches to seconds, so assuming milliseconds understates latency by
#      1000x exactly when the system is most stressed.
#
# This parser selects the requested phase by name and normalises every latency
# to milliseconds using the unit Hyperfoil actually printed.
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

    # Strip ANSI colour codes, which Hyperfoil emits around the table.
    local parsed
    parsed=$(sed 's/\x1b\[[0-9;]*m//g' "$log_file" | awk -v phase="$phase_name" '
        function is_num(x) { return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }
        # Never let a non-numeric token through: it would produce invalid
        # JSON downstream and silently blank out every field.
        function num(x)    { return is_num(x) ? x + 0 : 0 }
        function to_ms(v, u) {
            if (!is_num(v)) return 0
            if (u == "ns")               return v / 1000000.0
            if (u == "us" || u == "\xc2\xb5s") return v / 1000.0
            if (u == "ms")               return v
            if (u == "s")                return v * 1000.0
            if (u == "m")                return v * 60000.0
            if (u == "h")                return v * 3600000.0
            return v
        }
        # A phase stats line is identified by the "req/s" marker in field 4.
        $4 == "req/s" {
            # Prefer the requested phase; keep the first line seen as a
            # fallback so a renamed phase still yields something.
            if ($1 != phase && found) next
            if ($1 != phase && fallback_found) next

            rps = num($3); reqs = num($5)
            mean = to_ms($6, $7)
            stddev = to_ms($8, $9)
            max  = to_ms($10, $11)
            p50  = to_ms($12, $13)
            p90  = to_ms($14, $15)
            p99  = to_ms($16, $17)
            invalid = num($22); timeouts = num($23); errors = num($24)

            # BLOCKED is the last column on this line, as a value+unit pair -
            # but only when it is narrow enough to fit. A wide value such as
            # "840.07 ms" wraps onto the continuation line instead, shifting
            # everything after it. Handle both layouts.
            blocked = (NF >= 26) ? to_ms($25, $26) : 0

            # The continuation line carries: [blocked value+unit, if it
            # wrapped] 2xx 3xx 4xx 5xx CACHE. Anchoring on the LAST five
            # fields reads the status counts correctly either way.
            s2xx = s3xx = s4xx = s5xx = 0
            if ((getline nxt) > 0) {
                # Trim both ends first: the line is indented, and stripping
                # the trailing ANSI reset leaves trailing blanks. Either one
                # would add an empty field and shift the anchor below.
                gsub(/^[ \t]+|[ \t]+$/, "", nxt)
                n = split(nxt, a, /[ \t]+/)
                if (n >= 5) {
                    s2xx = num(a[n-4]); s3xx = num(a[n-3])
                    s4xx = num(a[n-2]); s5xx = num(a[n-1])
                    # Blocked wrapped onto this line: value+unit lead it.
                    if (n >= 7 && blocked == 0) blocked = to_ms(a[n-6], a[n-5])
                }
            }

            if ($1 == phase) { found = 1; matched_phase = $1 }
            else             { fallback_found = 1; matched_phase = $1 }
        }
        END {
            if (!found && !fallback_found) exit 1
            printf "%s|%s|%s|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%s|%s|%s|%s|%s|%s|%s|%.3f\n",
                   matched_phase, rps, reqs, mean, stddev, max, p50, p90, p99,
                   invalid, timeouts, errors, s2xx, s3xx, s4xx, s5xx, blocked
        }
    ')

    if [ -z "$parsed" ]; then
        log_error "Could not find phase '${phase_name}' results in log: $log_file"
        echo "{}"
        return 1
    fi

    local matched rps reqs mean stddev max p50 p90 p99 invalid timeouts errors s2xx s3xx s4xx s5xx blocked
    IFS='|' read -r matched rps reqs mean stddev max p50 p90 p99 \
                   invalid timeouts errors s2xx s3xx s4xx s5xx blocked <<< "$parsed"

    if [ "$matched" != "$phase_name" ]; then
        log_warn "Phase '${phase_name}' not found; reporting phase '${matched}' instead"
    fi

    # Default anything that failed to parse, so the JSON stays valid.
    rps=${rps:-0};         reqs=${reqs:-0}
    mean=${mean:-0};       stddev=${stddev:-0};   max=${max:-0}
    p50=${p50:-0};         p90=${p90:-0};         p99=${p99:-0}
    invalid=${invalid:-0}; timeouts=${timeouts:-0}; errors=${errors:-0}
    s2xx=${s2xx:-0};       s3xx=${s3xx:-0};       s4xx=${s4xx:-0}; s5xx=${s5xx:-0}
    blocked=${blocked:-0}

    # Convert duration to seconds (handles "1h", "30m", "1h30m", "60s")
    local duration_sec
    duration_sec=$(echo "$duration" | awk '
        {
            total = 0
            if (match($0, /([0-9]+)h/, arr)) total += arr[1] * 3600
            if (match($0, /([0-9]+)m/, arr)) total += arr[1] * 60
            if (match($0, /([0-9]+)s/, arr)) total += arr[1]
            print total
        }
    ')
    if [ "$duration_sec" = "0" ] || [ -z "$duration_sec" ]; then
        duration_sec=$(echo "$duration" | sed 's/s$//')
    fi

    cat << EOF
{
    "phase_name": "${matched}",
    "configuration": {
        "threads": ${threads},
        "connections": ${connections},
        "duration": "${duration}",
        "duration_seconds": ${duration_sec}
    },
    "results": {
        "tool": "hyperfoil-jbang",
        "requests_total": ${reqs},
        "requests_per_sec": ${rps},
        "latency_mean_ms": ${mean},
        "latency_stddev_ms": ${stddev},
        "latency_max_ms": ${max},
        "latency_p50_ms": ${p50},
        "latency_p90_ms": ${p90},
        "latency_p99_ms": ${p99},
        "invalid": ${invalid},
        "timeouts": ${timeouts},
        "errors": ${errors},
        "blocked_ms": ${blocked},
        "success_2xx": ${s2xx},
        "status_3xx": ${s3xx},
        "status_4xx": ${s4xx},
        "status_5xx": ${s5xx}
    }
}
EOF

    return 0
}

# Made with Bob
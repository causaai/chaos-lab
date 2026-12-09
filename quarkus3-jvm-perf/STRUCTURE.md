# Benchmarks Git Repository Structure

This document describes the structure and contents of the benchmarks_git repository.

## Directory Structure

```
benchmarks_git/
├── README.md                          # Main documentation
├── STRUCTURE.md                       # This file
├── VARIABLE_LOAD_SESSION_GUIDE.md     # Multi-phase variable load guide
├── run-benchmark.sh                   # Main benchmark orchestration script
├── config.env                         # Main configuration file
├── manifests/                         # Kubernetes/OpenShift manifests ONLY
│   ├── app-template.yaml             # Shared Service + Deployment (portable)
│   ├── postgresql.yaml               # PostgreSQL database (portable)
│   └── openshift/                    # OpenShift-only - do NOT apply to Kind
│       ├── route-template.yaml       # External access via an OpenShift Route
│       └── servicemonitor-template.yaml # Prometheus Operator scrape config
├── load-profiles/                     # Hyperfoil load profiles (not cluster resources)
│   ├── fixed-load-hf.yml             # Fixed-load profile: warmup, settle, measured
│   ├── variable-load-4h.hf.yml       # 4-hour variable load (reference, see note)
│   └── variable-load-24h.hf.yml      # 24-hour variable load (reference, see note)
└── scripts/                           # Deployment, testing, and analysis scripts
    ├── deploy-app.sh                 # Deploy applications (Kind and OpenShift)
    ├── measure-startup.sh            # Measure application startup time
    ├── measure-memory.sh             # Measure memory usage (RSS)
    ├── run-load-test.sh              # Run load tests (Kind and OpenShift)
    ├── run-variable-load-multi-phase.sh # Multi-phase variable load test
    ├── common-utils.sh               # Logging, platform detection, templating, parsing
    ├── perf/
    │   └── perf-test-ootb-vs-tuned.sh # OOTB vs Tuned comparison workflow
    └── results-tools/                # Results analysis tools
        ├── compare-all.sh            # Compare all runtimes and scenarios
        ├── compare-sessions.sh       # Compare two sessions phase-by-phase
        ├── aggregate-session.sh      # Aggregate metrics across iterations
        ├── analyze-session.sh        # Within-session variability
        ├── consolidate-session.sh    # Consolidate session output
        ├── combine-sessions.sh       # Combine multiple sessions
        ├── regenerate-metrics.sh     # Recompute metrics from raw logs
        ├── generate-report.sh        # Generate HTML reports
        ├── generate-session-report.sh # Per-session HTML report
        └── generate-final-reports.sh # Final consolidated reports
```

## Platform Split

`manifests/app-template.yaml` and `manifests/postgresql.yaml` use upstream
Kubernetes API groups only and apply unchanged on Kind / vanilla Kubernetes and
on OpenShift. The Route (`route.openshift.io/v1`) and ServiceMonitor
(`monitoring.coreos.com/v1`) resources are kept in `manifests/openshift/`
because neither API exists on a default Kind cluster. `scripts/deploy-app.sh`
detects the platform and applies the extras only where the API is present.

See [README.md](README.md) for the full compatibility verdict.

## Source Mapping

### From `docs/benchmark-images/`
Image build tooling (`build-all-images.sh`, `dockerfiles/`) is **not** currently
checked out in this directory. Pre-built images are pulled from quay.io. The
build tooling exists in git history at
`spring-quarkus-perf-comparison/image-build/`, along with
The two variable-load profiles have been restored from that history into
`load-profiles/`. Neither is referenced by any script —
`run-variable-load-multi-phase.sh` generates its Hyperfoil config inline — so
they serve as reference traffic shapes. See the note in
[README.md](README.md#multi-phase-variable-load) before using them.

### From `docs/openshift-benchmark/`
- `config.env` → `config.env` (top level)
- `manifests/app-template.yaml` → `manifests/app-template.yaml`
- `manifests/postgresql.yaml` → `manifests/postgresql.yaml`
- `scripts/deploy-app.sh` → `scripts/deploy-app.sh`
- `scripts/measure-*.sh` → `scripts/measure-*.sh`
- `scripts/run-load-test.sh` → `scripts/run-load-test.sh`
- `scripts/run-variable-load-multi-phase.sh` → `scripts/run-variable-load-multi-phase.sh`
- `run-benchmark.sh` → `run-benchmark.sh` (top level)
- `results-tools/*` → `scripts/results-tools/*`

## File Counts

- **Top Level:** 1 benchmark script, 1 config file, 3 documentation files
- **Manifests:** 2 portable manifests + 2 OpenShift-only templates
- **Load profiles:** 3 Hyperfoil profiles (1 wired into tooling, 2 reference)
- **Scripts:** 5 deployment/testing scripts, 1 shared utility library,
  1 perf workflow, 10 results-analysis tools

## Key Features

### Portable Manifests
Shared manifests apply unchanged to Kind / vanilla Kubernetes and OpenShift;
platform-specific resources are isolated in `manifests/openshift/`.
`manifests/` holds cluster resources only — Hyperfoil load profiles are
workstation-side inputs to the load generator and live in `load-profiles/`.

### End-to-End Benchmarking
The `run-benchmark.sh` script orchestrates complete benchmark workflows:
- Deploys applications with different configurations
- Runs multiple test types (startup, memory, load)
- Supports multiple iterations for statistical significance
- Generates comprehensive metrics and reports
- Compares performance across runtimes and scenarios

### Multi-Phase Variable Load Testing
Uses `run-variable-load-multi-phase.sh` for realistic workload simulation:
- Multiple phases with different load intensities
- Configurable duration and thread counts
- Supports both read and write operations
- Generates metrics for Kruize analysis

### PostgreSQL Database
Standard PostgreSQL deployment used by benchmark applications:
- `postgresql.yaml` - PostgreSQL database for data persistence

### Results Analysis
Comprehensive analysis tools in `scripts/results-tools/`:
- Compare all runtimes and scenarios
- Generate detailed comparison reports
- Create HTML reports for visualization

## Dependencies

The `run-benchmark.sh` script requires:
- OpenShift CLI (`oc`)
- `jq` for JSON processing
- JBang (for load testing)
- All manifests in `manifests/`
- All scripts in `scripts/`
- Results analysis tools in `scripts/results-tools/`

## Usage

See [README.md](README.md) for detailed usage instructions.
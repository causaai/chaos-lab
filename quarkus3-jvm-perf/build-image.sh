#!/usr/bin/env bash
# =============================================================================
# build-image.sh — Build the quarkus3-jvm-perf container image
#
# The Dockerfile is multi-stage and builds the application with Maven inside
# the image, so no local `mvn package` is needed first.
#
# The image is built under a bare local name (no registry prefix), which is
# what both manifests/deploy-kind.yaml and manifests/deploy.yaml reference:
#
#   quarkus3-jvm-perf:1.0.0
#
# Set REGISTRY to additionally tag (and optionally push) to a registry:
#
#   REGISTRY=quay.io/myorg ./build-image.sh --push
#     -> quay.io/myorg/quarkus3-jvm-perf:1.0.0
#
# Usage:
#   ./build-image.sh                 # build quarkus3-jvm-perf:1.0.0
#   ./build-image.sh --push          # build, then push (requires REGISTRY)
#   IMAGE_TAG=dev ./build-image.sh   # build quarkus3-jvm-perf:dev
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

IMAGE_NAME="${IMAGE_NAME:-quarkus3-jvm-perf}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
REGISTRY="${REGISTRY:-}"
PUSH="false"

LOCAL_IMAGE="${IMAGE_NAME}:${IMAGE_TAG}"
REMOTE_IMAGE=""
[ -n "${REGISTRY}" ] && REMOTE_IMAGE="${REGISTRY}/${IMAGE_NAME}:${IMAGE_TAG}"

RED='\033[0;31m'; GREEN='\033[0;32m'; BLUE='\033[0;34m'; NC='\033[0m'
print_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

usage() {
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --push) PUSH="true"; shift ;;
        -h|--help) usage ;;
        *) print_error "Unknown option: $1"; usage ;;
    esac
done

# Container runtime
if command -v podman &> /dev/null; then
    CONTAINER_CMD="podman"
elif command -v docker &> /dev/null; then
    CONTAINER_CMD="docker"
else
    print_error "Neither podman nor docker found"
    exit 1
fi
print_info "Using ${CONTAINER_CMD}"

# -----------------------------------------------------------------------------
# Prometheus Micrometer support
#
# These are a safety net: quarkus-micrometer-registry-prometheus and the
# quarkus.micrometer.* config are already committed in pom.xml and
# application.yml, so both functions normally detect them and do nothing.
# They re-add the wiring if the sources are ever reset, which is what keeps
# /q/metrics (scraped by manifests/monitoring.yaml) available.
# -----------------------------------------------------------------------------
add_micrometer_deps() {
    if grep -q "quarkus-micrometer-registry-prometheus" pom.xml; then
        print_info "Prometheus Micrometer dependencies already present"
        return 0
    fi

    print_info "Adding Prometheus Micrometer dependencies to pom.xml..."
    cp pom.xml pom.xml.backup

    # Insert before the closing tag of the MAIN <dependencies> block, not the
    # one inside <dependencyManagement>.
    awk '
    /<dependencyManagement>/ { in_dep_mgmt=1 }
    /<\/dependencyManagement>/ { in_dep_mgmt=0 }
    /<dependencies>/ && !in_dep_mgmt { in_deps=1 }
    {
        if (/<\/dependencies>/ && in_deps && !in_dep_mgmt) {
            print "        <!-- Micrometer Prometheus Registry -->"
            print "        <dependency>"
            print "            <groupId>io.quarkus</groupId>"
            print "            <artifactId>quarkus-micrometer</artifactId>"
            print "        </dependency>"
            print "        <dependency>"
            print "            <groupId>io.quarkus</groupId>"
            print "            <artifactId>quarkus-micrometer-registry-prometheus</artifactId>"
            print "        </dependency>"
            in_deps=0
            inserted=1
        }
        print
    }
    END { if (!inserted) exit 3 }
    ' pom.xml.backup > pom.xml

    if [ $? -eq 0 ]; then
        print_success "Added Prometheus Micrometer dependencies"
        rm pom.xml.backup
    else
        print_error "No main <dependencies> section found in pom.xml"
        mv pom.xml.backup pom.xml
        return 1
    fi
}

add_micrometer_config() {
    local config_file="src/main/resources/application.yml"
    [ -f "$config_file" ] || { print_info "No application.yml, skipping"; return 0; }

    if grep -q "micrometer" "$config_file"; then
        print_info "Micrometer configuration already present"
        return 0
    fi

    print_info "Adding Prometheus Micrometer configuration..."
    cp "$config_file" "${config_file}.backup"

    # Insert INSIDE the top-level "quarkus:" mapping. Appending to the end of
    # the file would nest the block under the trailing "%prod": profile,
    # producing %prod.micrometer rather than quarkus.micrometer.
    awk '
    !inserted && /^quarkus:[[:space:]]*$/ {
        print
        print "  # Micrometer Prometheus Configuration"
        print "  micrometer:"
        print "    enabled: true"
        print "    export:"
        print "      prometheus:"
        print "        enabled: true"
        print "        path: /q/metrics"
        print "    binder:"
        print "      jvm: true"
        print "      http-server:"
        print "        enabled: true"
        print "      http-client:"
        print "        enabled: true"
        print "      system: true"
        inserted=1
        next
    }
    { print }
    END { if (!inserted) exit 3 }
    ' "${config_file}.backup" > "$config_file"

    if [ $? -eq 0 ]; then
        print_success "Added Prometheus Micrometer configuration"
        rm "${config_file}.backup"
    else
        print_error "No top-level 'quarkus:' key found in ${config_file}"
        mv "${config_file}.backup" "$config_file"
        return 1
    fi
}

echo "========================================================================"
echo "  quarkus3-jvm-perf — Image Builder"
echo "========================================================================"
print_info "Local image:  ${LOCAL_IMAGE}"
[ -n "${REMOTE_IMAGE}" ] && print_info "Remote image: ${REMOTE_IMAGE}"

add_micrometer_deps
add_micrometer_config

print_info "Building (Maven runs inside the image, this takes a few minutes)..."
${CONTAINER_CMD} build -f Dockerfile -t "${LOCAL_IMAGE}" .
print_success "Built ${LOCAL_IMAGE}"

if [ -n "${REMOTE_IMAGE}" ]; then
    ${CONTAINER_CMD} tag "${LOCAL_IMAGE}" "${REMOTE_IMAGE}"
    print_success "Tagged ${REMOTE_IMAGE}"
fi

if [ "${PUSH}" = "true" ]; then
    if [ -z "${REMOTE_IMAGE}" ]; then
        print_error "--push requires REGISTRY to be set, e.g. REGISTRY=quay.io/myorg $0 --push"
        exit 1
    fi
    print_info "Pushing ${REMOTE_IMAGE}..."
    ${CONTAINER_CMD} push "${REMOTE_IMAGE}"
    print_success "Pushed ${REMOTE_IMAGE}"
fi

echo ""
echo "Next steps:"
echo "  kind:      ./deploy.sh kind"
echo "  OpenShift: ./deploy.sh openshift"
echo "  Local run: ${CONTAINER_CMD} run -p 8080:8080 ${LOCAL_IMAGE}"
echo ""

# Made with Bob

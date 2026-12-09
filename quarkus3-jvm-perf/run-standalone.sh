#!/usr/bin/env bash
# =============================================================================
# run-standalone.sh — Build and run quarkus3-jvm-perf locally using Maven
#
# Usage:
#   ./run-standalone.sh                  # Run in dev mode (hot reload)
#   ./run-standalone.sh build            # Build only (produces the fast-jar)
#   ./run-standalone.sh prod             # Run the packaged jar
#   ./run-standalone.sh test             # Run the test suite
#
# Dev mode uses Quarkus Dev Services, which starts a PostgreSQL container
# automatically (see quarkus.datasource.devservices in application.yml), so a
# container runtime must be running.
#
# Prod mode has no Dev Services: point it at a database with
#   QUARKUS_DATASOURCE_JDBC_URL=jdbc:postgresql://localhost:5432/fruits
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

MODE="${1:-dev}"

case "$MODE" in
  dev)
    echo ">>> Starting quarkus3-jvm-perf in DEV mode (hot reload) on http://localhost:8080"
    echo ">>> Dev Services will start PostgreSQL automatically"
    ./mvnw quarkus:dev -Dquarkus.http.port=8080
    ;;

  build)
    echo ">>> Building quarkus3-jvm-perf (fast-jar)"
    ./mvnw -B -DskipTests clean package
    echo ">>> Build complete: target/quarkus-app/quarkus-run.jar"
    ;;

  prod)
    echo ">>> Building and running quarkus3-jvm-perf in PROD mode"
    ./mvnw -B -DskipTests clean package
    QUARKUS_PROFILE="${QUARKUS_PROFILE:-prod}" \
    java \
      -XX:+UseContainerSupport \
      -XX:MaxRAMPercentage=70.0 \
      -XX:+UseG1GC \
      -XX:+HeapDumpOnOutOfMemoryError \
      -XX:HeapDumpPath=/tmp/heapdump.hprof \
      -jar target/quarkus-app/quarkus-run.jar
    ;;

  test)
    echo ">>> Running the quarkus3-jvm-perf test suite"
    echo ">>> Dev Services will start PostgreSQL automatically"
    ./mvnw -B test
    ;;

  *)
    echo "Unknown mode: $MODE"
    echo "Usage: $0 [dev|build|prod|test]"
    exit 1
    ;;
esac

# Made with Bob

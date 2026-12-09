# =============================================================================
# quarkus3-jvm-perf — Dockerfile
#
# Stage 1: Maven build on UBI OpenJDK 21 (Red Hat registry, security compliant)
# Stage 2: Runtime on UBI OpenJDK 21 JRE (smallest footprint, non-root)
#
# The application is built inside the image, so no local `mvn package` is
# required before `docker build`.
#
# Security rules enforced:
#   - All images from the Red Hat registry
#   - Non-root USER 185 (the UBI OpenJDK default user)
#   - No hardcoded secrets (all via env / ConfigMap)
# =============================================================================

# ── Stage 1: Build ────────────────────────────────────────────────────────────
FROM registry.access.redhat.com/ubi9/openjdk-21:1.21 AS builder

USER root
WORKDIR /build

# Cache Maven dependencies before copying source, so source-only edits do not
# re-resolve the whole dependency tree.
COPY pom.xml .
RUN mvn -B -q -e -DskipTests dependency:go-offline || true

# Build the Quarkus fast-jar. fast-jar (rather than uber-jar) produces a
# quarkus-run.jar entry point alongside lib/ and app/ directories, which
# layer efficiently in the runtime image.
COPY src ./src
RUN mvn -B -DskipTests package

# ── Stage 2: Runtime ─────────────────────────────────────────────────────────
FROM registry.access.redhat.com/ubi9/openjdk-21-runtime:1.21

# JVM tuning:
#   - Container-aware heap sizing (MaxRAMPercentage rather than a fixed -Xmx,
#     which would sit at the container limit and risk an OOM kill under load)
#   - Heap dump on OOM for post-mortem analysis
#   - GC logging for benchmark visibility
ENV JAVA_OPTS_APPEND="\
    -XX:+UseContainerSupport \
    -XX:MaxRAMPercentage=75.0 \
    -XX:+HeapDumpOnOutOfMemoryError \
    -XX:HeapDumpPath=/dumps/heapdump.hprof \
    -Xlog:gc*:file=/dumps/gc.log:time,uptime,level,tags:filecount=4,filesize=20m \
    -Dfile.encoding=UTF-8"

WORKDIR /deployments

# Copy the Quarkus fast-jar artefacts from the build stage
COPY --from=builder /build/target/quarkus-app/lib/            ./lib/
COPY --from=builder /build/target/quarkus-app/app/            ./app/
COPY --from=builder /build/target/quarkus-app/quarkus/        ./quarkus/
COPY --from=builder /build/target/quarkus-app/quarkus-run.jar ./quarkus-run.jar

# Directories for heap dumps and GC logs (match volume mounts in the manifests)
USER root
RUN mkdir -p /dumps /logs \
 && chown -R 185:0 /deployments /dumps /logs \
 && chmod -R g=u /deployments /dumps /logs

USER 185

# Quarkus HTTP port (configurable via QUARKUS_HTTP_PORT)
EXPOSE 8080

# Shell form so $JAVA_OPTS_APPEND is expanded at runtime. The exec-form
# ENTRYPOINT ["java","-jar",...] ignores it entirely: JAVA_OPTS_APPEND is a
# convention of the UBI run-java.sh launcher, not of the JVM. With exec form
# the heap settings below (and any JAVA_OPTS_APPEND set via ConfigMap) are
# silently dropped and the JVM falls back to 25% of host RAM.
ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS_APPEND -jar /deployments/quarkus-run.jar"]

# Made with Bob

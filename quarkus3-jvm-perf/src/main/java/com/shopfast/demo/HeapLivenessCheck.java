package com.shopfast.demo;

import com.shopfast.pricing.QuoteCacheAdmin;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;
import org.eclipse.microprofile.config.inject.ConfigProperty;
import org.eclipse.microprofile.health.HealthCheck;
import org.eclipse.microprofile.health.HealthCheckResponse;
import org.eclipse.microprofile.health.Liveness;

/**
 * Liveness probe: reports DOWN once heap utilisation reaches
 * {@code demo.liveness.heap-fail-ratio} (default 90%).
 *
 * <p>This is what makes Kubernetes restart the pod during the incident, and
 * therefore what makes the restart count a before/after signal: while the
 * quote cache leaks, the pod restarts repeatedly; once the cache is bounded,
 * heap never reaches the threshold and the restart count stops climbing.
 *
 * <p>Why a liveness probe rather than letting the JVM run out of memory: the
 * leak is fast. Measured at 2.44 MB/s against a 160 MB heap, the gap between
 * crossing the 80% alert threshold and exhausting the heap is only ~13s. A
 * real OutOfMemoryError would kill the pod before
 * {@code QuarkusPerfHighHeapUsage} (which has {@code for: 1m}) could fire, so
 * the incident would never reach Causa. The safety brake holds heap at ~91%
 * instead, the alert fires, and this probe then restarts the pod a controlled
 * interval later — see the livenessProbe timing in k8s/deployment.yaml.
 */
@Liveness
@ApplicationScoped
public class HeapLivenessCheck implements HealthCheck {

    @ConfigProperty(name = "demo.liveness.heap-fail-ratio", defaultValue = "0.90")
    double heapFailRatio;

    @Inject
    QuoteCacheAdmin quoteCache;

    @Override
    public HealthCheckResponse call() {
        double usedRatio = CheckoutTrafficSimulator.heapUsedRatio();
        boolean healthy = usedRatio < heapFailRatio;

        Runtime rt = Runtime.getRuntime();
        return HealthCheckResponse.named("shopfast/heap")
                .status(healthy)
                .withData("heap.used.pct", String.format("%.1f%%", usedRatio * 100))
                .withData("heap.used.mb", (rt.totalMemory() - rt.freeMemory()) / (1024 * 1024))
                .withData("heap.max.mb", rt.maxMemory() / (1024 * 1024))
                .withData("threshold.pct", String.format("%.0f%%", heapFailRatio * 100))
                .withData("quote.cache.entries", quoteCache.entryCount())
                .withData("quote.cache.mb", quoteCache.approximateBytes() / (1024 * 1024))
                .build();
    }
}

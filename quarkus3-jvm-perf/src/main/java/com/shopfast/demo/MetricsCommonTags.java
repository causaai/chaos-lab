package com.shopfast.demo;

import io.micrometer.core.instrument.Tags;
import io.micrometer.core.instrument.config.MeterFilter;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.enterprise.inject.Produces;
import jakarta.inject.Singleton;
import org.eclipse.microprofile.config.inject.ConfigProperty;

/**
 * Stamps every meter with a common {@code application} tag.
 *
 * <p>Quarkus exposes no configuration property for Micrometer common tags, so
 * they have to be contributed through a {@link MeterFilter} bean.
 *
 * <p>The tag value is what the Prometheus alert rule in
 * {@code k8s/prometheus-rule.yaml} selects on
 * ({@code jvm_memory_used_bytes{application="quarkus-perf"}}), so changing it
 * means changing the rule too.
 */
@ApplicationScoped
public class MetricsCommonTags {

    @ConfigProperty(name = "demo.metrics.application-tag", defaultValue = "quarkus-perf")
    String applicationTag;

    @Produces
    @Singleton
    public MeterFilter applicationTagFilter() {
        return MeterFilter.commonTags(Tags.of("application", applicationTag));
    }
}

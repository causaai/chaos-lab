package com.shopfast.demo;

import com.shopfast.pricing.CartRequest;
import com.shopfast.pricing.PricingQuoteService;
import io.quarkus.scheduler.Scheduled;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;
import org.eclipse.microprofile.config.inject.ConfigProperty;
import org.jboss.logging.Logger;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.ArrayList;
import java.util.List;
import java.util.Random;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Generates steady synthetic checkout traffic against the Pricing Quote API so
 * the demo produces a realistic, gradual load profile without an external load
 * generator.
 *
 * <p>This class is part of the demo harness and is deliberately independent of
 * the pricing implementation: it only calls the public service API.
 *
 * <p>A heap safety brake stops generating load once heap utilisation reaches
 * {@code demo.load.heap-safety-ratio}. That keeps the JVM alive long enough for
 * an operator (or an automated agent) to observe the alert and diagnose it,
 * instead of the process dying with an OutOfMemoryError first.
 */
@ApplicationScoped
public class CheckoutTrafficSimulator {

    private static final Logger LOG = Logger.getLogger(CheckoutTrafficSimulator.class);

    private static final int DISTINCT_CARTS = 50;
    private static final String[] SKUS = {
            "SKU-TSHIRT-001", "SKU-JEANS-204", "SKU-SNEAKER-088", "SKU-JACKET-310",
            "SKU-SOCKS-012", "SKU-HAT-440", "SKU-SCARF-133", "SKU-BELT-077"
    };
    private static final String[] COUPONS = {null, null, null, "BLACKFRIDAY", "SAVE10"};

    private final Random random = new Random();
    private final AtomicBoolean paused = new AtomicBoolean(false);
    private final AtomicLong quotesGenerated = new AtomicLong();
    private final AtomicLong ticksSkipped = new AtomicLong();

    @Inject
    PricingQuoteService pricingQuoteService;

    @ConfigProperty(name = "demo.load.enabled", defaultValue = "true")
    boolean enabled;

    @ConfigProperty(name = "demo.load.requests-per-tick", defaultValue = "34")
    int requestsPerTick;

    @ConfigProperty(name = "demo.load.payload-kb", defaultValue = "50")
    int payloadKb;

    @ConfigProperty(name = "demo.load.heap-safety-ratio", defaultValue = "0.90")
    double heapSafetyRatio;

    @Scheduled(every = "${demo.load.interval:2s}", concurrentExecution = Scheduled.ConcurrentExecution.SKIP)
    void generateCheckoutTraffic() {
        if (!enabled || paused.get()) {
            return;
        }

        double heapRatio = heapUsedRatio();
        if (heapRatio >= heapSafetyRatio) {
            ticksSkipped.incrementAndGet();
            LOG.warnf("Heap safety brake engaged: heap at %.1f%% (limit %.1f%%). "
                            + "Skipping checkout traffic tick to keep the JVM alive.",
                    heapRatio * 100, heapSafetyRatio * 100);
            return;
        }

        for (int i = 0; i < requestsPerTick; i++) {
            pricingQuoteService.quote(randomCart(), payloadKb);
            quotesGenerated.incrementAndGet();
        }
    }

    /** Builds a plausible cart drawn from a small pool of recurring cart IDs. */
    private CartRequest randomCart() {
        String cartId = "CART-" + String.format("%04d", random.nextInt(DISTINCT_CARTS));

        int lineItems = 1 + random.nextInt(4);
        List<CartRequest.CartItem> items = new ArrayList<>(lineItems);
        for (int i = 0; i < lineItems; i++) {
            BigDecimal unitPrice = BigDecimal.valueOf(5 + random.nextDouble() * 95)
                    .setScale(2, RoundingMode.HALF_UP);
            items.add(new CartRequest.CartItem(
                    SKUS[random.nextInt(SKUS.length)], 1 + random.nextInt(3), unitPrice));
        }

        return new CartRequest(cartId, items, COUPONS[random.nextInt(COUPONS.length)]);
    }

    static double heapUsedRatio() {
        Runtime rt = Runtime.getRuntime();
        long max = rt.maxMemory();
        long used = rt.totalMemory() - rt.freeMemory();
        return max <= 0 ? 0.0 : (double) used / max;
    }

    public void pause() {
        paused.set(true);
    }

    public void resume() {
        paused.set(false);
    }

    public boolean isPaused() {
        return paused.get();
    }

    public boolean isEnabled() {
        return enabled;
    }

    public long getQuotesGenerated() {
        return quotesGenerated.get();
    }

    public long getTicksSkipped() {
        return ticksSkipped.get();
    }

    public double getHeapSafetyRatio() {
        return heapSafetyRatio;
    }
}

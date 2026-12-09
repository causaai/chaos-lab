package com.shopfast.pricing;

import io.quarkus.test.junit.QuarkusTest;
import jakarta.inject.Inject;
import org.junit.jupiter.api.Disabled;
import org.junit.jupiter.api.Test;

import java.math.BigDecimal;
import java.util.List;

import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * Regression test: the pricing quote cache must stay bounded.
 *
 * <p>Drives 10,000 quote requests across only 50 distinct carts. A correctly
 * bounded cache keys on the cart's content, so it retains at most a few dozen
 * entries and never more than its configured maximum. An unbounded cache keyed
 * on something unique per call retains one entry per request and grows without
 * limit.
 *
 * <p><b>Disabled on purpose.</b> This test fails against the current caching
 * implementation. It is committed ahead of the fix so the fix has an objective
 * pass/fail criterion. The validation engine enables it by removing the
 * {@code @Disabled} annotation below, then requires it to pass.
 *
 * <p>To run it manually:
 * <pre>
 *   # delete the @Disabled line, then
 *   ./mvnw test -Dtest=PricingQuoteCacheBoundednessTest
 * </pre>
 */
@QuarkusTest
@Disabled("enable to validate fix")
class PricingQuoteCacheBoundednessTest {

    private static final int DISTINCT_CARTS = 50;
    private static final int TOTAL_REQUESTS = 10_000;
    private static final int MAX_ALLOWED_ENTRIES = 1_000;

    /** Small payload so the test does not need a large heap to run. */
    private static final int PAYLOAD_KB = 1;

    @Inject
    PricingQuoteService pricingQuoteService;

    @Inject
    QuoteCacheAdmin quoteCache;

    @Test
    void cacheStaysBoundedAcrossRepeatedCarts() {
        quoteCache.clear();

        for (int i = 0; i < TOTAL_REQUESTS; i++) {
            pricingQuoteService.quote(cartFor(i % DISTINCT_CARTS), PAYLOAD_KB);
        }

        int entries = quoteCache.entryCount();
        assertTrue(entries <= MAX_ALLOWED_ENTRIES,
                () -> "Quote cache grew to " + entries + " entries after " + TOTAL_REQUESTS
                        + " requests across only " + DISTINCT_CARTS + " distinct carts. "
                        + "Expected at most " + MAX_ALLOWED_ENTRIES + ". The cache is unbounded: "
                        + "its key is not reusable across identical carts, so every request "
                        + "retains a new entry and the heap grows with traffic.");
    }

    /** Builds a deterministic cart so the same index always yields the same cart. */
    private static CartRequest cartFor(int index) {
        String cartId = "CART-" + String.format("%04d", index);
        return new CartRequest(
                cartId,
                List.of(new CartRequest.CartItem(
                        "SKU-TSHIRT-001", 1 + (index % 3), new BigDecimal("19.99"))),
                index % 5 == 0 ? "SAVE10" : null);
    }
}

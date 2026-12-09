package com.shopfast.pricing;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import jakarta.annotation.PostConstruct;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;
import org.eclipse.microprofile.config.inject.ConfigProperty;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.List;
import java.util.Random;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Calculates the final checkout price for a cart: subtotal, discount, tax,
 * shipping and total.
 *
 * <p>Quotes are rendered into a printable document that is relatively expensive
 * to produce, so completed quotes are cached to reduce checkout latency.
 */
@ApplicationScoped
public class PricingQuoteService implements QuoteCacheAdmin {

    /** Cache quotes to reduce checkout latency. */
    private static final ConcurrentHashMap<String, PricingQuote> QUOTE_CACHE = new ConcurrentHashMap<>();

    private static final BigDecimal TAX_RATE = new BigDecimal("0.0875");
    private static final BigDecimal FREE_SHIPPING_THRESHOLD = new BigDecimal("50.00");
    private static final BigDecimal STANDARD_SHIPPING = new BigDecimal("5.99");
    private static final BigDecimal COUPON_RATE = new BigDecimal("0.10");

    private static final Random RANDOM = new Random();

    /** Tracks bytes held by cached quotes so the gauge stays O(1). */
    private static final AtomicLong CACHED_BYTES = new AtomicLong();

    @Inject
    MeterRegistry meterRegistry;

    @ConfigProperty(name = "pricing.quote.rendered-kb", defaultValue = "50")
    int renderedKb;

    private Counter hitCounter;
    private Counter missCounter;

    @PostConstruct
    void registerMetrics() {
        Gauge.builder("pricing_quote_cache_entries", QUOTE_CACHE, ConcurrentHashMap::size)
                .description("Number of pricing quotes currently retained in the quote cache")
                .register(meterRegistry);

        Gauge.builder("pricing_quote_cache_bytes", CACHED_BYTES, AtomicLong::get)
                .description("Approximate heap held by retained pricing quotes, in bytes")
                .register(meterRegistry);

        hitCounter = Counter.builder("pricing_quote_cache_requests")
                .tag("result", "hit")
                .description("Pricing quote cache lookups served from cache")
                .register(meterRegistry);

        missCounter = Counter.builder("pricing_quote_cache_requests")
                .tag("result", "miss")
                .description("Pricing quote cache lookups that required a fresh calculation")
                .register(meterRegistry);
    }

    /**
     * Produces a pricing quote for the supplied cart using the configured
     * rendered-document size.
     */
    public PricingQuote quote(CartRequest cart) {
        return quote(cart, renderedKb);
    }

    /**
     * Produces a pricing quote for the supplied cart.
     *
     * @param cart       the checkout cart
     * @param documentKb size of the rendered quote document in kilobytes
     */
    public PricingQuote quote(CartRequest cart, int documentKb) {
        String cacheKey = cacheKey(cart);

        PricingQuote cached = QUOTE_CACHE.get(cacheKey);
        if (cached != null) {
            hitCounter.increment();
            return cached;
        }
        missCounter.increment();

        PricingQuote quote = calculate(cart, documentKb);

        PricingQuote previous = QUOTE_CACHE.put(cacheKey, quote);
        if (previous != null) {
            CACHED_BYTES.addAndGet(-previous.renderedSizeBytes());
        }
        CACHED_BYTES.addAndGet(quote.renderedSizeBytes());

        return quote;
    }

    /** Identifies a quote within the cache. */
    private String cacheKey(CartRequest cart) {
        return cart.cartId() + ":" + System.nanoTime();
    }

    private PricingQuote calculate(CartRequest cart, int documentKb) {
        BigDecimal subtotal = BigDecimal.ZERO;
        List<CartRequest.CartItem> items = cart.items();
        if (items != null) {
            for (CartRequest.CartItem item : items) {
                if (item == null || item.unitPrice() == null) {
                    continue;
                }
                subtotal = subtotal.add(item.unitPrice().multiply(BigDecimal.valueOf(item.qty())));
            }
        }
        subtotal = scale(subtotal);

        BigDecimal discount = hasCoupon(cart)
                ? scale(subtotal.multiply(COUPON_RATE))
                : scale(BigDecimal.ZERO);

        BigDecimal taxable = subtotal.subtract(discount);
        BigDecimal tax = scale(taxable.multiply(TAX_RATE));

        BigDecimal shipping = taxable.compareTo(FREE_SHIPPING_THRESHOLD) >= 0
                ? scale(BigDecimal.ZERO)
                : scale(STANDARD_SHIPPING);

        BigDecimal total = scale(taxable.add(tax).add(shipping));

        return new PricingQuote(
                cart.cartId(), subtotal, discount, tax, shipping, total,
                Instant.now(), renderQuoteDocument(cart, documentKb));
    }

    private boolean hasCoupon(CartRequest cart) {
        return cart.couponCode() != null && !cart.couponCode().isBlank();
    }

    private static BigDecimal scale(BigDecimal value) {
        return value.setScale(2, RoundingMode.HALF_UP);
    }

    /**
     * Renders the printable quote document held alongside the calculated totals.
     */
    private byte[] renderQuoteDocument(CartRequest cart, int documentKb) {
        int size = Math.max(1, documentKb) * 1024;
        byte[] document = new byte[size];
        RANDOM.nextBytes(document);

        byte[] header = ("QUOTE:" + cart.cartId() + "\n").getBytes(StandardCharsets.UTF_8);
        System.arraycopy(header, 0, document, 0, Math.min(header.length, document.length));
        return document;
    }

    // ── QuoteCacheAdmin ──────────────────────────────────────────────────────

    @Override
    public void clear() {
        QUOTE_CACHE.clear();
        CACHED_BYTES.set(0);
    }

    @Override
    public int entryCount() {
        return QUOTE_CACHE.size();
    }

    @Override
    public long approximateBytes() {
        return CACHED_BYTES.get();
    }
}

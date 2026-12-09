package com.shopfast.pricing;

import java.math.BigDecimal;
import java.time.Instant;

/**
 * Pricing quote returned to the checkout client.
 *
 * <p>Deliberately excludes the rendered quote document: callers only need the
 * monetary summary, and the document can be tens of kilobytes.
 */
public record QuoteResponse(
        String cartId,
        BigDecimal subtotal,
        BigDecimal discount,
        BigDecimal tax,
        BigDecimal shipping,
        BigDecimal total,
        Instant generatedAt,
        int renderedSizeBytes) {

    public static QuoteResponse from(PricingQuote quote) {
        return new QuoteResponse(
                quote.getCartId(),
                quote.getSubtotal(),
                quote.getDiscount(),
                quote.getTax(),
                quote.getShipping(),
                quote.getTotal(),
                quote.getGeneratedAt(),
                quote.renderedSizeBytes());
    }
}

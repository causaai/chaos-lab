package com.shopfast.pricing;

import java.math.BigDecimal;
import java.time.Instant;

/**
 * A fully calculated pricing quote for a checkout cart.
 *
 * <p>Carries the pre-rendered quote document ({@code renderedQuote}) alongside the
 * computed monetary fields, so a repeat request can be served without
 * re-rendering.
 */
public final class PricingQuote {

    private final String cartId;
    private final BigDecimal subtotal;
    private final BigDecimal discount;
    private final BigDecimal tax;
    private final BigDecimal shipping;
    private final BigDecimal total;
    private final Instant generatedAt;
    private final byte[] renderedQuote;

    public PricingQuote(String cartId,
                        BigDecimal subtotal,
                        BigDecimal discount,
                        BigDecimal tax,
                        BigDecimal shipping,
                        BigDecimal total,
                        Instant generatedAt,
                        byte[] renderedQuote) {
        this.cartId = cartId;
        this.subtotal = subtotal;
        this.discount = discount;
        this.tax = tax;
        this.shipping = shipping;
        this.total = total;
        this.generatedAt = generatedAt;
        this.renderedQuote = renderedQuote;
    }

    public String getCartId() {
        return cartId;
    }

    public BigDecimal getSubtotal() {
        return subtotal;
    }

    public BigDecimal getDiscount() {
        return discount;
    }

    public BigDecimal getTax() {
        return tax;
    }

    public BigDecimal getShipping() {
        return shipping;
    }

    public BigDecimal getTotal() {
        return total;
    }

    public Instant getGeneratedAt() {
        return generatedAt;
    }

    /** Size in bytes of the rendered quote document. */
    public int renderedSizeBytes() {
        return renderedQuote == null ? 0 : renderedQuote.length;
    }
}

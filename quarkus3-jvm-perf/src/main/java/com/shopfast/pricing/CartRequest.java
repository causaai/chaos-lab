package com.shopfast.pricing;

import java.math.BigDecimal;
import java.util.List;

/**
 * Incoming checkout cart for which a pricing quote is requested.
 *
 * @param cartId     caller-supplied cart identifier
 * @param items      line items in the cart
 * @param couponCode optional discount coupon, may be {@code null}
 */
public record CartRequest(
        String cartId,
        List<CartItem> items,
        String couponCode) {

    /**
     * A single cart line item.
     *
     * @param sku       stock keeping unit
     * @param qty       quantity ordered
     * @param unitPrice price per unit
     */
    public record CartItem(String sku, int qty, BigDecimal unitPrice) {
    }
}

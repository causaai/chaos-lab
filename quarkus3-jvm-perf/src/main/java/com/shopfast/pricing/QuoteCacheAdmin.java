package com.shopfast.pricing;

/**
 * Administrative view of the pricing quote cache.
 *
 * <p>The demo harness ({@code com.shopfast.demo}) talks to the cache only through
 * this interface. That keeps the harness compiling unchanged regardless of how
 * the cache is implemented underneath, so {@code POST /demo/reset} and
 * {@code GET /demo/status} continue to work after the caching strategy changes.
 */
public interface QuoteCacheAdmin {

    /** Removes every cached quote. */
    void clear();

    /** Number of quotes currently retained. */
    int entryCount();

    /** Approximate heap held by retained quotes, in bytes. */
    long approximateBytes();
}

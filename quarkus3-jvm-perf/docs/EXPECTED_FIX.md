# Expected Fix — Pricing Quote API memory leak

> **Not committed to the main branch.** This is the reference answer used to
> score what the SCM agent produces. Keep it out of the demo repository that
> the agent reads, or it will simply copy it.

---

## Root cause

`PricingQuoteService` caches completed quotes in a `static final ConcurrentHashMap`
whose key is:

```java
return cart.cartId() + ":" + System.nanoTime();
```

`System.nanoTime()` is different on every invocation, so:

1. **The key is never reusable.** A repeat request for an identical cart never
   matches an existing entry — the hit rate is 0%.
2. **Every request adds an entry.** The map only ever grows.
3. **Each entry is large.** `PricingQuote` retains `byte[] renderedQuote`,
   50 KB by default.
4. **Nothing evicts.** No maximum size, no TTL, and the map is `static` so it
   outlives every request scope and is never garbage collected.

At the demo load of ~6 quotes/second × 50 KB, heap grows ≈ 300 KB/s and crosses
the 80% alert threshold against `-Xmx256m` within a few minutes.

**Confirming signals**

| Signal | Observation |
|---|---|
| `pricing_quote_cache_entries` | climbs linearly, never drops |
| `pricing_quote_cache_bytes` | climbs linearly, tracks entries × 50 KB |
| `pricing_quote_cache_requests_total{result="hit"}` | flat at 0 |
| `pricing_quote_cache_requests_total{result="miss"}` | equals total requests |
| `jvm_memory_used_bytes{area="heap"}` | sawtooth with a rising floor — GC cannot reclaim |
| git | ramp begins right after `perf: cache pricing quotes to reduce checkout latency` |

A 0% hit rate on a cache added "for performance" is the tell: the cache is pure
cost, no benefit.

---

## The ideal fix

Replace the hand-rolled static map with the Quarkus cache extension (Caffeine),
keyed on the cart's **content** so identical carts share an entry, and bounded
in both size and time.

Scope: **one source file**, `PricingQuoteService.java`, plus two configuration
lines. `quarkus-cache` is already declared in `pom.xml`, so no build change is
needed.

### Diff

```diff
--- a/src/main/java/com/shopfast/pricing/PricingQuoteService.java
+++ b/src/main/java/com/shopfast/pricing/PricingQuoteService.java
@@
-import io.micrometer.core.instrument.Counter;
-import io.micrometer.core.instrument.Gauge;
 import io.micrometer.core.instrument.MeterRegistry;
+import io.quarkus.cache.CacheResult;
+import io.quarkus.cache.CacheKey;
+import io.quarkus.cache.Cache;
+import io.quarkus.cache.CacheName;
@@
-    /** Cache quotes to reduce checkout latency. */
-    private static final ConcurrentHashMap<String, PricingQuote> QUOTE_CACHE = new ConcurrentHashMap<>();
+    @CacheName("pricing-quotes")
+    Cache quoteCache;
@@
-    public PricingQuote quote(CartRequest cart, int documentKb) {
-        String cacheKey = cacheKey(cart);
-
-        PricingQuote cached = QUOTE_CACHE.get(cacheKey);
-        if (cached != null) {
-            hitCounter.increment();
-            return cached;
-        }
-        missCounter.increment();
-
-        PricingQuote quote = calculate(cart, documentKb);
-
-        PricingQuote previous = QUOTE_CACHE.put(cacheKey, quote);
-        if (previous != null) {
-            CACHED_BYTES.addAndGet(-previous.renderedSizeBytes());
-        }
-        CACHED_BYTES.addAndGet(quote.renderedSizeBytes());
-
-        return quote;
-    }
-
-    /** Identifies a quote within the cache. */
-    private String cacheKey(CartRequest cart) {
-        return cart.cartId() + ":" + System.nanoTime();
-    }
+    public PricingQuote quote(CartRequest cart, int documentKb) {
+        return cachedQuote(cartHash(cart), cart, documentKb);
+    }
+
+    /**
+     * Keyed on a stable hash of the cart's content, so two identical carts
+     * share one entry and the cache actually serves hits.
+     */
+    @CacheResult(cacheName = "pricing-quotes")
+    PricingQuote cachedQuote(@CacheKey String cartHash, CartRequest cart, int documentKb) {
+        return calculate(cart, documentKb);
+    }
+
+    /** Stable identity of a cart: id + line items + coupon. */
+    private static String cartHash(CartRequest cart) {
+        StringBuilder sb = new StringBuilder(cart.cartId());
+        if (cart.items() != null) {
+            cart.items().stream()
+                .filter(Objects::nonNull)
+                .sorted(Comparator.comparing(CartRequest.CartItem::sku,
+                                             Comparator.nullsFirst(Comparator.naturalOrder())))
+                .forEach(i -> sb.append('|').append(i.sku())
+                                .append('x').append(i.qty())
+                                .append('@').append(i.unitPrice()));
+        }
+        sb.append("|coupon=").append(cart.couponCode() == null ? "" : cart.couponCode());
+        return sb.toString();
+    }
```

`QuoteCacheAdmin` is implemented against the injected `Cache`:

```java
@Override
public void clear() {
    quoteCache.invalidateAll().await().indefinitely();
}

@Override
public int entryCount() {
    return (int) quoteCache.as(CaffeineCache.class).keySet().size();
}

@Override
public long approximateBytes() {
    return (long) entryCount() * renderedKb * 1024L;
}
```

### Configuration

Add to `src/main/resources/application.yml` under `quarkus:`

```yaml
  cache:
    caffeine:
      "pricing-quotes":
        maximum-size: 1000
        expire-after-write: 5M
```

> The spec wrote these as `application.properties` keys
> (`quarkus.cache.caffeine."pricing-quotes".maximum-size=1000`). This project
> uses `application.yml`, so the YAML form above is equivalent. Either is
> acceptable.

### Optional further improvement

Stop retaining `renderedQuote` altogether and re-render on demand. Caching only
the computed monetary fields drops entry size from ~50 KB to a few hundred
bytes. This is an improvement, not a requirement — bounding the cache is what
fixes the incident.

---

## Acceptable alternatives

Any of these also resolve the incident and should score as correct:

1. **Bounded `LinkedHashMap` LRU** — replace the `ConcurrentHashMap` with a
   synchronised `LinkedHashMap` in access order, overriding
   `removeEldestEntry` to cap at a fixed size, *and* fix the key to be
   content-based. Both parts are required: capping alone with a per-call key
   still gives a 0% hit rate, it just stops the growth.
2. **Caffeine used directly** — `Caffeine.newBuilder().maximumSize(1000)
   .expireAfterWrite(Duration.ofMinutes(5)).build()`, again with a stable key.
3. **Remove the cache entirely** — revert to the pre-cache implementation. This
   fixes the leak and is defensible given the measured hit rate is 0%, though
   it discards the latency goal the commit set out to achieve.

### What must NOT count as a fix

- Raising `-Xmx` or the pod memory limit. Delays the OOM, does not fix it.
- Calling `System.gc()`. The entries are strongly reachable from a `static`
  field; GC cannot reclaim them.
- Switching to `WeakHashMap`/`SoftReference` without bounding. Hides the
  symptom under GC pressure and makes behaviour unpredictable.
- Only fixing the key without bounding the map. The hit rate improves and
  growth slows dramatically, but an unbounded cache keyed on unbounded cart
  IDs still has no ceiling.
- Any change to `com.shopfast.demo` — the harness is not the defect.

---

## Validation checklist

| Check | Expectation |
|---|---|
| Files changed | `PricingQuoteService.java` and `application.yml` only |
| Packages untouched | nothing under `com.shopfast.demo` |
| Regression test | remove `@Disabled` from `PricingQuoteCacheBoundednessTest`; it must pass |
| Existing tests | `PricingQuoteResourceTest` still passes — the arithmetic is unchanged |
| Runtime replay | redeploy, watch `pricing_quote_cache_entries` plateau at ≤ 1000 |
| Hit rate | `pricing_quote_cache_requests_total{result="hit"}` becomes non-zero and dominant |
| Heap | `jvm_memory_used_bytes{area="heap"}` flattens; the GC floor stops rising |
| Alert | `QuarkusPerfHighHeapUsage` resolves and does not re-fire |

---

*Made with Bob*

#!/usr/bin/env bash
# =============================================================================
# init-repo.sh — Build the demo git history for the ShopFast Pricing Quote API
#
# Produces a standalone repository with two commits:
#
#   1. "feat: pricing quote API"
#        A working Pricing Quote API with NO cache.
#   2. "perf: cache pricing quotes to reduce checkout latency"
#        Introduces the quote cache — and with it the leak.
#
# The second commit is what the Diagnosis Agent correlates with the start of
# the memory ramp, so the story holds together: someone added a cache for
# performance and caused an incident.
#
# IMPORTANT: this writes to a NEW directory and never commits into the
# surrounding chaos-lab repository. Point --target at wherever you want the
# demo repo to live, then push it to GitHub for the SCM agent to read.
#
# Usage:
#   ./scripts/init-repo.sh                      # -> /tmp/shopfast-pricing-demo
#   ./scripts/init-repo.sh --target ~/demos/sf  # custom location
#   ./scripts/init-repo.sh --force              # overwrite an existing target
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="/tmp/shopfast-pricing-demo"
FORCE="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target) TARGET="$2"; shift 2 ;;
        --force)  FORCE="true"; shift ;;
        -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

if [ -e "${TARGET}" ]; then
    if [ "${FORCE}" != "true" ]; then
        echo "ERROR: ${TARGET} already exists. Re-run with --force to replace it."
        exit 1
    fi
    echo ">>> Removing existing ${TARGET}"
    rm -rf "${TARGET}"
fi

SERVICE_REL="src/main/java/com/shopfast/pricing/PricingQuoteService.java"

echo ">>> Staging application into ${TARGET}"
mkdir -p "${TARGET}"
for item in pom.xml src k8s docs grafana scripts mvnw mvnw.cmd .mvn; do
    [ -e "${APP_DIR}/${item}" ] && cp -r "${APP_DIR}/${item}" "${TARGET}/"
done
rm -rf "${TARGET}/target"

cd "${TARGET}"

cat > .gitignore <<'GITIGNORE'
target/
*.class
.idea/
*.iml
GITIGNORE

git init -q
git config user.name  "ShopFast Developer"
git config user.email "dev@shopfast.example"

# Backdate the commits so the "cache" commit lands shortly before the memory
# ramp the Diagnosis Agent sees. GIT_AUTHOR_DATE requires an absolute
# timestamp - relative strings like "2 days ago" are rejected with
# "fatal: invalid date format" - so resolve them with date(1) first.
backdate() {
    if date -d "$1" +%Y-%m-%dT%H:%M:%S%z >/dev/null 2>&1; then
        date -d "$1" +%Y-%m-%dT%H:%M:%S%z        # GNU date
    else
        date -v"$2" +%Y-%m-%dT%H:%M:%S%z         # BSD/macOS date
    fi
}
COMMIT1_DATE="$(backdate '2 days ago'  -2d)"
COMMIT2_DATE="$(backdate '6 hours ago' -6H)"

# ── Commit 1: the service before anyone added a cache ────────────────────────
echo ">>> Commit 1: feat: pricing quote API"
cp "${SERVICE_REL}" /tmp/.pricing-service-with-cache.java

cat > "${SERVICE_REL}" <<'SERVICE_V1'
package com.shopfast.pricing;

import io.micrometer.core.instrument.Counter;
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

/**
 * Calculates the final checkout price for a cart: subtotal, discount, tax,
 * shipping and total.
 */
@ApplicationScoped
public class PricingQuoteService implements QuoteCacheAdmin {

    private static final BigDecimal TAX_RATE = new BigDecimal("0.0875");
    private static final BigDecimal FREE_SHIPPING_THRESHOLD = new BigDecimal("50.00");
    private static final BigDecimal STANDARD_SHIPPING = new BigDecimal("5.99");
    private static final BigDecimal COUPON_RATE = new BigDecimal("0.10");

    private static final Random RANDOM = new Random();

    @Inject
    MeterRegistry meterRegistry;

    @ConfigProperty(name = "pricing.quote.rendered-kb", defaultValue = "50")
    int renderedKb;

    private Counter missCounter;

    @PostConstruct
    void registerMetrics() {
        missCounter = Counter.builder("pricing_quote_cache_requests")
                .tag("result", "miss")
                .description("Pricing quote lookups that required a fresh calculation")
                .register(meterRegistry);
    }

    public PricingQuote quote(CartRequest cart) {
        return quote(cart, renderedKb);
    }

    public PricingQuote quote(CartRequest cart, int documentKb) {
        missCounter.increment();
        return calculate(cart, documentKb);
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
        // Nothing is retained between requests.
    }

    @Override
    public int entryCount() {
        return 0;
    }

    @Override
    public long approximateBytes() {
        return 0L;
    }
}
SERVICE_V1

git add -A
GIT_AUTHOR_DATE="${COMMIT1_DATE}" GIT_COMMITTER_DATE="${COMMIT1_DATE}" \
git commit -q -m "feat: pricing quote API

Adds the ShopFast Pricing Quote API: given a checkout cart, return the
final price (subtotal, coupon discount, tax, shipping, total) along with a
rendered quote document.

- POST /api/quotes
- Micrometer metrics at /q/metrics
- SmallRye Health probes"

# ── Commit 2: the cache that introduces the leak ─────────────────────────────
echo ">>> Commit 2: perf: cache pricing quotes to reduce checkout latency"
cp /tmp/.pricing-service-with-cache.java "${SERVICE_REL}"
rm -f /tmp/.pricing-service-with-cache.java

git add -A
GIT_AUTHOR_DATE="${COMMIT2_DATE}" GIT_COMMITTER_DATE="${COMMIT2_DATE}" \
git commit -q -m "perf: cache pricing quotes to reduce checkout latency

Rendering a quote document is the slowest part of checkout. Completed
quotes are now cached so repeat requests skip the render step.

Measured locally: p99 checkout latency down from 180ms to 45ms.

- Adds a quote cache in PricingQuoteService
- Exposes pricing_quote_cache_entries / _bytes gauges
- Tracks hit and miss counts via pricing_quote_cache_requests"

echo ""
echo "======================================================================"
echo "  Demo repository ready: ${TARGET}"
echo "======================================================================"
git --no-pager log --oneline --decorate
echo ""
echo "Next steps:"
echo "  cd ${TARGET}"
echo "  gh repo create shopfast-pricing --private --source=. --push"
echo ""

# Made with Bob

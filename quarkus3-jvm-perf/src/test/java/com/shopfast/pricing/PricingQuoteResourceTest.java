package com.shopfast.pricing;

import io.quarkus.test.junit.QuarkusTest;
import org.junit.jupiter.api.Test;

import static io.restassured.RestAssured.given;
import static org.hamcrest.Matchers.equalTo;
import static org.hamcrest.Matchers.greaterThan;
import static org.hamcrest.Matchers.notNullValue;

/**
 * Happy-path coverage for the Pricing Quote API.
 *
 * <p>Verifies the arithmetic a checkout client depends on: subtotal, coupon
 * discount, tax, shipping and total, and that the rendered quote document is
 * never serialised back to the caller.
 */
@QuarkusTest
class PricingQuoteResourceTest {

    @Test
    void returnsQuoteForValidCart() {
        // 2 x 20.00 + 1 x 10.00 = 50.00 subtotal, no coupon
        // tax = 50.00 * 0.0875 = 4.38 (half-up), shipping free at >= 50.00
        given()
            .contentType("application/json")
            .body("""
                  {
                    "cartId": "CART-0001",
                    "items": [
                      {"sku": "SKU-TSHIRT-001", "qty": 2, "unitPrice": 20.00},
                      {"sku": "SKU-SOCKS-012",  "qty": 1, "unitPrice": 10.00}
                    ],
                    "couponCode": null
                  }
                  """)
        .when()
            .post("/api/quotes")
        .then()
            .statusCode(200)
            .body("cartId",   equalTo("CART-0001"))
            .body("subtotal", equalTo(50.00f))
            .body("discount", equalTo(0.00f))
            .body("tax",      equalTo(4.38f))
            .body("shipping", equalTo(0.00f))
            .body("total",    equalTo(54.38f))
            .body("generatedAt", notNullValue())
            .body("renderedSizeBytes", greaterThan(0));
    }

    @Test
    void appliesCouponDiscountAndShipping() {
        // 1 x 20.00 = 20.00 subtotal, 10% coupon = 2.00 discount
        // taxable = 18.00, tax = 1.58 (half-up), shipping 5.99 (under 50.00)
        given()
            .contentType("application/json")
            .body("""
                  {
                    "cartId": "CART-0002",
                    "items": [{"sku": "SKU-HAT-440", "qty": 1, "unitPrice": 20.00}],
                    "couponCode": "SAVE10"
                  }
                  """)
        .when()
            .post("/api/quotes")
        .then()
            .statusCode(200)
            .body("subtotal", equalTo(20.00f))
            .body("discount", equalTo(2.00f))
            .body("tax",      equalTo(1.58f))
            .body("shipping", equalTo(5.99f))
            .body("total",    equalTo(25.57f));
    }

    @Test
    void rejectsCartWithoutId() {
        given()
            .contentType("application/json")
            .body("""
                  {"cartId": "", "items": [], "couponCode": null}
                  """)
        .when()
            .post("/api/quotes")
        .then()
            .statusCode(400);
    }

    @Test
    void doesNotLeakRenderedDocumentToClient() {
        String body = given()
            .contentType("application/json")
            .body("""
                  {
                    "cartId": "CART-0003",
                    "items": [{"sku": "SKU-BELT-077", "qty": 1, "unitPrice": 15.00}],
                    "couponCode": null
                  }
                  """)
        .when()
            .post("/api/quotes")
        .then()
            .statusCode(200)
            .extract().asString();

        // The response carries the document's size, never its contents
        org.junit.jupiter.api.Assertions.assertFalse(
                body.contains("renderedQuote"),
                "Response must not contain the rendered quote document: " + body);
    }
}

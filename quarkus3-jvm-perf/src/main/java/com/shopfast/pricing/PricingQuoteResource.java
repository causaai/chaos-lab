package com.shopfast.pricing;

import jakarta.inject.Inject;
import jakarta.ws.rs.Consumes;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.core.MediaType;
import jakarta.ws.rs.core.Response;

/**
 * Pricing Quote API — returns the final checkout price for a cart.
 */
@Path("/api/quotes")
@Consumes(MediaType.APPLICATION_JSON)
@Produces(MediaType.APPLICATION_JSON)
public class PricingQuoteResource {

    @Inject
    PricingQuoteService pricingQuoteService;

    @POST
    public Response quote(CartRequest cart) {
        if (cart == null || cart.cartId() == null || cart.cartId().isBlank()) {
            return Response.status(Response.Status.BAD_REQUEST)
                    .entity("{\"error\":\"cartId is required\"}")
                    .build();
        }
        PricingQuote quote = pricingQuoteService.quote(cart);
        return Response.ok(QuoteResponse.from(quote)).build();
    }
}

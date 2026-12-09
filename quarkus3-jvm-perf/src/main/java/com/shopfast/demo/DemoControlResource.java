package com.shopfast.demo;

import com.shopfast.pricing.QuoteCacheAdmin;
import jakarta.inject.Inject;
import jakarta.ws.rs.GET;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.core.MediaType;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Demo control plane: lets a presenter pause, resume and reset the scenario
 * without redeploying the application.
 *
 * <p>Reset goes through {@link QuoteCacheAdmin} rather than touching the cache
 * directly, so this class keeps compiling and working if the caching strategy
 * inside the pricing package changes.
 */
@Path("/demo")
@Produces(MediaType.APPLICATION_JSON)
public class DemoControlResource {

    @Inject
    CheckoutTrafficSimulator simulator;

    @Inject
    QuoteCacheAdmin quoteCache;

    @POST
    @Path("/pause")
    public Map<String, Object> pause() {
        simulator.pause();
        return status("paused");
    }

    @POST
    @Path("/resume")
    public Map<String, Object> resume() {
        simulator.resume();
        return status("resumed");
    }

    /**
     * Clears retained quotes and suggests a GC so the heap graph visibly drops,
     * letting the scenario be replayed without a redeploy.
     */
    @POST
    @Path("/reset")
    public Map<String, Object> reset() {
        int before = quoteCache.entryCount();
        quoteCache.clear();
        System.gc();
        Map<String, Object> body = status("reset");
        body.put("entriesCleared", before);
        return body;
    }

    @GET
    @Path("/status")
    public Map<String, Object> status() {
        return status("ok");
    }

    private Map<String, Object> status(String action) {
        Runtime rt = Runtime.getRuntime();
        long max = rt.maxMemory();
        long used = rt.totalMemory() - rt.freeMemory();

        Map<String, Object> body = new LinkedHashMap<>();
        body.put("action", action);
        body.put("paused", simulator.isPaused());
        body.put("loadEnabled", simulator.isEnabled());
        body.put("heapUsedMb", used / (1024 * 1024));
        body.put("heapMaxMb", max / (1024 * 1024));
        body.put("heapUsedPct", String.format("%.1f%%", CheckoutTrafficSimulator.heapUsedRatio() * 100));
        body.put("heapSafetyRatioPct", String.format("%.0f%%", simulator.getHeapSafetyRatio() * 100));
        body.put("cacheEntries", quoteCache.entryCount());
        body.put("cacheMb", quoteCache.approximateBytes() / (1024 * 1024));
        body.put("quotesGenerated", simulator.getQuotesGenerated());
        body.put("ticksSkippedBySafetyBrake", simulator.getTicksSkipped());
        return body;
    }
}

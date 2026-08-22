package com.example.metricslab;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import javax.sql.DataSource;
import java.sql.Connection;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Each endpoint here causes exactly one of the failure modes the dashboard
 * watches for. Hit it, then look at the matching panel.
 *
 *   /api/orders              normal traffic - baseline for everything else
 *   /api/slow?ms=            holds a pool connection    -> hikaricp_connections_active/pending
 *   /api/leak?n=             parks n threads forever    -> jvm_threads_live_threads
 *   /api/burn?ms=            busy-loops the CPU         -> container_cpu_* + throttling
 *   /api/allocate?mb=        retains heap permanently   -> memory working set -> OOMKill
 *   /api/release             frees whatever /allocate held
 */
@RestController
@RequestMapping("/api")
public class ChaosController {

    private final JdbcTemplate jdbc;
    private final DataSource dataSource;

    /** Deliberately static so the GC can never reclaim it. */
    private static final List<byte[]> BALLAST = new ArrayList<>();
    private static final AtomicLong LEAKED_THREADS = new AtomicLong();

    public ChaosController(JdbcTemplate jdbc, DataSource dataSource) {
        this.jdbc = jdbc;
        this.dataSource = dataSource;
    }

    @GetMapping("/orders")
    public Map<String, Object> orders() {
        Integer count = jdbc.queryForObject("SELECT count(*) FROM orders", Integer.class);
        return Map.of("orders", count == null ? 0 : count);
    }

    /**
     * Checks out a connection and sits on it. Fire 25 of these concurrently
     * against a pool of 10 and you have reproduced the DB2/SQL Server pool
     * exhaustion incident: active pins to max, pending climbs, and once
     * connection-timeout elapses hikaricp_connections_timeout_total starts
     * incrementing - each increment a real request that failed.
     */
    @GetMapping("/slow")
    public Map<String, Object> slow(@RequestParam(defaultValue = "5000") long ms) throws Exception {
        long start = System.currentTimeMillis();
        try (Connection c = dataSource.getConnection()) {
            Thread.sleep(ms);
            return Map.of("heldConnectionForMs", System.currentTimeMillis() - start,
                          "connectionValid", c.isValid(1));
        }
    }

    /**
     * Spawns non-daemon threads that park forever. Watch jvm_threads_live_threads
     * climb and never come back down - the shape that distinguishes a leak from load.
     */
    @GetMapping("/leak")
    public Map<String, Object> leak(@RequestParam(defaultValue = "50") int n) {
        for (int i = 0; i < n; i++) {
            Thread t = new Thread(() -> {
                try {
                    Thread.sleep(Long.MAX_VALUE);
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                }
            }, "leaked-" + LEAKED_THREADS.incrementAndGet());
            t.setDaemon(false);
            t.start();
        }
        return Map.of("leakedThreadsTotal", LEAKED_THREADS.get());
    }

    /**
     * Burns CPU in a tight loop. With a CPU limit set on the container this
     * drives container_cpu_cfs_throttled_periods_total, which is the metric
     * that explains latency spikes when the CPU graph looks unremarkable.
     */
    @GetMapping("/burn")
    public Map<String, Object> burn(@RequestParam(defaultValue = "2000") long ms) {
        long end = System.nanoTime() + ms * 1_000_000L;
        double sink = 0;
        while (System.nanoTime() < end) {
            sink += Math.sqrt(Math.random() * 1e9);
        }
        return Map.of("burnedMs", ms, "sink", sink);
    }

    /**
     * Retains heap that can never be collected. Call repeatedly to walk the
     * container into its memory limit and get OOMKilled - note that the JVM
     * never logs an OutOfMemoryError, because the kernel kills it first.
     */
    @GetMapping("/allocate")
    public Map<String, Object> allocate(@RequestParam(defaultValue = "100") int mb) {
        for (int i = 0; i < mb; i++) {
            byte[] chunk = new byte[1024 * 1024];
            // touch every page so it is resident, not just reserved
            for (int j = 0; j < chunk.length; j += 4096) {
                chunk[j] = 1;
            }
            BALLAST.add(chunk);
        }
        return Map.of("retainedMb", BALLAST.size());
    }

    @GetMapping("/release")
    public Map<String, Object> release() {
        int freed = BALLAST.size();
        BALLAST.clear();
        return Map.of("releasedMb", freed);
    }
}

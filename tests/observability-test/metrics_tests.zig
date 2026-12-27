//! Exercise the public scrape interface with fixed worker and output storage.

const std = @import("std");
const options = @import("module_options");
const ebpf = @import("test_support").ebpf;
const metrics = @import("test_support").metrics;
const testing = std.testing;
const max = std.math.maxInt(u64);

fn expect_line(output: []const u8, line: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    var found: usize = 0;
    while (lines.next()) |candidate| {
        if (std.mem.eql(u8, line, candidate)) found += 1;
    }
    try testing.expectEqual(1, found);
}

test "metrics: merge saturates counters, sums gauges and preserves newest monotonic time" {
    var first = metrics.Registry{};
    var second = metrics.Registry{};
    first.add(.http_requests, max);
    second.add(.http_requests, 1);
    first.set(.kernel_bypass_active, 1);
    second.set(.kernel_bypass_active, 1);
    metrics.add(&first, .bytes_sent, max);
    metrics.add(&second, .bytes_sent, 42);
    metrics.add(&first, .access_log_drops, max);
    metrics.add(&first, .access_log_drops, 10);
    metrics.set(&first, .write_queue_depth, 11);
    metrics.subtract(&first, .write_queue_depth, 1);
    metrics.set(&second, .write_queue_depth, 1);
    metrics.subtract(&second, .write_queue_depth, 2);
    try testing.expectEqual(0, metrics.get(&second, .write_queue_depth));
    metrics.set(&second, .write_queue_depth, 2);
    metrics.observe_http(&first, 200, 100, 300);
    metrics.observe_http(&first, 201, 101, 100);
    metrics.observe_http(&second, 503, 99, 200);

    var aggregate = metrics.Registry{};
    metrics.merge(&aggregate, &first);
    metrics.merge(&aggregate, &second);
    try testing.expectEqual(max, aggregate.get(.http_requests));
    try testing.expectEqual(1, aggregate.get(.kernel_bypass_active));
    try testing.expectEqual(max, metrics.get(&aggregate, .bytes_sent));
    try testing.expectEqual(max, metrics.get(&aggregate, .access_log_drops));
    try testing.expectEqual(12, metrics.get(&aggregate, .write_queue_depth));
    try testing.expectEqual(10, metrics.get(&first, .write_queue_depth));
    try testing.expectEqual(300, metrics.get(&aggregate, .last_request_monotonic_us));

    var storage: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&aggregate, .prometheus, null, &storage);
    try expect_line(text, "uwz_http_responses_total{class=\"2xx\"} 2");
    try expect_line(text, "uwz_http_responses_total{class=\"5xx\"} 1");
    try expect_line(text, "uwz_http_latency_microseconds_bucket{le=\"100\"} 2");
    try expect_line(text, "uwz_http_latency_microseconds_bucket{le=\"+Inf\"} 3");
    try expect_line(text, "uwz_http_latency_microseconds_count 3");
    try expect_line(text, "uwz_http_latency_microseconds_sum 300");
    try expect_line(text, "uwz_last_request_monotonic_us 300");
}

test "metrics: pool diagnostics use exact thresholds and retain overloaded worker warnings" {
    var local = metrics.Registry{};
    var peer = metrics.Registry{};
    var aggregate = metrics.Registry{};
    inline for (comptime std.meta.tags(metrics.Pool)) |pool| {
        try testing.expect(!metrics.diagnostics(&local, pool).enabled);
        metrics.set_pool(&local, pool, 850, 1000);
        const at = metrics.diagnostics(&local, pool);
        try testing.expect(at.enabled);
        try testing.expectEqual(85, at.percent);
        try testing.expect(!at.warning);
        metrics.set_pool(&local, pool, 851, 1000);
        try testing.expect(metrics.diagnostics(&local, pool).warning);
        metrics.set_pool(&peer, pool, 149, 1000);
    }
    metrics.merge(&aggregate, &local);
    metrics.merge(&aggregate, &peer);
    inline for (comptime std.meta.tags(metrics.Pool)) |pool| {
        const combined = metrics.diagnostics(&aggregate, pool);
        try testing.expectEqual(1000, combined.active);
        try testing.expectEqual(2000, combined.capacity);
        try testing.expectEqual(50, combined.percent);
        try testing.expect(combined.warning);
    }
    var storage: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&aggregate, .prometheus, null, &storage);
    try expect_line(text, "uwz_active_connections 1000");
    try expect_line(text, "uwz_ring_occupancy 1000");
    inline for (.{ "slab", "ring", "sql_pool", "s3_pool", "jobs_pool" }) |name| {
        try expect_line(text, "uwz_" ++ name ++ "_capacity 2000");
        try expect_line(text, "uwz_" ++ name ++ "_saturation_percent 50");
        try expect_line(text, "uwz_" ++ name ++ "_warning 1");
    }
    metrics.set_pool(&local, .slab, max, max);
    try testing.expectEqual(100, metrics.diagnostics(&local, .slab).percent);
    metrics.set_pool(&local, .slab, 0, max);
    try testing.expect(!metrics.diagnostics(&local, .slab).warning);
    metrics.set_pool(&local, .jobs, max, 0);
    try testing.expect(!metrics.diagnostics(&local, .jobs).enabled);
    const disabled = try metrics.render(&local, .prometheus, null, &storage);
    try testing.expect(std.mem.find(u8, disabled, "uwz_jobs_pool_") == null);
}

test "metrics: formats have bounded class labels, real histogram families and complete modules" {
    var registry = metrics.Registry{};
    inline for (comptime std.meta.tags(metrics.Metric)) |metric| {
        metrics.add(&registry, metric, 1);
    }
    for ([_]u16{ 101, 200, 302, 404, 500, 600, 65535 }) |status| {
        metrics.observe_http(&registry, status, max, 10);
    }
    const packets = [_]u64{ 1, 2, 3 };
    var storage: [metrics.render_capacity]u8 = undefined;
    const prom = try metrics.render(&registry, .prometheus, &packets, &storage);
    try expect_line(prom, "# TYPE uwz_http_requests_total counter");
    try expect_line(prom, "# TYPE uwz_http_responses_total counter");
    try expect_line(prom, "# TYPE uwz_write_queue_depth gauge");
    try expect_line(prom, "# TYPE uwz_http2_streams_active gauge");
    try expect_line(prom, "# TYPE uwz_latency_packets histogram");
    try expect_line(prom, "uwz_latency_packets_bucket{le=\"1\"} 1");
    try expect_line(prom, "uwz_latency_packets_bucket{le=\"3\"} 3");
    try expect_line(prom, "uwz_latency_packets_bucket{le=\"+Inf\"} 6");
    try expect_line(prom, "# TYPE uwz_http_latency_microseconds histogram");
    try expect_line(prom, "uwz_http_latency_microseconds_sum 18446744073709551615");
    try expect_line(prom, "uwz_http_latency_microseconds_count 7");
    try expect_line(prom, "uwz_http_latency_microseconds_bucket{le=\"+Inf\"} 7");
    try testing.expect(std.mem.find(u8, prom, "# EOF") == null);
    try testing.expect(std.mem.find(u8, prom, "65535") == null);
    try testing.expectEqual(6, std.mem.count(u8, prom, "uwz_http_responses_total{class="));
    try expect_line(prom, "uwz_http_responses_total{class=\"other\"} 2");
    inline for (.{
        "bytes_received",   "bytes_sent",         "http2_streams",
        "quic_connections", "http3_requests",     "sql_queries",
        "sql_query_errors", "client_calls",       "client_errors",
        "s3_calls",         "s3_errors",          "jwks_calls",
        "jwks_errors",      "jobs_enqueued",      "jobs_completed",
        "jobs_failed",      "cache_hits",         "cache_misses",
        "cache_evictions",  "trace_export_drops", "access_log_drops",
    }) |name| try expect_line(prom, "uwz_" ++ name ++ "_total 1");

    const open = try metrics.render(&registry, .openmetrics, null, &storage);
    try expect_line(open, "# TYPE uwz_http_requests counter");
    try expect_line(open, "uwz_http_requests_total 0");
    try expect_line(open, "# TYPE uwz_bytes_received counter");
    try expect_line(open, "# TYPE uwz_http_responses counter");
    try expect_line(open, "# TYPE uwz_sql_active gauge");
    try testing.expect(std.mem.endsWith(u8, open, "# EOF\n"));
    try testing.expect(std.mem.find(u8, open, "uwz_latency_packets") == null);
}

test "metrics: eBPF packet length buckets match the XDP producer including its capped tail" {
    const registry = metrics.Registry{};
    var packets: [ebpf.max_buckets]u64 = @splat(0);
    packets[0] = 2;
    packets[1] = 3;
    packets[10] = 4;
    packets[14] = 5;
    packets[15] = 6;

    var storage: [metrics.render_capacity]u8 = undefined;
    inline for (.{ metrics.Format.prometheus, metrics.Format.openmetrics }) |format| {
        const text = try metrics.render(&registry, format, &packets, &storage);
        try testing.expectEqual(ebpf.max_buckets, std.mem.count(u8, text, "uwz_latency_packets_bucket{le="));
        try expect_line(text, "uwz_latency_packets_bucket{le=\"1\"} 2");
        try expect_line(text, "uwz_latency_packets_bucket{le=\"3\"} 5");
        try expect_line(text, "uwz_latency_packets_bucket{le=\"1023\"} 5");
        try expect_line(text, "uwz_latency_packets_bucket{le=\"2047\"} 9");
        try expect_line(text, "uwz_latency_packets_bucket{le=\"32767\"} 14");
        try expect_line(text, "uwz_latency_packets_bucket{le=\"+Inf\"} 20");
    }

    packets[15] = max;
    const saturated = try metrics.render(&registry, .openmetrics, &packets, &storage);
    try expect_line(saturated, "uwz_latency_packets_bucket{le=\"32767\"} 14");
    try expect_line(saturated, "uwz_latency_packets_bucket{le=\"+Inf\"} 18446744073709551615");
}

test "metrics: short packet histograms reserve their only bucket for overflow" {
    const registry = metrics.Registry{};
    var storage: [metrics.render_capacity]u8 = undefined;
    const empty = try metrics.render(&registry, .prometheus, &.{}, &storage);
    try expect_line(empty, "uwz_latency_packets_bucket{le=\"+Inf\"} 0");
    try testing.expectEqual(1, std.mem.count(u8, empty, "uwz_latency_packets_bucket{le="));
    const one = try metrics.render(&registry, .prometheus, &.{42}, &storage);
    try expect_line(one, "uwz_latency_packets_bucket{le=\"+Inf\"} 42");
    try testing.expectEqual(1, std.mem.count(u8, one, "uwz_latency_packets_bucket{le="));
}

test "metrics: S3 completion series stay bounded and separate from HTTP server requests" {
    var worker = metrics.Registry{};
    var output: [metrics.render_capacity]u8 = undefined;
    if (!options.metrics or !options.s3) {
        try testing.expect(@FieldType(metrics.Registry, "s3") == void);
        try testing.expectEqual(12 * 1024, metrics.render_capacity);
        const text = try metrics.render(&worker, .prometheus, null, &output);
        try testing.expect(std.mem.find(u8, text, "uwz_s3_operations") == null);
        try testing.expect(std.mem.find(u8, text, "uwz_s3_latency") == null);
        try testing.expect(std.mem.find(u8, text, "uwz_s3_retries") == null);
        return;
    }

    metrics.observe_s3(&worker, .upload_part, .{
        .status = 503,
        .bytes_sent = 2048,
        .bytes_received = 33,
        .retries = 2,
        .elapsed_ns = 100_000,
    });
    metrics.observe_s3(&worker, .get_object, .{
        .status = 0,
        .bytes_sent = 0,
        .bytes_received = 7,
        .retries = 1,
        .elapsed_ns = 101_000,
    });
    var aggregate = metrics.Registry{};
    metrics.merge(&aggregate, &worker);
    metrics.merge(&aggregate, &worker);
    const text = try metrics.render(&aggregate, .prometheus, null, &output);
    try expect_line(text, "# TYPE uwz_s3_operations_total counter");
    try expect_line(text, "uwz_s3_operations_total{operation=\"upload_part\"} 2");
    try expect_line(text, "uwz_s3_operations_total{operation=\"get_object\"} 2");
    try testing.expectEqual(10, std.mem.count(u8, text, "uwz_s3_operations_total{"));
    try expect_line(text, "uwz_s3_responses_total{class=\"5xx\"} 2");
    try expect_line(text, "uwz_s3_responses_total{class=\"other\"} 2");
    try testing.expectEqual(6, std.mem.count(u8, text, "uwz_s3_responses_total{"));
    try expect_line(text, "uwz_s3_bytes_sent_total 4096");
    try expect_line(text, "uwz_s3_bytes_received_total 80");
    try expect_line(text, "uwz_s3_retries_total 6");
    try expect_line(text, "# TYPE uwz_s3_latency_microseconds histogram");
    try expect_line(text, "uwz_s3_latency_microseconds_bucket{le=\"100\"} 2");
    try expect_line(text, "uwz_s3_latency_microseconds_bucket{le=\"+Inf\"} 4");
    try expect_line(text, "uwz_s3_latency_microseconds_count 4");
    try expect_line(text, "uwz_s3_latency_microseconds_sum 402");
    try expect_line(text, "uwz_http_latency_microseconds_count 0");
    try expect_line(text, "uwz_http_responses_total{class=\"5xx\"} 0");
    try expect_line(text, "uwz_last_request_monotonic_us 0");
    const open = try metrics.render(&aggregate, .openmetrics, null, &output);
    try expect_line(open, "# TYPE uwz_s3_operations counter");
    try expect_line(open, "# TYPE uwz_s3_responses counter");
    try expect_line(open, "# TYPE uwz_s3_bytes_received counter");
    try testing.expect(std.mem.endsWith(u8, open, "# EOF\n"));
}

test "metrics: full width values and 64 finite packet buckets fit the advertised capacity" {
    var registry = metrics.Registry{};
    inline for (comptime std.meta.tags(metrics.Slot)) |slot| registry.set(slot, max);
    inline for (comptime std.meta.tags(metrics.Metric)) |metric| {
        metrics.set(&registry, metric, max);
    }
    inline for (comptime std.meta.tags(metrics.Pool)) |pool| {
        metrics.set_pool(&registry, pool, max, max);
    }
    for ([_]u16{ 101, 200, 301, 404, 500, 600 }) |status| {
        metrics.observe_http(&registry, status, 0, max);
    }
    metrics.observe_http(&registry, 200, max, max);
    if (options.metrics and options.mcp) {
        for (std.meta.tags(metrics.McpEvent)) |event| metrics.add_mcp(&registry, event, 1);
    }
    if (options.metrics and options.jobs) {
        for (std.meta.tags(metrics.JobEvent)) |event| metrics.add_jobs(&registry, event, 1);
        metrics.set_jobs_queue(&registry, .{ .depth = max, .oldest_age_ms = max });
    }
    if (options.metrics and options.s3) {
        const statuses = [_]u16{ 100, 200, 300, 400, 500, 0 };
        for (std.meta.tags(metrics.S3Operation), 0..) |operation, index| {
            metrics.observe_s3(&registry, operation, .{
                .status = statuses[index % statuses.len],
                .bytes_sent = max,
                .bytes_received = max,
                .retries = 2,
                .elapsed_ns = if (index == 0) 0 else max,
            });
        }
    }
    for (0..64) |_| {
        const peer = registry;
        metrics.merge(&registry, &peer);
    }
    const packets: [68]u64 = @splat(max);
    var output: [metrics.render_capacity]u8 = undefined;
    var guarded: [metrics.render_capacity + 2]u8 = @splat(0xA5);
    inline for (.{ metrics.Format.prometheus, metrics.Format.openmetrics }) |format| {
        const text = try metrics.render(&registry, format, &packets, &output);
        try testing.expectEqual(65, std.mem.count(u8, text, "uwz_latency_packets_bucket{le="));
        try expect_line(text, "uwz_latency_packets_bucket{le=\"18446744073709551615\"} 18446744073709551615");
        try expect_line(text, "uwz_latency_packets_bucket{le=\"+Inf\"} 18446744073709551615");
        try expect_line(text, "uwz_http_latency_microseconds_count 18446744073709551615");
        try expect_line(text, "uwz_http_latency_microseconds_sum 18446744073709551615");
        if (options.metrics and options.mcp) {
            try expect_line(text, "uwz_mcp_events_total{event=\"call\"} 18446744073709551615");
        }
        if (options.metrics and options.s3) {
            try expect_line(text, "uwz_s3_latency_microseconds_count 18446744073709551615");
            try expect_line(text, "uwz_s3_latency_microseconds_sum 18446744073709551615");
            try expect_line(text, "uwz_s3_bytes_sent_total 18446744073709551615");
            try expect_line(text, "uwz_s3_retries_total 18446744073709551615");
        }
        @memset(&guarded, 0xA5);
        const exact = try metrics.render(&registry, format, &packets, guarded[1..][0..text.len]);
        try testing.expectEqualStrings(text, exact);
        try testing.expect(guarded[0] == 0xA5);
        try testing.expect(guarded[text.len + 1] == 0xA5);
        @memset(&guarded, 0xA5);
        try testing.expectError(
            error.NoSpaceLeft,
            metrics.render(&registry, format, &packets, guarded[1..text.len]),
        );
        try testing.expect(guarded[0] == 0xA5);
        try testing.expect(guarded[text.len] == 0xA5);
    }
}

fn publish_requests(registry: *metrics.Registry) void {
    for (0..8192) |index| {
        registry.add(.http_requests, 1);
        metrics.add(registry, .bytes_received, 8);
        metrics.observe_http(registry, 200, 1, index + 1);
        metrics.set_pool(registry, .ring, index % 32, 32);
    }
}

test "metrics: concurrent scrapes observe nondecreasing worker counters" {
    var worker = metrics.Registry{};
    {
        const thread = try std.Thread.spawn(.{}, publish_requests, .{&worker});
        defer thread.join();
        var previous = metrics.Registry{};
        for (0..512) |_| {
            var current = metrics.Registry{};
            metrics.merge(&current, &worker);
            try testing.expect(current.get(.http_requests) >= previous.get(.http_requests));
            const bytes = metrics.get(&current, .bytes_received);
            try testing.expect(bytes >= metrics.get(&previous, .bytes_received));
            try testing.expectEqual(0, bytes % 8);
            const ring = metrics.diagnostics(&current, .ring);
            try testing.expect(ring.active <= ring.capacity);
            previous = current;
        }
    }
    try testing.expectEqual(8192, worker.get(.http_requests));
    try testing.expectEqual(65536, metrics.get(&worker, .bytes_received));
    var output: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&worker, .prometheus, null, &output);
    try expect_line(text, "uwz_http_latency_microseconds_count 8192");
    try expect_line(text, "uwz_http_latency_microseconds_sum 8192");
}

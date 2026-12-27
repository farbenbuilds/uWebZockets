//! Check public scrape output with fixed worker registries and caller storage.

const std = @import("std");
const options = @import("module_options");
const metrics = @import("test_support").metrics;
const testing = std.testing;

fn expect_line(text: []const u8, comptime line: []const u8) !void {
    try testing.expectEqual(1, std.mem.count(u8, text, "\n" ++ line ++ "\n"));
}

test "jobs: metrics expose idle queue series only when enabled" {
    try testing.expectEqual(options.metrics, @FieldType(metrics.Registry, "jobs") != void);
    const worker = metrics.Registry{};
    var output: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&worker, .prometheus, null, &output);
    inline for (.{ "enqueued", "completed", "failed" }) |name| {
        try expect_line(text, "uwz_jobs_" ++ name ++ "_total 0");
    }
    inline for (.{ "claimed", "retried", "dead", "lease_expired" }) |name| {
        const counter = "uwz_jobs_" ++ name ++ "_total";
        if (options.metrics) {
            try expect_line(text, "# TYPE " ++ counter ++ " counter");
            try expect_line(text, counter ++ " 0");
        } else {
            try testing.expect(std.mem.find(u8, text, counter) == null);
        }
    }
    inline for (.{ "queue_depth", "oldest_age_ms" }) |name| {
        const gauge = "uwz_jobs_" ++ name;
        if (options.metrics) {
            try expect_line(text, "# TYPE " ++ gauge ++ " gauge");
            try expect_line(text, gauge ++ " 0");
        } else {
            try testing.expect(std.mem.find(u8, text, gauge) == null);
        }
    }
}

test "jobs: metrics add worker events and pool usage but take shared queue maxima" {
    var first = metrics.Registry{};
    var second = metrics.Registry{};
    metrics.add_jobs(&first, .claimed, 7);
    metrics.add_jobs(&second, .claimed, 5);
    metrics.add_jobs(&first, .retried, 2);
    metrics.add_jobs(&second, .dead, 1);
    metrics.add_jobs(&first, .lease_expired, 3);
    metrics.add_jobs(&second, .lease_expired, 2);
    metrics.set_jobs_queue(&first, .{ .depth = 8, .oldest_age_ms = 20 });
    metrics.set_jobs_queue(&second, .{ .depth = 6, .oldest_age_ms = 35 });
    metrics.set_pool(&first, .jobs, 2, 3);
    metrics.set_pool(&second, .jobs, 1, 2);

    var snapshot = metrics.Registry{};
    metrics.merge(&snapshot, &first);
    metrics.merge(&snapshot, &second);
    var output: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&snapshot, .openmetrics, null, &output);
    try expect_line(text, "uwz_jobs_pool_active 3");
    try expect_line(text, "uwz_jobs_pool_capacity 5");
    try expect_line(text, "uwz_jobs_failed_total 0");
    if (!options.metrics) {
        try testing.expect(std.mem.find(u8, text, "uwz_jobs_claimed") == null);
        try testing.expect(std.mem.find(u8, text, "uwz_jobs_queue_depth") == null);
        return;
    }
    try expect_line(text, "# TYPE uwz_jobs_claimed counter");
    try expect_line(text, "uwz_jobs_claimed_total 12");
    try expect_line(text, "uwz_jobs_retried_total 2");
    try expect_line(text, "uwz_jobs_dead_total 1");
    try expect_line(text, "uwz_jobs_lease_expired_total 5");
    try expect_line(text, "uwz_jobs_queue_depth 8");
    try expect_line(text, "uwz_jobs_oldest_age_ms 35");
    try testing.expect(std.mem.endsWith(u8, text, "# EOF\n"));
}

test "jobs: metrics saturate counters and clear queue age on drain" {
    if (!options.metrics) return;
    var worker = metrics.Registry{};
    metrics.add_jobs(&worker, .claimed, std.math.maxInt(u64));
    metrics.add_jobs(&worker, .claimed, 1);
    metrics.set_jobs_queue(&worker, .{ .depth = 1, .oldest_age_ms = 13 });
    metrics.set_jobs_queue(&worker, .{ .depth = 0, .oldest_age_ms = 13 });
    var snapshot = metrics.Registry{};
    metrics.merge(&snapshot, &worker);
    metrics.merge(&snapshot, &worker);
    var output: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&snapshot, .prometheus, null, &output);
    try expect_line(text, "uwz_jobs_claimed_total 18446744073709551615");
    try expect_line(text, "uwz_jobs_queue_depth 0");
    try expect_line(text, "uwz_jobs_oldest_age_ms 0");
}

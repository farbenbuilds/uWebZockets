const std = @import("std");
const testing = std.testing;
const features = @import("module_options");
const uz = @import("test_support").public_api;
const memory = uz.memory_cache;
const metrics = uz.metrics;
const trace = uz.trace;

const Local = memory.cache([]const u8, .{ .capacity = 3, .blocks = 2, .block_bytes = 16 });
const private_key = "secret-user-ref";
const private_value = "credential-body";
const key = memory.Key{ .bytes = private_key };
const larger = "0123456789abcdef0123456789abcdef";

fn exercise(local: *Local) !void {
    var dest: [32]u8 = undefined;
    try testing.expectEqual(null, try local.get(key, &dest, 4));
    try local.put(key, private_value, .forever, 4);
    try testing.expect(try local.contains(key, 5));
    try testing.expectError(error.BufferTooSmall, local.get(key, dest[0..1], 6));
    try testing.expectEqualStrings(private_value, (try local.get(key, &dest, 7)).?);
    try local.put(.{ .integer = 1 }, "x", .forever, 8);
    try local.put(.{ .integer = 2 }, larger, .{ .after_ms = 2 }, 9);
    try testing.expectEqual(1, local.sweep(11, 3));
    try testing.expectEqual(memory.Stats{
        .hits = 1,
        .misses = 1,
        .evictions = 2,
        .expirations = 1,
    }, local.stats(11));
}

test "memory cache: observations use fixed counters without key or value labels" {
    if (!features.metrics) return;
    var registry = metrics.Registry{};
    var local: Local = undefined;
    try local.init(.{ .diagnostics = .{ .metrics = &registry } });
    defer local.deinit();
    try exercise(&local);
    try testing.expectEqual(1, metrics.get(&registry, .cache_hits));
    try testing.expectEqual(1, metrics.get(&registry, .cache_misses));
    try testing.expectEqual(2, metrics.get(&registry, .cache_evictions));
    var dest: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&registry, .prometheus, null, &dest);
    try testing.expect(std.mem.find(u8, text, "uwz_cache_evictions_total 2\n") != null);
    try testing.expect(std.mem.find(u8, text, private_key) == null);
    try testing.expect(std.mem.find(u8, text, private_value) == null);
}

fn entropy(_: ?*anyopaque, dest: []u8) error{EntropyFailed}!void {
    @memset(dest, 0x47);
}

test "memory cache: observations trace outcomes with no private attributes or events" {
    if (!features.trace) return;
    var slots: [1]trace.Slot = @splat(.{});
    var spans: [5]trace.Span = undefined;
    var tracer = trace.Worker{
        .slots = &slots,
        .queue = .{ .storage = &spans },
        .entropy = .{ .fill = entropy },
    };
    var local: Local = undefined;
    try testing.expectError(error.MissingTraceClock, local.init(.{ .diagnostics = .{ .tracer = &tracer } }));
    const request = try trace.start(&tracer, .{ .name = "request", .start_ns = 1 });
    try testing.expectError(error.UnexpectedTraceParent, local.init(.{
        .diagnostics = .{ .tracer = &tracer, .parent = trace.parent(request) },
        .trace_io = testing.io,
    }));
    trace.end(request, 2);
    var discarded: trace.Span = undefined;
    try testing.expect(trace.pop(&tracer.queue, &discarded));
    try local.init(.{ .diagnostics = .{ .tracer = &tracer }, .trace_io = testing.io });
    defer local.deinit();
    try exercise(&local);
    try testing.expectEqual(4, trace.pending(&tracer.queue));
    for ([_][]const u8{ "cache.miss", "cache.hit", "cache.eviction", "cache.eviction" }) |expected| {
        var span: trace.Span = undefined;
        try testing.expect(trace.pop(&tracer.queue, &span));
        try testing.expectEqualStrings(expected, span.name[0..span.name_len]);
        try testing.expectEqual(trace.Kind.internal, span.kind);
        try testing.expectEqual(null, span.parent_span_id);
        try testing.expectEqual(trace.Status.ok, span.status);
        try testing.expect(span.start_ns > 0);
        try testing.expectEqual(span.start_ns, span.end_ns);
        try testing.expectEqual(0, span.attribute_count);
        try testing.expectEqual(0, span.event_count);
    }
}

test "memory cache: observations compile out independently and local statistics remain available" {
    const binding = @FieldType(memory.Config, "diagnostics");
    try testing.expectEqual(features.metrics, @FieldType(binding, "metrics") != void);
    try testing.expectEqual(features.trace, @FieldType(binding, "tracer") != void);
    try testing.expectEqual(features.trace, @FieldType(memory.Config, "trace_io") != void);
    var local: Local = undefined;
    try local.init(.{});
    defer local.deinit();
    try exercise(&local);
}

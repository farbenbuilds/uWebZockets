//! Application modules contribute fixed operation names without passing payloads.
const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;
const diagnostics = uz.diagnostics;
const metrics = uz.metrics;
const trace = uz.trace;
const testing = std.testing;

test "module diagnostics: S3 calls, job outcomes, cache results and duplicate completions" {
    if (!options.metrics) return;
    var registry = metrics.Registry{};
    const binding = diagnostics.Binding{ .metrics = &registry };
    const operations = [_]diagnostics.Operation{
        .s3_get_object, .s3_head_object, .s3_put_object, .s3_delete_object, .s3_list_objects,
        .job_enqueue,   .job_execute,    .job_execute,
    };
    for (operations, 0..) |operation, index| {
        var activity = diagnostics.begin(binding, operation, 11);
        diagnostics.finish(&activity, if (index == 0 or index == 7) .failed else .ok, 18);
        diagnostics.finish(&activity, .failed, 20);
    }
    diagnostics.cache(binding, .hit, 20, 21);
    diagnostics.cache(binding, .miss, 20, 21);
    diagnostics.cache(binding, .eviction, 20, 21);
    try testing.expectEqual(5, metrics.get(&registry, .s3_calls));
    try testing.expectEqual(1, metrics.get(&registry, .s3_errors));
    try testing.expectEqual(1, metrics.get(&registry, .jobs_enqueued));
    try testing.expectEqual(1, metrics.get(&registry, .jobs_completed));
    try testing.expectEqual(1, metrics.get(&registry, .jobs_failed));
    try testing.expectEqual(1, metrics.get(&registry, .cache_hits));
    try testing.expectEqual(1, metrics.get(&registry, .cache_misses));
    try testing.expectEqual(1, metrics.get(&registry, .cache_evictions));
}

fn entropy(ctx: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const next: *u8 = @ptrCast(ctx.?);
    @memset(bytes, next.*);
    next.* += 1;
}

test "module diagnostics: copied parent propagates after job handoff and when sampled out" {
    if (!options.trace) return;
    var slots: [2]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var next: u8 = 1;
    var worker: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &storage },
        .entropy = .{ .context = &next, .fill = entropy },
    };
    const upstream = "00-11111111111111111111111111111111-2222222222222222-01";
    const parent = trace.inbound(upstream, "vendor=example").?;
    var binding = diagnostics.Binding{ .tracer = &worker, .parent = parent };
    var producer = diagnostics.begin(binding, .job_enqueue, 10);
    const envelope = try trace.format_traceparent(producer.span.?.context);
    diagnostics.finish(&producer, .ok, 20);
    binding.parent = trace.inbound(&envelope, parent.tracestate);
    var job = diagnostics.begin(binding, .job_execute, 21);
    const job_id = job.span.?.context.span_id;
    binding.parent = trace.parent(job.span.?);
    diagnostics.cache(binding, .miss, 22, 23);
    var object = diagnostics.begin(binding, .s3_put_object, 24);
    diagnostics.finish(&object, .failed, 25);
    diagnostics.finish(&job, .ok, 26);
    const names = [_][]const u8{ "job.enqueue", "cache.miss", "s3.PutObject", "job.execute" };
    const kinds = [_]trace.Kind{ .producer, .internal, .client, .consumer };
    const ids = [_][8]u8{ parent.context.span_id, job_id, job_id, (try trace.parse_traceparent(&envelope)).span_id };
    for (names, kinds, ids, 0..) |name, kind, id, i| {
        var span: trace.Span = undefined;
        try testing.expect(trace.pop(&worker.queue, &span));
        try testing.expectEqualStrings(name, span.name[0..span.name_len]);
        try testing.expectEqual(kind, span.kind);
        try testing.expectEqualSlices(u8, &id, &span.parent_span_id.?);
        try testing.expectEqualSlices(u8, &parent.context.trace_id, &span.context.trace_id);
        try testing.expectEqualStrings("vendor=example", span.tracestate[0..span.tracestate_len]);
        try testing.expectEqual(if (i == 2) trace.Status.failed else .ok, span.status);
        try testing.expectEqual(0, span.attribute_count);
    }
    binding.parent = trace.inbound(upstream[0..53] ++ "00", null);
    var skipped = diagnostics.begin(binding, .s3_get_object, 31);
    try testing.expectEqual(0, skipped.span.?.context.flags);
    diagnostics.finish(&skipped, .ok, 32);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
}

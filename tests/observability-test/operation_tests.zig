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

const transfer = diagnostics.S3Stats{
    .status = 503,
    .bytes_sent = 7_000_000_000,
    .bytes_received = 123,
    .retries = 2,
    .elapsed_ns = 12_345_678,
};

test "module diagnostics: S3 retries and duplicate completion count once" {
    if (!options.s3 or !options.metrics) return;
    var registry = metrics.Registry{};
    const binding = diagnostics.Binding{ .metrics = &registry };
    var part = diagnostics.begin(binding, .s3_upload_part, 40);
    diagnostics.finish_s3(&part, .failed, transfer, 80);
    diagnostics.finish_s3(&part, .failed, transfer, 90);
    diagnostics.finish(&part, .failed, 91);
    try testing.expectEqual(1, metrics.get(&registry, .s3_calls));
    try testing.expectEqual(1, metrics.get(&registry, .s3_errors));
    var storage: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&registry, .prometheus, null, &storage);
    for ([_][]const u8{
        "uwz_s3_operations_total{operation=\"upload_part\"} 1\n",
        "uwz_s3_responses_total{class=\"5xx\"} 1\n",
        "uwz_s3_bytes_sent_total 7000000000\n",
        "uwz_s3_bytes_received_total 123\n",
        "uwz_s3_retries_total 2\n",
        "uwz_s3_latency_microseconds_count 1\n",
        "uwz_s3_latency_microseconds_sum 12345\n",
    }) |line| try testing.expect(std.mem.find(u8, text, line) != null);
}

test "module diagnostics: a successful HTTP status can still carry an S3 error" {
    if (!options.s3 or !options.metrics) return;
    var registry = metrics.Registry{};
    const binding = diagnostics.Binding{ .metrics = &registry };
    var activity = diagnostics.begin(binding, .s3_complete_multipart_upload, 10);
    var stats = transfer;
    stats.status = 200;
    diagnostics.finish_s3(&activity, .failed, stats, 20);
    try testing.expectEqual(1, metrics.get(&registry, .s3_errors));
    var storage: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&registry, .prometheus, null, &storage);
    const line = "uwz_s3_responses_total{class=\"2xx\"} 1\n";
    try testing.expect(std.mem.find(u8, text, line) != null);
}

test "module diagnostics: S3 spans expose static operation names and numeric fields only" {
    if (!options.s3 or !options.trace) return;
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var next: u8 = 1;
    var worker: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &storage },
        .entropy = .{ .context = &next, .fill = entropy },
    };
    const operations = [_]diagnostics.Operation{
        .s3_get_object,                .s3_put_object,
        .s3_delete_object,             .s3_head_object,
        .s3_list_objects,              .s3_copy_object,
        .s3_create_multipart_upload,   .s3_upload_part,
        .s3_complete_multipart_upload, .s3_abort_multipart_upload,
    };
    const names = [_][]const u8{
        "s3.GetObject",               "s3.PutObject",
        "s3.DeleteObject",            "s3.HeadObject",
        "s3.ListObjectsV2",           "s3.CopyObject",
        "s3.CreateMultipartUpload",   "s3.UploadPart",
        "s3.CompleteMultipartUpload", "s3.AbortMultipartUpload",
    };
    const keys = [_][]const u8{
        "http.response.status_code", "http.request.body.size", "http.response.body.size",
        "uwz.s3.retries",            "uwz.latency_us",
    };
    const values = [_]i64{ 503, 7_000_000_000, 123, 2, 12_345 };
    for (operations, names) |operation, name| {
        var activity = diagnostics.begin(.{ .tracer = &worker }, operation, 40);
        diagnostics.finish_s3(&activity, .failed, transfer, 80);
        diagnostics.finish_s3(&activity, .ok, transfer, 90);
        var span: trace.Span = undefined;
        try testing.expect(trace.pop(&worker.queue, &span));
        try testing.expectEqualStrings(name, span.name[0..span.name_len]);
        try testing.expectEqual(.client, span.kind);
        try testing.expectEqual(.failed, span.status);
        try testing.expectEqual(40, span.start_ns);
        try testing.expectEqual(80, span.end_ns);
        try testing.expectEqual(0, span.dropped_attributes);
        try testing.expectEqual(keys.len, span.attribute_count);
        for (keys, values, span.attributes[0..span.attribute_count]) |key, value, *attribute| {
            try testing.expectEqualStrings(key, attribute.key[0..attribute.key_len]);
            try testing.expectEqual(value, attribute.integer.?);
            try testing.expectEqual(0, attribute.value_len);
        }
    }
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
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

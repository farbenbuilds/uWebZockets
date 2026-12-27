//! Decode with independent OTLP field numbers so a bad schema cannot round-trip unnoticed.
const std = @import("std");
const support = @import("test_support");
const otlp = support.public_api.otlp;
const trace = support.public_api.trace;
const proto = @import("uz.proto");
const testing = std.testing;
const c = @import("c");
const peers = @import("../transport-test/client_tests.zig");

const resource: otlp.Resource = .{ .service_name = "shop", .service_version = "1.2" };
const parent = "00-11111111111111111111111111111111-2222222222222222-01";

fn entropy(_: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    @memset(bytes, 0x33);
}

fn make_worker(slots: []trace.Slot, storage: []trace.Span) trace.Worker {
    return .{
        .slots = slots,
        .queue = .{ .storage = storage },
        .entropy = .{ .context = null, .fill = entropy },
    };
}

fn enqueue(worker: *trace.Worker) !void {
    const handle = try trace.start(worker, .{
        .name = "checkout",
        .kind = .server,
        .start_ns = 1_700_000_000_123_456_789,
        .parent = trace.inbound(parent, "vendor=abc"),
    });
    try testing.expect(trace.attribute(handle, "http.route", "/cart/:id"));
    try testing.expect(trace.attribute_int(handle, "http.response.status_code", 503));
    try testing.expect(trace.event(handle, "unavailable", 1_700_000_000_123_456_790));
    trace.set_status(handle, .failed);
    trace.end(handle, 1_700_000_000_123_456_799);
}

pub fn field(bytes: []const u8, number: u29, index: usize) !proto.Value {
    var decoder = try proto.Decoder.init(bytes, .{});
    var seen: usize = 0;
    while (try decoder.next()) |entry| {
        if (entry.number != number) continue;
        if (seen == index) return entry.value;
        seen += 1;
    }
    return error.MissingField;
}

fn key_value(bytes: []const u8, key: []const u8) ![]const u8 {
    try testing.expectEqualStrings(key, (try field(bytes, 1, 0)).bytes);
    return (try field(bytes, 2, 0)).bytes;
}

test "trace redaction: OTLP filters direct string and integer records independently of the tracer" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    var spans: [1]trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &spans[0]));
    for (spans[0].attributes[0..2], [_][]const u8{ "url.query", "auth.TOKEN" }) |*attribute, key| {
        @memcpy(attribute.key[0..key.len], key);
        attribute.key_len = @intCast(key.len);
    }
    var output: [1024]u8 = undefined;
    const request = try otlp.encode(&spans, resource, &output);
    const resources = (try field(request, 1, 0)).bytes;
    const scope = (try field(resources, 2, 0)).bytes;
    const span = (try field(scope, 2, 0)).bytes;
    try testing.expectError(error.MissingField, field(span, 9, 0));
    try testing.expectEqual(2, (try field(span, 10, 0)).varint);
    try testing.expect(std.mem.find(u8, request, "/cart/:id") == null);
}

test "OTLP golden request retains span identity, timing, typed attributes and resource" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    var spans: [1]trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &spans[0]));
    var output: [1024]u8 = undefined;
    const request = try otlp.encode(&spans, resource, &output);
    const resources = (try field(request, 1, 0)).bytes;
    const meta = (try field(resources, 1, 0)).bytes;
    const name = try key_value((try field(meta, 1, 0)).bytes, "service.name");
    const version = try key_value((try field(meta, 1, 1)).bytes, "service.version");
    try testing.expectEqualStrings("shop", (try field(name, 1, 0)).bytes);
    try testing.expectEqualStrings("1.2", (try field(version, 1, 0)).bytes);
    const scope = (try field(resources, 2, 0)).bytes;
    const span = (try field(scope, 2, 0)).bytes;
    try testing.expectError(error.MissingField, field(scope, 2, 1));
    const trace_id: [16]u8 = @splat(0x11);
    const parent_id: [8]u8 = @splat(0x22);
    const span_id: [8]u8 = @splat(0x33);
    try testing.expectEqualSlices(u8, &trace_id, (try field(span, 1, 0)).bytes);
    try testing.expectEqualSlices(u8, &span_id, (try field(span, 2, 0)).bytes);
    try testing.expectEqualStrings("vendor=abc", (try field(span, 3, 0)).bytes);
    try testing.expectEqualSlices(u8, &parent_id, (try field(span, 4, 0)).bytes);
    try testing.expectEqualStrings("checkout", (try field(span, 5, 0)).bytes);
    try testing.expectEqual(2, (try field(span, 6, 0)).varint);
    try testing.expectEqual(1_700_000_000_123_456_789, (try field(span, 7, 0)).fixed64);
    try testing.expectEqual(1_700_000_000_123_456_799, (try field(span, 8, 0)).fixed64);
    const route = try key_value((try field(span, 9, 0)).bytes, "http.route");
    const code = try key_value((try field(span, 9, 1)).bytes, "http.response.status_code");
    try testing.expectEqualStrings("/cart/:id", (try field(route, 1, 0)).bytes);
    try testing.expectEqual(503, (try field(code, 3, 0)).varint);
    const event = (try field(span, 11, 0)).bytes;
    try testing.expectEqual(1_700_000_000_123_456_790, (try field(event, 1, 0)).fixed64);
    try testing.expectEqualStrings("unavailable", (try field(event, 2, 0)).bytes);
    const status = (try field(span, 15, 0)).bytes;
    try testing.expectEqual(2, (try field(status, 3, 0)).varint);
    try testing.expectEqual(1, (try field(span, 16, 0)).fixed32);
    const short = output[0 .. request.len - 1];
    try testing.expectError(error.NoSpace, otlp.encode(&spans, resource, short));
}

test "OTLP encoder rejects invalid identifiers and broken bounds on caller-provided spans" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    var output: [1024]u8 = undefined;
    for (0..9) |case| {
        var span = storage[0];
        switch (case) {
            0 => span.context.trace_id = @splat(0),
            1 => span.context.span_id = @splat(0),
            2 => span.parent_span_id = @as([8]u8, @splat(0)),
            3 => span.name_len = trace.max_name + 1,
            4 => span.end_ns = span.start_ns - 1,
            5 => span.tracestate_len = trace.max_tracestate + 1,
            6 => span.events[0].name_len = 0,
            7 => span.attributes[0].key_len = 0,
            8 => span.attributes[0].value_len = trace.max_value + 1,
            else => unreachable,
        }
        try testing.expectError(error.InvalidSpan, otlp.encode(&.{span}, resource, &output));
    }
}

test "OTLP maximum batch preserves every bounded attribute and event" {
    const key: [trace.max_value]u8 = @splat('k');
    const value: [trace.max_value]u8 = @splat('v');
    const state = key ++ "=" ++ value[1..];
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [otlp.max_batch_size + 1]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    const handle = try trace.start(&worker, .{
        .name = value[0..trace.max_name],
        .start_ns = 1,
        .parent = trace.inbound(parent, state),
    });
    for (0..trace.max_attributes) |index| {
        var attribute_key: [trace.max_key]u8 = @splat('k');
        attribute_key[0] = @intCast('a' + index);
        try testing.expect(trace.attribute(handle, &attribute_key, &value));
    }
    try testing.expect(!trace.attribute(handle, "excess", ""));
    for (0..trace.max_events) |_| {
        try testing.expect(trace.event(handle, value[0..trace.max_name], 2));
    }
    try testing.expect(!trace.event(handle, "excess", 2));
    trace.end(handle, 3);
    for (storage[1..]) |*span| span.* = storage[0];
    const meta = otlp.Resource{ .service_name = &key, .service_version = &value };
    var output: [otlp.max_request_bytes]u8 = undefined;
    const request = try otlp.encode(storage[1..], meta, &output);
    const resources = (try field(request, 1, 0)).bytes;
    const scope = (try field(resources, 2, 0)).bytes;
    const last = (try field(scope, 2, otlp.max_batch_size - 1)).bytes;
    try testing.expectEqualStrings(state, (try field(last, 3, 0)).bytes);
    _ = try field(last, 9, trace.max_attributes - 1);
    try testing.expectEqual(1, (try field(last, 10, 0)).varint);
    _ = try field(last, 11, trace.max_events - 1);
    try testing.expectEqual(1, (try field(last, 12, 0)).varint);
    try testing.expectError(error.InvalidBatchSize, otlp.encode(&storage, meta, &output));
    try testing.expectError(error.InvalidBatchSize, otlp.encode(&.{}, meta, &output));
}

test "OTLP response rejects impossible partial successes and malformed protobuf" {
    try testing.expectEqual(0, try otlp.decode_response("", 2));
    try testing.expectEqual(1, try otlp.decode_response("\x0a\x02\x08\x01", 2));
    const too_many_rejected = "\x0a\x02\x08\x03";
    try testing.expectError(error.InvalidRejectionCount, otlp.decode_response(too_many_rejected, 2));
    try testing.expectError(error.Truncated, otlp.decode_response("\x0a\x02\x08", 2));
    try testing.expectError(error.InvalidRejectionCount, otlp.decode_response(
        "\x0a\x0b\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01",
        2,
    ));
    const oversized: [otlp.max_response_bytes + 1]u8 = @splat(0);
    try testing.expectError(error.MessageLimit, otlp.decode_response(&oversized, 2));
}

test "fuzz: OTLP partial success cannot account for more spans than the sent batch" {
    try testing.fuzz({}, fuzz_response, .{ .corpus = &.{
        "",
        "\x0a\x02\x08\x01",
        "\x0a\x02\x08\x10",
        "\x0a\x05\x08\x02\x12\x01x",
        "\x0a\x80\x00",
    } });
}

fn fuzz_response(_: void, smith: *testing.Smith) !void {
    @disableInstrumentation();
    var input: [otlp.max_response_bytes + 1]u8 = undefined;
    const len: usize = @intCast(smith.sliceWeightedBytes(&input, &.{
        .rangeAtMost(u8, 0, 0xff, 1),
        .rangeAtMost(u8, 0, 16, 4),
        .value(u8, 0x0a, 4),
        .value(u8, 0x08, 3),
    }));
    const rejected = otlp.decode_response(input[0..len], 4) catch return;
    try testing.expect(rejected <= 4);
}

fn context(marker: *u8) support.modules.WorkerContext {
    return .{ .worker_index = 0, .io = testing.io, .loop = marker, .config = marker };
}

fn exporter_for(queue: *trace.Queue, port: u16, ca_path: [:0]const u8) otlp.Exporter {
    return .{
        .queue = queue,
        .config = .{
            .resource = resource,
            .destination = .{ .https = .{
                .host = "127.0.0.1",
                .authority = "localhost",
                .port = port,
                .ca_path = ca_path,
            } },
            .batch_size = 2,
            .initial_backoff_ms = 20,
            .max_retries = 1,
            .flush_interval_ms = 60_000,
            .shutdown_timeout_ms = 3000,
        },
    };
}

fn drain(exporter: *otlp.Exporter) !void {
    var registry = support.modules.Registry{};
    defer registry.deinit();
    var marker: u8 = 0;
    const worker = context(&marker);
    try registry.provide(otlp.hooks(exporter));
    try registry.start(&worker);
    registry.stop(&worker);
}

/// One CA per test, with a localhost-only leaf and no machine trust-store dependency.
const Collector = struct {
    directory: testing.TmpDir,
    ca_path: [:0]const u8,
    tls: *c.SSL_CTX,
};

fn new_collector() !Collector {
    var directory = testing.tmpDir(.{});
    errdefer directory.cleanup();
    const path = try std.fs.path.joinZ(
        testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "otlp-ca.pem" },
    );
    errdefer testing.allocator.free(path);
    var pki = try peers.generate_test_pki();
    defer pki.deinit();
    return .{
        .directory = directory,
        .ca_path = path,
        .tls = try peers.prepare_tls(&pki, path, .default),
    };
}

fn close_collector(collector: *Collector) void {
    c.SSL_CTX_free(collector.tls);
    testing.allocator.free(collector.ca_path);
    collector.directory.cleanup();
}

const success = "HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\n" ++
    "Content-Length: 0\r\nConnection: close\r\n\r\n";
const busy = "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

test "OTLP flush retries the same POST with verified TLS and bounded backoff" {
    var collector = try new_collector();
    defer close_collector(&collector);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    var encoded: [1024]u8 = undefined;
    const body = try otlp.encode(storage[0..1], resource, &encoded);
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ busy, success },
        .expected_host = "localhost",
        .expected_post = .{
            .path = "/v1/traces",
            .content_type = "application/x-protobuf",
            .body = body,
        },
    } });
    defer peers.stop_peer(&peer);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    const before = std.Io.Clock.awake.now(testing.io);
    try drain(&exporter);
    const elapsed = before.untilNow(testing.io, .awake);
    try testing.expect(elapsed.nanoseconds >= 20 * std.time.ns_per_ms);
    try testing.expectEqual(2, exporter.attempts.load(.monotonic));
    try testing.expectEqual(1, exporter.sent.load(.monotonic));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
}

test "OTLP splits batches and counts partial or permanent failures without replay" {
    var collector = try new_collector();
    defer close_collector(&collector);
    const partial = "HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\n" ++
        "Content-Length: 4\r\nConnection: close\r\n\r\n\x0a\x02\x08\x01";
    const bad = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ partial, bad },
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    for (0..3) |_| try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    try drain(&exporter);
    try testing.expectEqual(2, exporter.attempts.load(.monotonic));
    try testing.expectEqual(1, exporter.sent.load(.monotonic));
    try testing.expectEqual(2, trace.dropped(&worker));
}

test "OTLP never disables TLS verification on a hostname mismatch" {
    var collector = try new_collector();
    defer close_collector(&collector);
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{success},
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.destination.https.authority = "wrong.example";
    try drain(&exporter);
    try testing.expectEqual(0, exporter.sent.load(.monotonic));
    try testing.expectEqual(1, trace.dropped(&worker));
}

test "OTLP limits retries and respects a shutdown budget shorter than Retry-After" {
    var collector = try new_collector();
    defer close_collector(&collector);
    const throttle = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n" ++
        "Content-Length: 0\r\nConnection: close\r\n\r\n";
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ busy, busy, throttle },
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.batch_size = 1;
    exporter.config.max_backoff_ms = 60_000;
    try drain(&exporter);
    try testing.expectEqual(3, exporter.attempts.load(.monotonic));
    try testing.expectEqual(0, exporter.sent.load(.monotonic));
    try testing.expectEqual(2, trace.dropped(&worker));
}

test "OTLP Retry-After on a final attempt delays the next batch before sending" {
    var collector = try new_collector();
    defer close_collector(&collector);
    const throttle = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\n" ++
        "Content-Length: 0\r\nConnection: close\r\n\r\n";
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ throttle, success },
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.batch_size = 1;
    exporter.config.max_retries = 0;
    const before = std.Io.Clock.awake.now(testing.io);
    try drain(&exporter);
    try testing.expect(before.untilNow(testing.io, .awake).nanoseconds >= std.time.ns_per_s);
    try testing.expectEqual(2, exporter.attempts.load(.monotonic));
    try testing.expectEqual(1, exporter.sent.load(.monotonic));
    try testing.expectEqual(1, trace.dropped(&worker));
}

test "OTLP Retry-After beyond local backoff pauses the queue and wakes on stop" {
    var collector = try new_collector();
    defer close_collector(&collector);
    const throttle = "HTTP/1.1 503 Unavailable\r\nRetry-After: 5\r\n" ++
        "Content-Length: 0\r\nConnection: close\r\n\r\n";
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ throttle, success },
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.batch_size = 1;
    exporter.config.max_backoff_ms = 30;
    exporter.config.shutdown_timeout_ms = 500;
    var marker: u8 = 0;
    const owner = context(&marker);
    const hooks = otlp.hooks(&exporter);
    const before = std.Io.Clock.awake.now(testing.io);
    try hooks.start(hooks.context, &owner);
    {
        defer hooks.deinit.?(hooks.context);
        defer hooks.stop(hooks.context, &owner);
        try await_counter(&worker.queue.export_drops);
        try std.Io.sleep(testing.io, .fromMilliseconds(60), .awake);
        try testing.expectEqual(1, exporter.attempts.load(.monotonic));
        try testing.expectEqual(1, trace.pending(&worker.queue));
    }
    try testing.expect(before.untilNow(testing.io, .awake).nanoseconds < 2 * std.time.ns_per_s);
    try testing.expectEqual(1, exporter.attempts.load(.monotonic));
    try testing.expectEqual(0, exporter.sent.load(.monotonic));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(2, trace.dropped(&worker));
}

test "OTLP Retry-After accepts a valid IMF-fixdate and rejects a mismatched weekday" {
    var collector = try new_collector();
    defer close_collector(&collector);
    const invalid = "HTTP/1.1 502 Bad Gateway\r\nRetry-After: Wed, 29 Feb 2400 19:15:59 GMT\r\n" ++
        "Content-Length: 0\r\nConnection: close\r\n\r\n";
    const throttle = "HTTP/1.1 504 Gateway Timeout\r\nRetry-After: Tue, 29 Feb 2400 19:15:59 GMT\r\n" ++
        "Content-Length: 0\r\nConnection: close\r\n\r\n";
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ invalid, throttle, success },
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.batch_size = 1;
    try drain(&exporter);
    try testing.expectEqual(2, exporter.attempts.load(.monotonic));
    try testing.expectEqual(0, exporter.sent.load(.monotonic));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(2, trace.dropped(&worker));
}

/// Pin only civil time to 2026-01-05 01:02:03 UTC. Deadlines still run normally.
fn retry_date_clock(_: ?*anyopaque, which: std.Io.Clock) std.Io.Timestamp {
    if (which != .real) return which.now(testing.io);
    return .{ .nanoseconds = 1_767_574_923 * std.time.ns_per_s };
}

const DateEffect = enum { throttled, expired, malformed };

fn expect_retry_date(collector: *const Collector, value: []const u8, effect: DateEffect) !void {
    var buffer: [192]u8 = undefined;
    const reply = try std.fmt.bufPrint(
        &buffer,
        "HTTP/1.1 503 Unavailable\r\nRetry-After: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{value},
    );
    var peer = try peers.start_peer(.{ .tls = .{
        .context = collector.tls,
        .responses = &.{ reply, success },
    } });
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    if (effect == .throttled) try enqueue(&worker);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.batch_size = 1;
    exporter.config.max_retries = if (effect == .throttled) 0 else 1;
    // A malformed date uses local backoff and cannot fit in the drain budget.
    exporter.config.initial_backoff_ms = 5000;
    var marker: u8 = 0;
    var owner = context(&marker);
    var io_table = testing.io.vtable.*;
    io_table.now = retry_date_clock;
    owner.io.vtable = &io_table;
    const hooks = otlp.hooks(&exporter);
    try hooks.start(hooks.context, &owner);
    hooks.stop(hooks.context, &owner);
    hooks.deinit.?(hooks.context);
    const retried = effect == .expired;
    try testing.expectEqual(@as(u64, if (retried) 2 else 1), exporter.attempts.load(.monotonic));
    try testing.expectEqual(@intFromBool(retried), exporter.sent.load(.monotonic));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    const drops: u64 = switch (effect) {
        .throttled => 2,
        .expired => 0,
        .malformed => 1,
    };
    try testing.expectEqual(drops, trace.dropped(&worker));
}

test "OTLP Retry-After asctime dates throttle subsequent batches with either day padding" {
    var collector = try new_collector();
    defer close_collector(&collector);
    try expect_retry_date(&collector, "Sun Jan  5 01:02:03 2076", .throttled);
    try expect_retry_date(&collector, "Sun Jan 05 01:02:03 2076", .throttled);
    try expect_retry_date(&collector, "Sun Jan  5 01:02:03 1976", .malformed);
    try expect_retry_date(&collector, "Wed Dec 31 23:59:59 1969", .expired);
    try expect_retry_date(&collector, "Thu Dec 31 23:59:59 1969", .malformed);
}

test "OTLP Retry-After RFC 850 retains a date exactly fifty years ahead" {
    var collector = try new_collector();
    defer close_collector(&collector);
    try expect_retry_date(&collector, "Sunday, 05-Jan-76 01:02:03 GMT", .throttled);
    try expect_retry_date(&collector, "Monxxx, 05-Jan-76 01:02:04 GMT", .malformed);
}

test "OTLP Retry-After RFC 850 resolves one second past fifty years to the prior century" {
    var collector = try new_collector();
    defer close_collector(&collector);
    try expect_retry_date(&collector, "Monday, 05-Jan-76 01:02:04 GMT", .expired);
    try expect_retry_date(&collector, "Monday, 05-Jan-76 01:02:04 UTC", .malformed);
    try expect_retry_date(&collector, "Tuesday, 06-Jan-76 01:02:03 GMT", .expired);
    try expect_retry_date(&collector, "Thursday, 05-Feb-76 01:02:03 GMT", .expired);
    try expect_retry_date(&collector, "Sunday, 06-Nov-94 08:49:37 GMT", .expired);
}

fn await_counter(counter: *const std.atomic.Value(u64)) !void {
    for (0..500) |_| {
        if (counter.load(.monotonic) > 0) return;
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }
    return error.ExportNotStarted;
}

test "OTLP drain accepts a late cancellation after the stop callback" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    var exporter = exporter_for(&worker.queue, 0, "");
    exporter.config.destination = .development;
    var marker: u8 = 0;
    const owner = context(&marker);
    const hooks = otlp.hooks(&exporter);
    try enqueue(&worker);
    try hooks.start(hooks.context, &owner);
    hooks.stop(hooks.context, &owner);
    {
        defer hooks.deinit.?(hooks.context);
        // The initial partial batch has drained. The event loop can still
        // publish a final span from an asynchronous service cancellation.
        try await_counter(&exporter.sent);
        try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
        try enqueue(&worker);
    }
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(2, exporter.sent.load(.monotonic));
    try testing.expectEqual(0, trace.dropped(&worker));
}

test "OTLP drain accounts for cancellations published after the deadline" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    var exporter = exporter_for(&worker.queue, 0, "");
    exporter.config.destination = .development;
    exporter.config.shutdown_timeout_ms = 5;
    var marker: u8 = 0;
    const owner = context(&marker);
    const hooks = otlp.hooks(&exporter);
    try hooks.start(hooks.context, &owner);
    hooks.stop(hooks.context, &owner);
    {
        defer hooks.deinit.?(hooks.context);
        try std.Io.sleep(testing.io, .fromMilliseconds(40), .awake);
        try enqueue(&worker);
    }
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, exporter.sent.load(.monotonic));
    try testing.expectEqual(1, trace.dropped(&worker));
}

test "OTLP shutdown bounds an already active TLS request and accounts for pending spans" {
    var collector = try new_collector();
    defer close_collector(&collector);
    var peer = try peers.start_peer(.stall);
    defer peers.stop_peer(&peer);
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    const port = peer.listener.socket.address.getPort();
    var exporter = exporter_for(&worker.queue, port, collector.ca_path);
    exporter.config.batch_size = 1;
    exporter.config.shutdown_timeout_ms = 200;
    exporter.config.request_timeout_ms = 5000;
    var marker: u8 = 0;
    const owner = context(&marker);
    const hooks = otlp.hooks(&exporter);
    try hooks.start(hooks.context, &owner);
    const before = std.Io.Clock.awake.now(testing.io);
    {
        defer hooks.deinit.?(hooks.context);
        defer hooks.stop(hooks.context, &owner);
        try enqueue(&worker);
        try await_counter(&exporter.attempts);
        try enqueue(&worker);
        try enqueue(&worker);
    }
    try testing.expect(before.untilNow(testing.io, .awake).nanoseconds < 2 * std.time.ns_per_s);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(3, trace.dropped(&worker));
}

test "OTLP development exporter flushes partial batches on interval without shutdown" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    var exporter = exporter_for(&worker.queue, 0, "");
    exporter.config.destination = .development;
    exporter.config.flush_interval_ms = 10;
    var marker: u8 = 0;
    const owner = context(&marker);
    const hooks = otlp.hooks(&exporter);
    try hooks.start(hooks.context, &owner);
    defer hooks.deinit.?(hooks.context);
    defer hooks.stop(hooks.context, &owner);
    try enqueue(&worker);
    try await_counter(&exporter.sent);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, exporter.attempts.load(.monotonic));
    otlp.noop(&.{});
}

test "OTLP startup rejects invalid TLS endpoints, capacities and timing before consuming" {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var worker = make_worker(&slots, &storage);
    try enqueue(&worker);
    const valid = exporter_for(&worker.queue, 4318, "ca.pem");
    for (0..9) |case| {
        var exporter = valid;
        const https = &exporter.config.destination.https;
        switch (case) {
            0 => https.port = 0,
            1 => https.host = "collector.invalid",
            2 => https.authority = "not\ra\nname",
            3 => https.ca_path = "",
            4 => https.path = "relative",
            5 => exporter.config.batch_size = otlp.max_batch_size + 1,
            6 => exporter.config.flush_interval_ms = 0,
            7 => exporter.config.shutdown_timeout_ms = 1,
            8 => exporter.config.initial_backoff_ms = exporter.config.max_backoff_ms + 1,
            else => unreachable,
        }
        try testing.expectError(error.InvalidConfiguration, drain(&exporter));
    }
    try testing.expectEqual(1, trace.pending(&worker.queue));
}

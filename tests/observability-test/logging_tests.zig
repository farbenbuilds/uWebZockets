//! Access log tests use fixed storage and exercise the public worker interface.
const std = @import("std");
const logging = @import("test_support").public_api.logging;
const modules = @import("test_support").public_api.modules;
const testing = std.testing;

const request: logging.Record = .{
    .timestamp = 1780012345678,
    .client_ip = "2001:db8::1",
    .method = "GET",
    .path = "/hello?token=private",
    .status = 200,
    .bytes_sent = 701,
    .latency_us = 123,
};

test "access log owns a complete JSON line, strips queries and correlates the trace" {
    var slots: [1]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    var path = "/hello?token=private".*;
    var record = request;
    record.path = &path;
    record.trace_id = @splat(0xab);
    record.span_id = @splat(0x01);
    try testing.expect(logging.enqueue(&ring, record));
    @memset(&path, 'x');

    var line: logging.Line = undefined;
    const output = logging.read(&ring, &line) orelse return error.MissingRecord;
    try testing.expectEqualStrings(
        "{\"timestamp\":1780012345678,\"client_ip\":\"2001:db8::1\",\"method\":\"GET\"," ++
            "\"path\":\"/hello\",\"status\":200,\"bytes_sent\":701,\"latency_us\":123," ++
            "\"trace_id\":\"abababababababababababababababab\"," ++
            "\"span_id\":\"0101010101010101\"}\n",
        output,
    );
    try testing.expect(logging.read(&ring, &line) == null);
    try testing.expectEqual(0, logging.dropped(&ring));
}

test "access log redacts before storage and escapes untrusted text in both formats" {
    var record = request;
    record.path = "/a\"\\\r\n\x1b?private";
    record.client_ip = "bad\nip";
    record.method = "GE\tT";
    record.fields = &.{
        .{ .name = "aUThoRization", .value = "Bearer private" },
        .{ .name = "cookie", .value = "private" },
        .{ .name = "SET-COOKIE", .value = "private" },
        .{ .name = "X-KEY", .value = "private" },
        .{ .name = "query_string", .value = "private" },
        .{ .name = "note", .value = "quote\"\n\x7f" },
    };
    for ([_]logging.Format{ .json, .human }) |format| {
        var slots: [1]logging.Line = undefined;
        var ring: logging.Ring = undefined;
        var secret = "x-key".*;
        try logging.init(&ring, &slots, .{ .format = format, .secret_fields = &.{&secret} });
        @memset(&secret, 'z');
        try testing.expect(logging.enqueue(&ring, record));
        var line: logging.Line = undefined;
        const output = logging.read(&ring, &line) orelse return error.MissingRecord;
        try testing.expect(std.mem.find(u8, output, "private") == null);
        try testing.expectEqual(5, std.mem.count(u8, output, "[REDACTED]"));
        try testing.expectEqual(1, std.mem.count(u8, output, "\n"));
        try testing.expect(std.mem.endsWith(u8, output, "\n"));
        try testing.expect(std.mem.find(u8, output, "bad\\nip") != null);
        try testing.expect(std.mem.find(u8, output, "GE\\tT") != null);
        try testing.expect(std.mem.find(u8, output, "/a\\\"\\\\\\r\\n\\u001b") != null);
        try testing.expect(std.mem.find(u8, output, "quote\\\"\\n\\u007f") != null);
        switch (format) {
            .json => {
                var scratch: [2 * std.atomic.cache_line]u8 = undefined;
                var fixed = std.heap.FixedBufferAllocator.init(&scratch);
                try testing.expect(try std.json.validate(fixed.allocator(), output));
                try testing.expect(std.mem.find(u8, output, "\"span_id\":null") != null);
            },
            .human => try testing.expect(std.mem.find(u8, output, "701 bytes") != null),
        }
    }
}

test "access log honors configured built-in fields and strips queries from URL metadata" {
    var record = request;
    record.trace_id = @splat(0xaf);
    record.fields = &.{.{ .name = "Referer", .value = "https://site/path?key=private" }};
    for ([_]logging.Format{ .json, .human }) |format| {
        var slots: [1]logging.Line = undefined;
        var ring: logging.Ring = undefined;
        try logging.init(&ring, &slots, .{
            .format = format,
            .secret_fields = &.{ "CLIENT_IP", "path", "trace_id", "bytes_sent" },
        });
        try testing.expect(logging.enqueue(&ring, record));
        var line: logging.Line = undefined;
        const output = logging.read(&ring, &line) orelse return error.MissingRecord;
        for ([_][]const u8{ request.client_ip, "/hello", "private", "afafafaf", "701" }) |value| {
            try testing.expect(std.mem.find(u8, output, value) == null);
        }
        if (format == .json) {
            try testing.expect(std.mem.find(u8, output, "\"bytes_sent\":null") != null);
            try testing.expect(std.mem.find(u8, output, "\"trace_id\":null") != null);
        }
    }
}

test "trace redaction: access metadata hides raw URI and path without losing the built-in path" {
    var record = request;
    record.fields = &.{
        .{ .name = "URI", .value = "/private?query" },
        .{ .name = "X-Original-URI", .value = "/private?query" },
        .{ .name = "http.request.uri", .value = "/private?query" },
        .{ .name = "pAtH", .value = "/private?query" },
        .{ .name = "X-Original-Path", .value = "/private?query" },
        .{ .name = "http.request.path", .value = "/private?query" },
        .{ .name = "TraceState", .value = "token=private" },
        .{ .name = "http.route", .value = "/item/:id" },
    };
    for ([_]logging.Format{ .json, .human }) |format| {
        var slots: [1]logging.Line = undefined;
        var ring: logging.Ring = undefined;
        try logging.init(&ring, &slots, .{ .format = format });
        try testing.expect(logging.enqueue(&ring, record));
        var line: logging.Line = undefined;
        const output = logging.read(&ring, &line) orelse return error.MissingRecord;
        try testing.expect(std.mem.find(u8, output, "private") == null);
        try testing.expectEqual(7, std.mem.count(u8, output, "[REDACTED]"));
        try testing.expect(std.mem.find(u8, output, "/hello") != null);
        try testing.expect(std.mem.find(u8, output, "/item/:id") != null);
    }
}

/// The first write stays blocked until the producer has exercised backpressure.
const Stalled = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    writes: usize = 0,
    valid_lines: bool = true,
};

fn stalled_write(context: *anyopaque, bytes: []const u8) logging.SinkError!void {
    const state: *Stalled = @ptrCast(@alignCast(context));
    state.entered.set(testing.io);
    state.release.waitUncancelable(testing.io);
    state.writes += 1;
    if (!std.mem.endsWith(u8, bytes, "}\n")) state.valid_lines = false;
    if (state.writes == 1) return error.NoSpaceLeft;
}

test "access log producer and stop stay nonblocking during stalled I/O and retain write errors" {
    var state: Stalled = .{};
    var slots: [1]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    try testing.expect(logging.enqueue(&ring, request));
    var consumer: logging.Consumer = .{};
    const sink: logging.Sink = .{ .callback = .{ .context = &state, .write = stalled_write } };
    try logging.start(&consumer, &ring, testing.io, sink);
    state.entered.waitUncancelable(testing.io);
    const duplicate = logging.start(&consumer, &ring, testing.io, sink);
    const accepted = logging.enqueue(&ring, request);
    const full = logging.enqueue(&ring, request);
    var line: logging.Line = undefined;
    const stolen = logging.read(&ring, &line);
    logging.request_stop(&consumer);
    const closed = logging.enqueue(&ring, request);
    state.release.set(testing.io);
    try testing.expectError(error.NoSpaceLeft, logging.join(&consumer));
    try testing.expectError(error.ConsumerBusy, duplicate);
    try testing.expectError(error.RingClosed, logging.start(&consumer, &ring, testing.io, sink));
    try testing.expect(accepted);
    try testing.expect(!full);
    try testing.expect(stolen == null);
    try testing.expect(!closed);
    try testing.expectEqual(2, state.writes);
    try testing.expect(state.valid_lines);
    try testing.expectEqual(3, logging.dropped(&ring));
}

test "access log service drains to its file on shutdown and leaves file ownership with caller" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "access.jsonl", .{});
    defer file.close(testing.io);
    var marker: u8 = 0;
    const worker: modules.WorkerContext = .{
        .worker_index = 0,
        .io = testing.io,
        .loop = &marker,
        .config = &marker,
    };
    var slots: [2]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    var service: logging.Service = .{ .ring = &ring, .sink = .{ .file = file } };
    var registry: modules.Registry = .{};
    try registry.provide(logging.service_hooks(&service));
    defer registry.deinit();
    try registry.start(&worker);
    defer registry.stop(&worker);
    try testing.expect(registry.readiness() == null);
    try testing.expect(logging.enqueue(&ring, request));
    try testing.expect(logging.enqueue(&ring, request));
    registry.stop(&worker);
    registry.deinit();
    try testing.expectEqual(0, logging.dropped(&ring));
    try file.writeStreamingAll(testing.io, "done\n");
    var buffer: [3 * logging.max_line_bytes]u8 = undefined;
    const bytes = try tmp.dir.readFile(testing.io, "access.jsonl", &buffer);
    try testing.expectEqual(2, std.mem.count(u8, bytes, "\"path\":\"/hello\""));
    try testing.expect(std.mem.endsWith(u8, bytes, "}\ndone\n"));
}

test "access log bounds configuration, encoded length, field count and UTF-8" {
    var slots: [1]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try testing.expectError(error.InvalidCapacity, logging.init(&ring, &.{}, .{}));
    try testing.expectError(error.InvalidSecretField, logging.init(&ring, &slots, .{
        .secret_fields = &.{"invalid\nname"},
    }));
    try logging.init(&ring, &slots, .{});
    var record = request;
    const controls: [logging.max_line_bytes]u8 = @splat('\n');
    record.path = &controls;
    try testing.expect(!logging.enqueue(&ring, record));
    record.path = "/\xff";
    try testing.expect(!logging.enqueue(&ring, record));
    record.path = request.path;
    const fields: [logging.max_fields + 1]logging.Field = @splat(.{ .name = "a", .value = "b" });
    record.fields = &fields;
    try testing.expect(!logging.enqueue(&ring, record));
    try testing.expectEqual(3, logging.dropped(&ring));
    var line: logging.Line = undefined;
    try testing.expect(logging.read(&ring, &line) == null);
    try testing.expect(logging.enqueue(&ring, request));
    try testing.expect(logging.read(&ring, &line) != null);
}

test "access log wraps a non-power-of-two ring and drops newest on overflow" {
    var slots: [3]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    for (0..5) |_| {
        for ([_]u16{ 200, 302, 404 }) |status| {
            var record = request;
            record.status = status;
            try testing.expect(logging.enqueue(&ring, record));
        }
        try testing.expect(!logging.enqueue(&ring, request));
        try testing.expectEqual(slots.len, logging.pending(&ring));
        var line: logging.Line = undefined;
        for ([_][]const u8{ "200", "302", "404" }) |status| {
            const output = logging.read(&ring, &line) orelse return error.MissingRecord;
            const key = "\"status\":";
            const offset = std.mem.find(u8, output, key) orelse return error.MissingStatus;
            try testing.expectEqualStrings(status, output[offset + key.len ..][0..3]);
        }
        try testing.expect(logging.read(&ring, &line) == null);
        try testing.expectEqual(0, logging.pending(&ring));
    }
    try testing.expectEqual(5, logging.dropped(&ring));
}

test "access log accepts the last byte and rejects an incomplete line without wrapping drops" {
    var slots: [1]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    var line: logging.Line = undefined;
    var record = request;
    record.path = "/";
    try testing.expect(logging.enqueue(&ring, record));
    const base = logging.read(&ring, &line) orelse return error.MissingRecord;
    const path: [logging.max_line_bytes]u8 = @splat('/');
    const available = logging.max_line_bytes - base.len + 1;
    record.path = path[0..available];
    try testing.expect(logging.enqueue(&ring, record));
    const full = logging.read(&ring, &line) orelse return error.MissingRecord;
    try testing.expectEqual(logging.max_line_bytes, full.len);
    try testing.expect(std.mem.endsWith(u8, full, "}\n"));
    ring.lost.store(std.math.maxInt(u64) - 1, .monotonic);
    record.path = path[0 .. available + 1];
    try testing.expect(!logging.enqueue(&ring, record));
    try testing.expect(!logging.enqueue(&ring, record));
    try testing.expectEqual(std.math.maxInt(u64), logging.dropped(&ring));
    try testing.expect(logging.read(&ring, &line) == null);
}

fn publish(ring: *logging.Ring, status: u16) void {
    var record = request;
    record.status = status;
    for (0..128) |_| _ = logging.enqueue(ring, record);
}

test "access log accounts for concurrent producers without torn lines" {
    var slots: [7]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    const thread = try std.Thread.spawn(.{}, publish, .{ &ring, 400 });
    publish(&ring, 200);
    thread.join();
    const accepted = logging.pending(&ring);
    try testing.expect(accepted > 0 and accepted <= slots.len);
    try testing.expectEqual(256, accepted + logging.dropped(&ring));
    var line: logging.Line = undefined;
    for (0..accepted) |_| {
        const output = logging.read(&ring, &line) orelse return error.MissingRecord;
        var scratch: [2 * std.atomic.cache_line]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch);
        try testing.expect(try std.json.validate(fixed.allocator(), output));
    }
    try testing.expectEqual(0, logging.pending(&ring));
}

const std = @import("std");
const support = @import("test_support");
const Session = support.http2_server.server_session(2);
const response = support.http_response;

const capacities = Session.Capacities{
    .header_block_size = 127,
    .request_header_size = 257,
    .body_size = 131,
    .response_header_size = 149,
    .response_header_count = 7,
    .decoded_header_count = 97,
    .dynamic_table_size = 65,
    .route_param_extra_capacity = 3,
};

const Span = struct { start: usize, end: usize };

fn byte_span(comptime T: type, values: []T) Span {
    const start = @intFromPtr(values.ptr);
    return .{ .start = start, .end = start + values.len * @sizeOf(T) };
}

fn storage_spans(storage: Session.Storage) [18]Span {
    return .{
        byte_span(support.http_request.Request, storage.requests),
        byte_span(u8, storage.request_storage),
        byte_span(u8, storage.body_storage),
        byte_span(u8, storage.response_body_storage),
        byte_span(u8, storage.response_header_storage),
        byte_span(support.http2_hpack.Header, storage.decoded_headers),
        byte_span(u8, storage.decoded_header_bytes),
        byte_span(support.http2_hpack.DynamicEntry, storage.dynamic_entries),
        byte_span(u8, storage.dynamic_bytes),
        byte_span(u8, storage.header_block),
        byte_span(u8, storage.frame_buffer),
        byte_span(support.http2_hpack.Header, storage.response_fields),
        byte_span(u8, storage.response_encode),
        byte_span(u8, storage.lowercase_names),
        byte_span([]const u8, storage.header_extra_names),
        byte_span([]const u8, storage.header_extra_values),
        byte_span([]const u8, storage.route_param_names),
        byte_span([]const u8, storage.route_param_values),
    };
}

test "http ownership: HTTP2 exact and misaligned storage remains nonoverlapping" {
    const bytes = try Session.storage_bytes(capacities);
    var backing: [64 * 1024]u8 align(Session.storage_alignment) = undefined;
    try std.testing.expect(bytes + Session.storage_alignment <= backing.len);

    for (0..Session.storage_alignment) |offset| {
        const padding = if (offset == 0) 0 else Session.storage_alignment - offset;
        const region = backing[offset .. offset + padding + bytes];
        const storage = try Session.carve_storage(region, capacities);
        const spans = storage_spans(storage);
        const start = @intFromPtr(region.ptr) + padding;
        try std.testing.expectEqual(start, spans[0].start);
        try std.testing.expectEqual(start + bytes, spans[spans.len - 1].end);
        for (spans, 0..) |span, index| {
            try std.testing.expect(span.start >= start);
            try std.testing.expect(span.end <= start + bytes);
            if (index != 0) try std.testing.expect(spans[index - 1].end <= span.start);
        }
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(storage.requests.ptr) % @alignOf(support.http_request.Request));
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(storage.decoded_headers.ptr) % @alignOf(support.http2_hpack.Header));
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(storage.dynamic_entries.ptr) % @alignOf(support.http2_hpack.DynamicEntry));
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(storage.response_fields.ptr) % @alignOf(support.http2_hpack.Header));
        try std.testing.expectEqual(@as(usize, 66), storage.header_extra_names.len);
        try std.testing.expectEqual(@as(usize, 6), storage.route_param_values.len);
        try std.testing.expectError(error.InvalidHttp2Capacity, Session.carve_storage(region[0 .. region.len - 1], capacities));
        _ = try Session.init(storage);
    }
}

test "http ownership: HTTP2 storage rejects empty and overflowing capacities" {
    const invalid = [_]Session.Capacities{
        .{ .header_block_size = 0 },
        .{ .request_header_size = 0 },
        .{ .body_size = 0 },
        .{ .response_header_size = 0 },
        .{ .response_header_count = 0 },
        .{ .decoded_header_count = 0 },
        .{ .body_size = std.math.maxInt(usize) },
        .{ .decoded_header_count = std.math.maxInt(usize) },
        .{ .dynamic_table_size = std.math.maxInt(usize) },
        .{ .route_param_extra_capacity = std.math.maxInt(usize) },
    };
    var region: [16]u8 = undefined;
    for (invalid) |value| {
        try std.testing.expectError(error.InvalidHttp2Capacity, Session.storage_bytes(value));
        try std.testing.expectError(error.InvalidHttp2Capacity, Session.carve_storage(&region, value));
    }
}

const RenderCapture = struct {
    const ResumeFn = *const fn (*anyopaque) void;

    owner: *response.AsyncResponseState,
    buffer: [16]u8 = undefined,
    output: []const u8 = "",
    wakes: usize = 0,
    sleep_calls: usize = 0,
    writer_calls: usize = 0,

    fn complete(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) !void {
        return error.UnexpectedByteCompletion;
    }

    fn wake(context: *anyopaque) void {
        const capture: *RenderCapture = @ptrCast(@alignCast(context));
        capture.wakes += 1;
    }

    fn sleep(context: *anyopaque, _: u64, _: *anyopaque, _: ResumeFn) void {
        const capture: *RenderCapture = @ptrCast(@alignCast(context));
        capture.sleep_calls += 1;
    }

    fn on_resume(_: *anyopaque) void {}

    fn complete_writer(
        context: *anyopaque,
        _: []const u8,
        _: []const u8,
        render_context: *anyopaque,
        render_fn: response.AsyncRenderFn,
    ) !void {
        const capture: *RenderCapture = @ptrCast(@alignCast(context));
        capture.writer_calls += 1;
        try std.testing.expectEqual(response.AsyncState.completing, capture.owner.state);
        var writer: std.Io.Writer = .fixed(&capture.buffer);
        try render_fn(render_context, &writer);
        capture.output = writer.buffered();
    }

    fn render(context: *anyopaque, writer: *std.Io.Writer) !void {
        const body: *const []const u8 = @ptrCast(@alignCast(context));
        try writer.writeAll(body.*);
    }
};

test "http ownership: async render commits only on success and wakes once" {
    var owner = response.AsyncResponseState{};
    var capture = RenderCapture{ .owner = &owner };
    const token = owner.arm(.{
        .context = &capture,
        .complete_fn = RenderCapture.complete,
        .optional_ops = &.{ .complete_writer = RenderCapture.complete_writer },
        .wake_fn = RenderCapture.wake,
    });
    var body: []const u8 = "rendered response larger than the buffer";
    try std.testing.expectError(error.WriteFailed, token.complete_with_writer("200 OK", "", @ptrCast(&body), RenderCapture.render));
    try std.testing.expect(token.is_pending());
    try std.testing.expectEqual(@as(usize, 0), capture.wakes);
    body = "rendered";
    try token.complete_with_writer("200 OK", "", @ptrCast(&body), RenderCapture.render);
    try std.testing.expectEqualStrings("rendered", capture.output);
    try std.testing.expectEqual(@as(usize, 1), capture.wakes);
    try std.testing.expectError(error.AsyncResponseAlreadyCompleted, token.complete_with_writer("200 OK", "", @ptrCast(&body), RenderCapture.render));
    owner.cancel();
    try std.testing.expectError(error.AsyncResponseExpired, token.complete_with_writer("200 OK", "", @ptrCast(&body), RenderCapture.render));
}

test "http ownership: writer completion rejects body-forbidden status without invoking the transport" {
    var owner = response.AsyncResponseState{};
    var capture = RenderCapture{ .owner = &owner };
    const token = owner.arm(.{
        .context = &capture,
        .complete_fn = RenderCapture.complete,
        .optional_ops = &.{ .complete_writer = RenderCapture.complete_writer },
        .wake_fn = RenderCapture.wake,
    });
    var body: []const u8 = "must not render";
    try std.testing.expectError(error.BodyNotAllowed, token.complete_with_writer("204 No Content", "", @ptrCast(&body), RenderCapture.render));
    try std.testing.expect(token.is_pending());
    try std.testing.expectEqual(@as(usize, 0), capture.writer_calls);
    try std.testing.expectEqual(@as(usize, 0), capture.wakes);
}

test "http ownership: legacy async targets retain their timer callback" {
    var owner = response.AsyncResponseState{};
    var capture = RenderCapture{ .owner = &owner };
    const token = owner.arm(.{
        .context = &capture,
        .complete_fn = RenderCapture.complete,
        .wake_fn = RenderCapture.wake,
        .sleep_fn = RenderCapture.sleep,
    });
    try token.sleep(1, &capture, RenderCapture.on_resume);
    try std.testing.expectEqual(@as(usize, 1), capture.sleep_calls);
    try std.testing.expectError(error.ResponseWriterUnavailable, token.complete_with_writer("200 OK", "", &capture, RenderCapture.render));
    try std.testing.expect(token.is_pending());
}

test "http ownership: direct render writes into the ring and commits complete framing" {
    var queue: [128]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = undefined,
        .write_queue = &queue,
        .write_batch_depth = 1,
    };
    var body: []const u8 = @import("test_support").repeat_fixture("x", 128);
    const headers = "Content-Type: text/html\r\n";
    try std.testing.expectError(error.WriteFailed, response.write_http1_rendered(&conn, "200 OK", headers, @ptrCast(&body), RenderCapture.render));
    try std.testing.expectEqual(@as(usize, 0), conn.write_len);
    try std.testing.expectEqual(@as(usize, 0), conn.write_head);

    body = "<p>text</p>";
    try response.write_http1_rendered(&conn, "200 OK", headers, @ptrCast(&body), RenderCapture.render);
    const expected = "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n" ++ headers ++ "\r\n" ++ "<p>text</p>";
    try std.testing.expectEqualStrings(expected, queue[conn.write_head..][0..conn.write_len]);
    try std.testing.expectError(error.WouldBlock, response.write_http1_rendered(&conn, "200 OK", headers, @ptrCast(&body), RenderCapture.render));
    try std.testing.expectEqualStrings(expected, queue[conn.write_head..][0..conn.write_len]);

    conn.write_len = 0;
    conn.suppress_response_body = true;
    try response.write_http1_rendered(&conn, "200 OK", headers, @ptrCast(&body), RenderCapture.render);
    try std.testing.expectEqualStrings(expected[0 .. expected.len - body.len], queue[conn.write_head..][0..conn.write_len]);
}

const alternating_headers = support.repeat_fixture("X: y\r\nKeep-Alive: timeout=1\r\n", 128);
const closing_fields = support.repeat_fixture("X: y\r\n", 128) ++ "Connection: close\r\n\r\n";

test "http ownership: draining reserves only retained fields and body before wrapping" {
    const body = support.repeat_fixture("b", 3200);
    const expected = "HTTP/1.1 200 OK\r\nContent-Length: 3200\r\nX-First: 1\r\n" ++
        closing_fields ++ body;
    var queue: [4096]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = undefined,
        .write_queue = queue[0 .. expected.len - 1],
        .write_batch_depth = 1,
        .draining = true,
    };
    var output = response.Response{ .target = .{ .tcp = &conn } };
    try output.append_header("Connection", "keep-alive");
    try output.append_header("X-First", "1");
    try std.testing.expectError(error.WouldBlock, output.end_with_headers(
        "200 OK",
        alternating_headers,
        body,
    ));
    try std.testing.expectEqual(0, conn.write_len);
    try std.testing.expect(!output.is_started());
    try std.testing.expect(!conn.close_when_drained);

    conn.write_queue = &queue;
    conn.write_head = queue.len - 7;
    conn.set_write_len(3);
    @memcpy(queue[conn.write_head..][0..3], "old");
    try output.end_with_headers("200 OK", alternating_headers, body);
    try std.testing.expectEqual(expected.len + 3, conn.write_len);
    try std.testing.expectEqualStrings("oldHTTP", queue[conn.write_head..]);
    try std.testing.expectEqualStrings(expected[4..], queue[0 .. conn.write_len - 7]);
    try std.testing.expect(conn.close_when_drained);
}

test "http ownership: draining preserves alternating fields on chunked responses" {
    var queue: [4096]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = undefined,
        .write_queue = &queue,
        .write_batch_depth = 1,
        .draining = true,
    };
    var output = response.Response{ .target = .{ .tcp = &conn } };
    try output.begin_chunked("200 OK", alternating_headers);
    try output.end_chunks();
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++ closing_fields ++ "0\r\n\r\n",
        queue[0..conn.write_len],
    );

    try std.testing.expect(conn.close_when_drained);
}

test "http ownership: draining preserves alternating fields during direct rendering" {
    var queue: [4096]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = undefined,
        .write_queue = &queue,
        .write_batch_depth = 1,
        .draining = true,
    };
    var body: []const u8 = "body";
    try response.write_http1_rendered(
        &conn,
        "200 OK",
        alternating_headers,
        @ptrCast(&body),
        RenderCapture.render,
    );
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n" ++ closing_fields ++ "body",
        queue[conn.write_head..][0..conn.write_len],
    );
    try std.testing.expect(conn.close_when_drained);
}

test "http ownership: draining keeps the file with the caller until the head fits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "asset", .{});
    var caller_owns = true;
    defer if (caller_owns) file.close(std.testing.io);
    var buffer: [16]u8 = undefined;
    const source = response.FileSource{
        .io = std.testing.io,
        .file = file,
        .buffer = &buffer,
        .offset = 0,
        .length = 0,
    };
    const expected = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n" ++ closing_fields;
    var queue: [expected.len]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = undefined,
        .write_queue = queue[0 .. expected.len - 1],
        .write_batch_depth = 1,
        .draining = true,
    };
    var output = response.Response{ .target = .{ .tcp = &conn } };
    const result = output.stream_file("200 OK", alternating_headers, source);
    caller_owns = std.meta.isError(result);
    try std.testing.expectError(error.WouldBlock, result);
    try std.testing.expectEqual(0, conn.write_len);
    try std.testing.expect(!output.is_started());
    conn.write_queue = &queue;
    try output.stream_file("200 OK", alternating_headers, source);
    caller_owns = false;
    try std.testing.expectEqualStrings(expected, queue[0..conn.write_len]);
    try std.testing.expect(conn.close_when_drained);
}

test "http ownership: HEAD direct render counts a body larger than the ring" {
    var queue: [128]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = undefined,
        .write_queue = &queue,
        .write_batch_depth = 1,
    };
    conn.suppress_response_body = true;
    var body: []const u8 = @import("test_support").repeat_fixture("x", 512);
    const headers = "Content-Type: text/html\r\n";
    try response.write_http1_rendered(&conn, "200 OK", headers, @ptrCast(&body), RenderCapture.render);

    const expected = "HTTP/1.1 200 OK\r\nContent-Length: 512\r\n" ++ headers ++ "\r\n";
    try std.testing.expectEqual(expected.len, conn.write_len);
    try std.testing.expectEqualStrings(expected, queue[conn.write_head..][0..conn.write_len]);
}

const AsyncCapture = struct {
    owner: *response.AsyncResponseState,
    completions: usize = 0,
    wakes: usize = 0,
    observed_completing: bool = false,
    observed_settled: bool = false,

    fn fail(context: *anyopaque, _: []const u8, _: []const u8, _: []const u8) !void {
        const capture: *AsyncCapture = @ptrCast(@alignCast(context));
        capture.completions += 1;
        capture.observed_completing = capture.owner.state == .completing and capture.owner.target != null;
        return error.SimulatedTransportFailure;
    }

    fn wake(context: *anyopaque) void {
        const capture: *AsyncCapture = @ptrCast(@alignCast(context));
        capture.wakes += 1;
        capture.observed_settled = capture.owner.state == .completed and capture.owner.target == null;
    }

    fn on_resume(_: *anyopaque) void {}
};

test "http ownership: async callback failure consumes and wakes exactly once" {
    var owner = response.AsyncResponseState{};
    var capture = AsyncCapture{ .owner = &owner };
    const token = owner.arm(.{
        .context = &capture,
        .complete_fn = AsyncCapture.fail,
        .wake_fn = AsyncCapture.wake,
    });

    try std.testing.expectError(error.SimulatedTransportFailure, token.complete("200 OK", "body"));
    try std.testing.expect(capture.observed_completing);
    try std.testing.expect(capture.observed_settled);
    try std.testing.expectError(error.AsyncResponseAlreadyCompleted, token.complete("200 OK", "again"));
    try std.testing.expectEqual(@as(usize, 1), capture.completions);
    try std.testing.expectEqual(@as(usize, 1), capture.wakes);
}

test "http ownership: unavailable timers leave valid async tokens pending" {
    var owner = response.AsyncResponseState{};
    var capture = AsyncCapture{ .owner = &owner };
    const token = owner.arm(.{
        .context = &capture,
        .complete_fn = AsyncCapture.fail,
        .wake_fn = AsyncCapture.wake,
    });

    try std.testing.expectError(error.TimerUnavailable, token.sleep(1, &capture, AsyncCapture.on_resume));
    try std.testing.expectError(error.InvalidStatus, token.sleep_complete(1, "600 Invalid", "", ""));
    try std.testing.expectError(error.InvalidHeaders, token.sleep_complete(1, "200 OK", "Content-Length: 0\r\n", ""));
    try std.testing.expectError(error.BodyNotAllowed, token.sleep_complete(1, "204 No Content", "", "body"));
    try std.testing.expectError(error.TimerUnavailable, token.sleep_complete(1, "200 OK", "", "body"));
    try std.testing.expect(token.is_pending());
    try std.testing.expectEqual(@as(usize, 0), capture.completions);
    try std.testing.expectEqual(@as(usize, 0), capture.wakes);

    owner.cancel();
    try std.testing.expectError(error.AsyncResponseExpired, token.sleep(1, &capture, AsyncCapture.on_resume));
    try std.testing.expectError(error.AsyncResponseExpired, token.sleep_complete(1, "200 OK", "", "body"));
}

test "http ownership: public async aliases preserve token and state types" {
    try std.testing.expect(support.public_api.AsyncResponse == response.AsyncResponse);
    try std.testing.expect(support.public_api.AsyncResponseState == response.AsyncResponseState);
    try std.testing.expect(support.public_api.AsyncResponseStatus == response.AsyncState);
}

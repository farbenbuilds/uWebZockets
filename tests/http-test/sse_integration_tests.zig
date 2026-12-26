const std = @import("std");
const c = @import("c");
const support = @import("test_support");
const uz = support.public_api;
const tls_helpers = @import("../transport-test/tls_tests.zig");
const loopback = @import("../support/loopback.zig");

const App = uz.App(2);
const sse_record = "event: token\nid: 1\ndata: hello\n\n";
const health_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
const subscribe_request = "GET /subscribe HTTP/1.1\r\nHost: localhost\r\n\r\n";

/// Delivers worker-timed SSE data without any further subscriber writes.
const IdleProbe = struct {
    scheduler: *support.timer.Scheduler = undefined,
    node: support.timer_wheel.TimerNode = .{},
    session: uz.SseSession = undefined,
    sent: usize = 0,
    failure: ?anyerror = null,

    const delay_ms = 65;
    const idle_timeout_ms = 250;
    const events = 8;

    fn subscribe(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
        const probe: *IdleProbe = @ptrCast(@alignCast(context));
        const conn = response.target.http2.sse_connection orelse {
            probe.failure = error.MissingSseConnection;
            return;
        };
        probe.scheduler = conn.timer_scheduler orelse {
            probe.failure = error.MissingSseScheduler;
            return;
        };
        conn.idle_timeout_ms = idle_timeout_ms;
        conn.touch_activity();
        probe.session = response.begin_sse(request, .{}) catch |err| {
            probe.failure = err;
            return;
        };
        probe.scheduler.schedule_after(&probe.node, delay_ms, tick, probe);
    }

    fn tick(context: *anyopaque) void {
        const probe: *IdleProbe = @ptrCast(@alignCast(context));
        const result = probe.session.send_event(null, "tick", null) catch |err| {
            probe.failure = err;
            return;
        };
        if (result != .queued) {
            probe.failure = error.SseIdleEventNotQueued;
            return;
        }
        probe.sent += 1;
        if (probe.sent == events) return probe.session.close();
        probe.scheduler.schedule_after(&probe.node, delay_ms, tick, probe);
    }
};

/// Only the worker reads or writes this state until the test joins its thread.
const Worker = struct {
    app: *App,
    session: ?uz.SseSession = null,
    failure: ?anyerror = null,
    pipeline_completed: bool = false,
    generation_checks: usize = 0,
    feed: ?*uz.SseFeed = null,
    resyncs: usize = 0,
    inline_payload: []const u8 = "hello",
    subscriber_connection: ?*support.tcp.TcpConnection = null,
    pending_request_length: usize = 0,
    subscription_options: uz.SseOptions = .{},
    publication: ?support.sse.PublishResult = null,
    parked: ?uz.AsyncResponse = null,

    fn run(worker: *Worker) void {
        worker.app.run() catch |err| {
            worker.failure = err;
        };
    }

    fn subscribe(ctx: *anyopaque, req: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const previous = worker.session;
        worker.session = res.begin_sse(req, worker.subscription_options) catch |err| {
            worker.failure = err;
            return;
        };
        if (res.target == .tcp) worker.subscriber_connection = res.target.tcp;
        if (previous) |old_session| {
            const result = old_session.send_comment("invalid old generation");
            std.testing.expectError(error.SseClosed, result) catch |err| {
                worker.failure = err;
                return;
            };
            old_session.close();
            worker.generation_checks += 1;
        }
    }

    fn emit(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const session = worker.session orelse {
            worker.failure = error.MissingSubscription;
            return;
        };
        _ = session.send_event("token", "hello", "1") catch |err| {
            worker.failure = err;
            return;
        };
        res.end("200 OK", "ok") catch |err| {
            worker.failure = err;
        };
    }

    fn publish_overflow(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const feed = worker.subscription_options.feed orelse return res.end_best_effort("500 Internal Server Error", "missing feed");
        const data: [80]u8 = @splat('y');
        worker.publication = feed.publish(null, &data, "2") catch |err| {
            worker.failure = err;
            return;
        };
        res.end("200 OK", "ok") catch |err| {
            worker.failure = err;
        };
    }

    fn finish(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const session = worker.session orelse {
            worker.failure = error.MissingSubscription;
            return;
        };
        session.close();
        session.close();
        res.end("200 OK", "ok") catch |err| {
            worker.failure = err;
        };
    }

    fn inline_sse(ctx: *anyopaque, req: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const session = res.begin_sse(req, .{}) catch |err| {
            worker.failure = err;
            return;
        };
        _ = session.send_event("token", worker.inline_payload, "1") catch |err| {
            worker.failure = err;
            return;
        };
        session.close();
    }

    fn health(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        worker.pipeline_completed = true;
        res.end("200 OK", "ok") catch |err| {
            worker.failure = err;
        };
    }

    fn stale(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const active = if (worker.session) |session| session.is_active() else false;
        // The TCP slot can outlive the SSE handle until the close completes.
        const retired = !active and worker.app.pool.count_active() == 1;
        res.end("200 OK", if (retired) "1" else "0") catch |err| {
            worker.failure = err;
        };
    }

    fn buffered(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const session = worker.session orelse return res.end_best_effort("500 Internal Server Error", "missing session");
        const conn = worker.subscriber_connection orelse return res.end_best_effort("500 Internal Server Error", "missing connection");
        const pending = session.is_active() and conn.request_len >= worker.pending_request_length;
        res.end("200 OK", if (pending) "1" else "0") catch |err| {
            worker.failure = err;
        };
    }

    fn park(ctx: *anyopaque, _: *uz.Request, token: uz.AsyncResponse) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        worker.parked = token;
    }

    fn park_ready(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const conn = worker.subscriber_connection orelse return res.end_best_effort("500 Internal Server Error", "missing connection");
        const token = worker.parked orelse return res.end_best_effort("200 OK", "0");
        const ready = token.is_pending() and !conn.closing and
            (conn.request_len >= worker.pending_request_length or !conn.read_active);
        res.end_best_effort("200 OK", if (ready) "1" else "0");
    }

    fn complete_parked(ctx: *anyopaque, _: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const token = worker.parked orelse return res.end_best_effort("500 Internal Server Error", "missing parked response");
        token.complete("200 OK", "delayed") catch |err| {
            worker.failure = err;
            return;
        };
        res.end_best_effort("200 OK", "ok");
    }

    fn subscribe_feed(ctx: *anyopaque, req: *uz.Request, res: *uz.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        var probe = ResyncProbe{ .worker = worker, .response = res };
        worker.session = res.begin_sse(req, .{
            .feed = worker.feed,
            .on_resync = ResyncProbe.resync,
            .resync_context = &probe,
        }) catch |err| switch (err) {
            error.NeedsSnapshot => {
                res.end("409 Conflict", "snapshot") catch |send_err| {
                    worker.failure = send_err;
                };
                return;
            },
            else => {
                worker.failure = err;
                return;
            },
        };
    }
};

/// Captures the response state at the synchronous resynchronization hook.
const ResyncProbe = struct {
    worker: *Worker,
    response: *uz.Response,

    fn resync(ctx: ?*anyopaque, cursor: []const u8) !void {
        const probe: *ResyncProbe = @ptrCast(@alignCast(ctx.?));
        try std.testing.expect(!probe.response.is_started());
        try std.testing.expectEqualStrings("evicted", cursor);
        probe.worker.resyncs += 1;
        return error.NeedsSnapshot;
    }
};

fn configure(app: *App, worker: *Worker) !u16 {
    _ = try app.get_context("/subscribe", worker, Worker.subscribe);
    _ = try app.get_context("/emit", worker, Worker.emit);
    _ = try app.get_context("/finish", worker, Worker.finish);
    _ = try app.get_context("/health", worker, Worker.health);
    _ = try app.get_context("/inline", worker, Worker.inline_sse);
    try app.listen("127.0.0.1", 0);
    app.cluster_wakeup = try support.xev.Async.init();
    return support.tcp.listener_port(&app.listeners[0]);
}

fn connect(port: u16) !loopback.Handle {
    const client = try loopback.connect(port);
    errdefer loopback.close(client);
    try support.tcp.set_receive_timeout(client, 5000);
    return client;
}

fn write_plain(client: loopback.Handle, bytes: []const u8) !void {
    return tls_helpers.write_socket_request(std.testing.io, client, bytes);
}

fn read_plain_exact(client: loopback.Handle, output: []u8) !void {
    var offset: usize = 0;
    while (offset < output.len) {
        const count = try tls_helpers.read_pattern_socket(client, output[offset..]);
        if (count == 0) return error.TruncatedSseResponse;
        offset += count;
    }
}

fn expect_plain(client: loopback.Handle, expected: []const u8) !void {
    var output: [512]u8 = undefined;
    try read_plain_exact(client, output[0..expected.len]);
    try std.testing.expectEqualStrings(expected, output[0..expected.len]);
}

fn read_plain_head(client: loopback.Handle, output: []u8) ![]const u8 {
    for (1..output.len + 1) |end| {
        try read_plain_exact(client, output[end - 1 .. end]);
        if (std.mem.endsWith(u8, output[0..end], "\r\n\r\n")) return output[0..end];
    }
    return error.SseHeadTooLarge;
}

test "SSE loopback HTTP/1.1 flushes an event before close and then serves the pipeline" {
    const padding: [12_000]u8 = @splat('x');
    const subscribe = "GET /subscribe HTTP/1.1\r\nHost: localhost\r\nX-Test: " ++ padding ++ "\r\n\r\n";
    const pipelined = "GET /health HTTP/1.1\r\nHost: localhost\r\nX-Test: " ++ padding ++ "\r\n\r\n";
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var app = try App.init_configured(std.testing.io, allocator.allocator(), .{
        .max_connections = 2,
        .max_request_line_size = 256,
        .max_body_size = 1024,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    var worker = Worker{ .app = &app, .pending_request_length = pipelined.len };
    var lines: [40]uz.logging.Line = undefined;
    var log: uz.logging.Ring = undefined;
    try uz.logging.init(&log, &lines, .{});
    try app.set_access_log(&log);
    _ = try app.get_context("/buffered", &worker, Worker.buffered);
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const subscriber = try connect(port);
    defer loopback.close(subscriber);
    try write_plain(subscriber, subscribe);
    var storage: [512]u8 = undefined;
    const head = try read_plain_head(subscriber, &storage);
    try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(support.http_response.headers_have_token(head, "Content-Type", "text/event-stream"));
    try std.testing.expect(support.http_response.headers_have_token(head, "Cache-Control", "no-cache"));
    try std.testing.expect(support.http_response.headers_have_token(head, "Transfer-Encoding", "chunked"));

    const control = try connect(port);
    defer loopback.close(control);
    try write_plain(subscriber, pipelined);
    // Both requests fit individually. The control route synchronizes with
    // buffering of the second request while the SSE response is still open.
    try wait_control_state(control, "/buffered");
    try write_plain(control, "GET /emit HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try expect_plain(control, health_response);
    try expect_plain(subscriber, std.fmt.comptimePrint("{x}\r\n{s}\r\n", .{ sse_record.len, sse_record }));

    try write_plain(control, "GET /finish HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try expect_plain(control, health_response);
    try expect_plain(subscriber, "0\r\n\r\n" ++ health_response);

    try write_plain(subscriber, "GET /inline HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const inline_head = try read_plain_head(subscriber, &storage);
    try std.testing.expect(support.http_response.headers_have_token(inline_head, "Content-Type", "text/event-stream"));
    try expect_plain(subscriber, std.fmt.comptimePrint("{x}\r\n{s}\r\n", .{ sse_record.len, sse_record }));
    try expect_plain(subscriber, "0\r\n\r\n" ++ health_response);
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    try std.testing.expect(worker.pipeline_completed);
    var record: uz.logging.Line = undefined;
    var completed: usize = 0;
    while (uz.logging.read(&log, &record)) |line| {
        if (std.mem.find(u8, line, "\"path\":\"/subscribe\"") == null) continue;
        completed += 1;
        const fields = std.fmt.comptimePrint("\"status\":200,\"bytes_sent\":{d},", .{sse_record.len});
        try std.testing.expect(std.mem.find(u8, line, fields) != null);
    }
    try std.testing.expectEqual(1, completed);
    try std.testing.expectEqual(0, uz.logging.dropped(&log));
    try std.testing.expectEqual(0, app.sse_pool.active_count());
    try std.testing.expectEqual(1, allocator.allocations);
    try std.testing.expect(!allocator.has_induced_failure);
}

test "SSE loopback HTTP/1.1 retains a request arriving while the first pipelined response is deferred" {
    const deferred = "GET /deferred HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const trailing = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n";
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    var worker = Worker{ .app = &app, .pending_request_length = deferred.len + trailing.len };
    _ = try app.get_async_context("/deferred", &worker, Worker.park);
    _ = try app.get_context("/park-ready", &worker, Worker.park_ready);
    _ = try app.get_context("/complete-parked", &worker, Worker.complete_parked);
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const subscriber = try connect(port);
    defer loopback.close(subscriber);
    try write_plain(subscriber, subscribe_request ++ deferred);
    var output: [512]u8 = undefined;
    const head = try read_plain_head(subscriber, &output);
    try std.testing.expect(support.http_response.headers_have_token(head, "Content-Type", "text/event-stream"));

    const control = try connect(port);
    defer loopback.close(control);
    try write_plain(control, "GET /finish HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try expect_plain(control, health_response);
    try expect_plain(subscriber, "0\r\n\r\n");
    try write_plain(subscriber, trailing);
    try wait_control_state(control, "/park-ready");
    try write_plain(control, "GET /complete-parked HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try expect_plain(control, health_response);
    try expect_plain(subscriber, "HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\ndelayed" ++ health_response);
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    try std.testing.expect(worker.pipeline_completed);
}

test "SSE loopback idle HTTP/1.1 disconnects recycle the only slot and invalidate old handles" {
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    var worker = Worker{ .app = &app };
    _ = try app.get_context("/stale", &worker, Worker.stale);
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const control = try connect(port);
    defer loopback.close(control);
    for (0..8) |_| {
        try disconnect_idle_subscriber(port);
        try wait_control_state(control, "/stale");
    }
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    try std.testing.expectEqual(7, worker.generation_checks);
    try std.testing.expectEqual(0, app.sse_pool.active_count());
}

fn disconnect_idle_subscriber(port: u16) !void {
    const subscriber = try connect(port);
    defer loopback.close(subscriber);
    try write_plain(subscriber, subscribe_request);
    var storage: [512]u8 = undefined;
    const head = try read_plain_head(subscriber, &storage);
    try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200 OK\r\n"));
}

fn wait_control_state(control: loopback.Handle, path: []const u8) !void {
    var request: [96]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&request, "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{path});
    for (0..32) |_| {
        try write_plain(control, bytes);
        try expect_plain(control, "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n");
        var state: [1]u8 = undefined;
        try read_plain_exact(control, &state);
        if (state[0] == '1') return;
    }
    return error.SseControlStateNotReached;
}

test "SSE loopback resynchronizes evicted HTTP cursors before headers and replays retained events" {
    var feed = try uz.SseFeed.init(std.testing.allocator, 3, 256);
    defer feed.deinit(std.testing.allocator);
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    _ = try feed.publish(null, "old", "evicted");
    _ = try feed.publish(null, "matched", "opaque");
    _ = try feed.publish(null, "replayed", "next");
    _ = try feed.publish(null, "latest", "last");
    var worker = Worker{ .app = &app, .feed = &feed };
    _ = try app.get_context("/feed", &worker, Worker.subscribe_feed);
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const client = try connect(port);
    defer loopback.close(client);
    try write_plain(client, "GET /feed HTTP/1.1\r\nHost: localhost\r\nLast-Event-ID: evicted\r\n\r\n");
    try expect_plain(client, "HTTP/1.1 409 Conflict\r\nContent-Length: 8\r\n\r\nsnapshot");
    try write_plain(client, "GET /feed HTTP/1.1\r\nHost: localhost\r\nLast-Event-ID: opaque\r\n\r\n");
    var storage: [512]u8 = undefined;
    const head = try read_plain_head(client, &storage);
    try std.testing.expect(support.http_response.headers_have_token(head, "Content-Type", "text/event-stream"));
    const first = "id: next\ndata: replayed\n\n";
    const second = "id: last\ndata: latest\n\n";
    try expect_plain(client, std.fmt.comptimePrint("{x}\r\n{s}\r\n{x}\r\n{s}\r\n", .{ first.len, first, second.len, second }));
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    try std.testing.expectEqual(1, worker.resyncs);
    try std.testing.expectEqual(0, app.sse_pool.active_count());
}

/// One loopback H2 connection, with optional TLS memory BIO ownership.
const H2Client = struct {
    stream: loopback.Handle,
    tls: ?ClientTls = null,

    fn init(port: u16, encrypted: bool) !H2Client {
        const stream = try connect(port);
        errdefer loopback.close(stream);
        return .{ .stream = stream, .tls = if (encrypted) try ClientTls.init(stream) else null };
    }

    fn deinit(client: H2Client) void {
        if (client.tls) |tls| {
            c.SSL_free(tls.ssl);
            _ = c.BIO_free(tls.bio);
            c.SSL_CTX_free(tls.context);
        }
        loopback.close(client.stream);
    }

    fn write(client: H2Client, bytes: []const u8) !void {
        const tls = client.tls orelse return write_plain(client.stream, bytes);
        return tls_helpers.ssl_write_all(std.testing.io, client.stream, tls.ssl, tls.bio, bytes);
    }

    fn read_exact(client: H2Client, output: []u8) !void {
        const tls = client.tls orelse return read_plain_exact(client.stream, output);
        const handle = client.stream;
        var offset: usize = 0;
        for (0..128) |_| {
            if (offset == output.len) return;
            const count = c.SSL_read(tls.ssl, output[offset..].ptr, @intCast(output.len - offset));
            if (count > 0) {
                offset += @intCast(count);
                continue;
            }
            const ssl_error = c.SSL_get_error(tls.ssl, count);
            if (ssl_error != c.SSL_ERROR_WANT_READ and ssl_error != c.SSL_ERROR_WANT_WRITE) return error.SseTlsReadFailed;
            try tls_helpers.flush_cluster_bio(std.testing.io, handle, tls.bio);
            if (ssl_error == c.SSL_ERROR_WANT_WRITE) continue;
            var input: [8192]u8 = undefined;
            const received = try tls_helpers.read_pattern_socket(handle, &input);
            if (received == 0) return error.TruncatedSseResponse;
            if (c.BIO_write(tls.bio, &input, @intCast(received)) != received) return error.SseTlsBioFull;
        }
        return error.SseTlsRetryLimit;
    }

    fn write_frame(client: H2Client, kind: uz.http2.FrameType, flags: u8, id: u32, payload: []const u8) !void {
        var bytes: [256]u8 = undefined;
        if (payload.len > bytes.len - 9) return error.SseTestFrameTooLarge;
        try (uz.http2.FrameHeader{ .payload_length = @intCast(payload.len), .frame_type = @backingInt(kind), .flags = flags, .stream_id = id }).encode(bytes[0..9]);
        @memcpy(bytes[9..][0..payload.len], payload);
        try client.write(bytes[0 .. 9 + payload.len]);
    }

    fn get(client: H2Client, id: u32, path: []const u8) !void {
        var block: [64]u8 = undefined;
        if (path.len > block.len - 4) return error.SseTestPathTooLarge;
        block[0] = 0x82;
        block[1] = if (client.tls != null) 0x87 else 0x86;
        block[2] = 0x04;
        block[3] = @intCast(path.len);
        @memcpy(block[4..][0..path.len], path);
        try client.write_frame(.headers, 0x5, id, block[0 .. 4 + path.len]);
    }

    fn read_frame(client: H2Client, body: []u8) !uz.http2.FrameHeader {
        var encoded: [9]u8 = undefined;
        try client.read_exact(&encoded);
        const header = try uz.http2.FrameHeader.parse(&encoded);
        if (header.payload_length > body.len) return error.SseTestFrameTooLarge;
        try client.read_exact(body[0..header.payload_length]);
        return header;
    }
};

/// The SSL owns its peer BIO. Keep a separate reference to the network BIO.
const ClientTls = struct {
    context: *c.SSL_CTX,
    ssl: *c.SSL,
    bio: *c.BIO,

    fn init(stream: loopback.Handle) !ClientTls {
        const context = try tls_helpers.create_socket_client_context();
        errdefer c.SSL_CTX_free(context);
        const ssl = c.SSL_new(context) orelse return error.SseClientSslFailed;
        errdefer c.SSL_free(ssl);
        const bio = try tls_helpers.attach_client_bio(ssl);
        errdefer _ = c.BIO_free(bio);
        c.SSL_set_connect_state(ssl);
        if (c.SSL_set_alpn_protos(ssl, "\x02h2", 3) != 0) return error.SseClientAlpnFailed;
        try tls_helpers.drive_client_handshake(std.testing.io, stream, ssl, bio);
        try std.testing.expectEqual(support.tls.ApplicationProtocol.http2, support.tls.negotiated_protocol(ssl));
        return .{ .context = context, .ssl = ssl, .bio = bio };
    }
};

fn expect_h2_sse_head(client: H2Client, stream_id: u32) !void {
    var bytes: [128]u8 = undefined;
    var table = try uz.http2_hpack.DynamicTable.init(&.{}, &.{}, 0);
    var decoder = uz.http2_hpack.Decoder.init(&table, 512);
    for (0..8) |_| {
        const head = try client.read_frame(&bytes);
        if (head.stream_id == 0) continue;
        try std.testing.expectEqual(stream_id, head.stream_id);
        try std.testing.expectEqual(@backingInt(uz.http2.FrameType.headers), head.frame_type);
        try std.testing.expectEqual(0x4, head.flags);
        var fields: [8]uz.http2_hpack.Header = undefined;
        var field_bytes: [256]u8 = undefined;
        const decoded = try decoder.decode_fields(bytes[0..head.payload_length], &fields, &field_bytes);
        try expect_h2_field(decoded, ":status", "200");
        try expect_h2_field(decoded, "content-type", "text/event-stream");
        try expect_h2_field(decoded, "cache-control", "no-cache");
        for (decoded) |field| {
            try std.testing.expect(!std.mem.eql(u8, field.name, "connection"));
            try std.testing.expect(!std.mem.eql(u8, field.name, "transfer-encoding"));
            try std.testing.expect(!std.mem.eql(u8, field.name, "content-length"));
        }
        return;
    }
    return error.MissingH2SseHeaders;
}

fn expect_h2_field(fields: []const uz.http2_hpack.Header, name: []const u8, expected: []const u8) !void {
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return std.testing.expectEqualStrings(expected, field.value);
    }
    return error.MissingH2SseHeader;
}

fn expect_h2_sse_prefix(client: H2Client) !void {
    var prefix: [8]u8 = undefined;
    var received: usize = 0;
    var control_done = false;
    for (0..16) |_| {
        var bytes: [128]u8 = undefined;
        const head = try client.read_frame(&bytes);
        if (head.stream_id == 3 and head.flags & 1 != 0) control_done = true;
        if (head.stream_id == 1) {
            try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), head.frame_type);
            try std.testing.expectEqual(0, head.flags & 1);
            try std.testing.expect(received + head.payload_length <= prefix.len);
            @memcpy(prefix[received..][0..head.payload_length], bytes[0..head.payload_length]);
            received += head.payload_length;
        }
        if (control_done and received == prefix.len) return std.testing.expectEqualStrings(sse_record[0..prefix.len], &prefix);
    }
    return error.MissingH2SsePrefix;
}

fn expect_h2_sse_end(client: H2Client, control_id: u32) !void {
    const expected = sse_record[8..];
    var suffix: [expected.len]u8 = undefined;
    var received: usize = 0;
    var control_done = false;
    var sse_done = false;
    for (0..16) |_| {
        var bytes: [128]u8 = undefined;
        const head = try client.read_frame(&bytes);
        if (head.stream_id == control_id and head.flags & 1 != 0) control_done = true;
        if (head.stream_id == 1) {
            try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), head.frame_type);
            try std.testing.expect(!sse_done);
            try std.testing.expect(received + head.payload_length <= suffix.len);
            @memcpy(suffix[received..][0..head.payload_length], bytes[0..head.payload_length]);
            received += head.payload_length;
            sse_done = head.flags & 1 != 0;
        }
        if (control_done and sse_done) {
            try std.testing.expectEqual(expected.len, received);
            return std.testing.expectEqualStrings(expected, &suffix);
        }
    }
    return error.MissingH2SseEnd;
}

fn expect_h2_inline_close(client: H2Client) !void {
    try client.write_frame(.settings, 0, 0, "\x00\x04\x00\x00\x00\x40");
    try client.get(23, "/inline");
    try expect_h2_sse_head(client, 23);
    try client.get(25, "/health");
    var saw_event = false;
    var terminators: usize = 0;
    for (0..12) |_| {
        var bytes: [128]u8 = undefined;
        const head = try client.read_frame(&bytes);
        if (head.stream_id == 23) {
            try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), head.frame_type);
            if (head.payload_length != 0) {
                try std.testing.expect(!saw_event);
                try std.testing.expectEqualStrings(sse_record, bytes[0..head.payload_length]);
                saw_event = true;
            }
            if (head.flags & 1 != 0) terminators += 1;
        }
        if (head.stream_id != 25 or head.flags & 1 == 0) continue;
        try std.testing.expect(saw_event);
        return std.testing.expectEqual(1, terminators);
    }
    return error.MissingInlineSseEnd;
}

test "SSE loopback cleartext HTTP/2 resumes a partial event and gracefully ends" {
    try expect_socket_h2(false);
}

test "SSE loopback TLS negotiates HTTP/2 and resumes a partial event" {
    try expect_socket_h2(true);
}

test "SSE loopback TLS HTTP/2 direct events renew the idle deadline" {
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    app.tls_ctx = try support.tls.TlsContext.init_ephemeral(.{});
    var worker = Worker{ .app = &app };
    var probe: IdleProbe = .{};
    _ = try app.get_context("/timed", &probe, IdleProbe.subscribe);
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const client = try H2Client.init(port, true);
    defer client.deinit();
    try client.write(uz.http2.client_preface);
    try client.write_frame(.settings, 0, 0, "");
    try client.get(1, "/timed");
    try expect_h2_sse_head(client, 1);
    try expect_timed_h2_events(client);
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    if (probe.failure) |err| return err;
    try std.testing.expectEqual(IdleProbe.events, probe.sent);
}

fn expect_timed_h2_events(client: H2Client) !void {
    var count: usize = 0;
    for (0..IdleProbe.events + 4) |_| {
        var bytes: [64]u8 = undefined;
        const head = try client.read_frame(&bytes);
        if (head.stream_id == 0) continue;
        try std.testing.expectEqual(1, head.stream_id);
        try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), head.frame_type);
        if (head.payload_length != 0) {
            try std.testing.expectEqualStrings("data: tick\n\n", bytes[0..head.payload_length]);
            count += 1;
        }
        if (head.flags & 1 != 0) return std.testing.expectEqual(IdleProbe.events, count);
    }
    return error.MissingTimedSseEnd;
}

test "SSE loopback HTTP/2 overflow resets the slow stream and preserves sibling replies" {
    try expect_h2_overflow(.disconnect);
}

test "SSE loopback HTTP/2 overflow drops the newest record and completes the partial event" {
    try expect_h2_overflow(.drop_newest);
}

fn expect_h2_overflow(policy: support.sse.Overflow) !void {
    var feed = try uz.SseFeed.init(std.testing.allocator, 4, 512);
    defer feed.deinit(std.testing.allocator);
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    var options = uz.SseOptions{ .feed = &feed, .max_pending_bytes = 96 };
    if (policy == .drop_newest) options.overflow = .drop_newest;
    var worker = Worker{ .app = &app, .subscription_options = options };
    _ = try app.get_context("/overflow", &worker, Worker.publish_overflow);
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const client = try H2Client.init(port, false);
    defer client.deinit();
    try client.write(uz.http2.client_preface);
    try client.write_frame(.settings, 0, 0, "\x00\x04\x00\x00\x00\x08");
    try client.get(1, "/subscribe");
    try expect_h2_sse_head(client, 1);
    try client.get(3, "/emit");
    try expect_h2_sse_prefix(client);

    // The next whole record fits on its own. The first record's unsent
    // suffix uses enough of the pending budget to force overflow.
    try client.get(5, "/overflow");
    const disconnected = policy == .disconnect;
    try expect_h2_overflow_reply(client, 5, disconnected);
    if (disconnected) {
        try client.get(7, "/health");
        try expect_h2_overflow_reply(client, 7, false);
    } else {
        try client.get(7, "/finish");
        try client.write_frame(.window_update, 0, 1, "\x00\x00\x00\x40");
        try expect_h2_sse_end(client, 7);
    }
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    const publication = worker.publication orelse return error.MissingSsePublication;
    try std.testing.expectEqual(0, publication.queued);
    try std.testing.expectEqual(@intFromBool(!disconnected), publication.dropped);
    try std.testing.expectEqual(@intFromBool(disconnected), publication.disconnected);
    try std.testing.expectEqual(0, app.sse_pool.active_count());
}

fn expect_h2_overflow_reply(client: H2Client, control_id: u32, reset_expected: bool) !void {
    var reset_received = false;
    var control_done = false;
    for (0..12) |_| {
        var bytes: [128]u8 = undefined;
        const head = try client.read_frame(&bytes);
        if (head.stream_id == 1) {
            try std.testing.expect(reset_expected and !reset_received);
            try std.testing.expectEqual(@backingInt(uz.http2.FrameType.rst_stream), head.frame_type);
            try std.testing.expectEqual(4, head.payload_length);
            reset_received = true;
        }
        if (head.stream_id == control_id and head.flags & 1 != 0) {
            try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), head.frame_type);
            try std.testing.expectEqualStrings("ok", bytes[0..head.payload_length]);
            control_done = true;
        }
        if (control_done and (!reset_expected or reset_received)) return;
    }
    return error.MissingSseOverflowResponse;
}

test "SSE loopback HTTP/2 resumes when the connection window regains credit" {
    const data: [66_000]u8 = @splat('z');
    const expected = "event: token\nid: 1\ndata: " ++ data ++ "\n\n";
    const credit = uz.http2.default_window_size;
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 128 * 1024,
    });
    defer app.deinit();
    var worker = Worker{ .app = &app, .inline_payload = &data };
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const client = try H2Client.init(port, false);
    defer client.deinit();
    try client.write(uz.http2.client_preface);
    // The stream begins with 131072 bytes, so only connection credit runs out.
    try client.write_frame(.settings, 0, 0, "\x00\x04\x00\x02\x00\x00");
    try client.get(1, "/inline");
    try expect_h2_sse_head(client, 1);
    try expect_h2_credit_segment(client, expected[0..credit], false);
    try client.write_frame(.ping, 0, 0, "blocked!");
    var bytes: [16]u8 = undefined;
    const ping = try client.read_frame(&bytes);
    try std.testing.expectEqual(@backingInt(uz.http2.FrameType.ping), ping.frame_type);
    try std.testing.expectEqual(1, ping.flags);
    try std.testing.expectEqualStrings("blocked!", bytes[0..ping.payload_length]);
    try client.write_frame(.window_update, 0, 0, "\x00\x00\x10\x00");
    try expect_h2_credit_segment(client, expected[credit..], true);
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
}

fn expect_h2_credit_segment(client: H2Client, expected: []const u8, end_stream: bool) !void {
    var bytes: [uz.http2.default_max_frame_size]u8 = undefined;
    var offset: usize = 0;
    for (0..16) |_| {
        const frame = try client.read_frame(&bytes);
        if (frame.stream_id == 0) continue;
        try std.testing.expectEqual(1, frame.stream_id);
        try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), frame.frame_type);
        try std.testing.expect(frame.payload_length <= expected.len - offset);
        try std.testing.expectEqualStrings(expected[offset..][0..frame.payload_length], bytes[0..frame.payload_length]);
        offset += frame.payload_length;
        if (frame.flags & 1 != 0) {
            try std.testing.expect(end_stream);
            return std.testing.expectEqual(expected.len, offset);
        }
        if (!end_stream and offset == expected.len) return;
    }
    return error.IncompleteH2ConnectionCreditSegment;
}

fn expect_socket_h2(encrypted: bool) !void {
    var app = try App.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 2,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    if (encrypted) app.tls_ctx = try support.tls.TlsContext.init_ephemeral(.{});
    var worker = Worker{ .app = &app };
    const port = try configure(&app, &worker);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };

    const client = try H2Client.init(port, encrypted);
    defer client.deinit();
    try client.write(uz.http2.client_preface);
    // SETTINGS_INITIAL_WINDOW_SIZE leaves a partial event pending on stream 1.
    try client.write_frame(.settings, 0, 0, "\x00\x04\x00\x00\x00\x08");
    try client.get(1, "/subscribe");
    try expect_h2_sse_head(client, 1);
    try client.get(3, "/emit");
    try expect_h2_sse_prefix(client);
    try client.get(5, "/finish");
    try client.write_frame(.window_update, 0, 1, "\x00\x00\x00\x40");
    try expect_h2_sse_end(client, 5);
    for (0..8) |index| {
        const id: u32 = 7 + 2 * @as(u32, @intCast(index));
        try client.get(id, "/subscribe");
        try expect_h2_sse_head(client, id);
        try client.write_frame(.rst_stream, 0, id, "\x00\x00\x00\x08");
    }
    try expect_h2_inline_close(client);
    app.request_shutdown();
    thread.join();
    joined = true;
    if (worker.failure) |err| return err;
    try std.testing.expectEqual(8, worker.generation_checks);
    try std.testing.expectEqual(0, app.sse_pool.active_count());
}

const std = @import("std");
const support = @import("test_support");
const api = support.public_api;
const mcp = api.mcp;
const loopback = @import("../support/loopback.zig");
const socket = @import("../transport-test/tls_tests.zig");
const expect = std.testing.expect;
const strings = std.testing.expectEqualStrings;
const App = api.App(3);
const SessionId = [mcp.sessions.id_length]u8;
const pending_bytes = 1024;
const large_body: [2 * pending_bytes]u8 = @splat('x');

/// Keep a worker-side borrow until both sessions have entered the route.
const Echo = struct {
    token: api.AsyncResponse,
    request: *api.Request,
    context: *const mcp.McpContext,
    value: []const u8,
};

/// Only the event loop touches these fields until the test joins the worker.
const Worker = struct {
    app: *App,
    server: mcp.Server = .{ .config = .{ .auth = .{ .unauthenticated_loopback_development = true } } },
    first: ?Echo = null,
    failure: ?anyerror = null,
    dropped: bool = false,
    cause: ?mcp.Failure = null,

    fn audit(ctx: ?*anyopaque, entry: mcp.Audit) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx.?));
        worker.dropped = entry.status == .dropped;
        worker.cause = entry.failure;
    }

    fn complete_closed(worker: *Worker, token: api.AsyncResponse, failed: bool) !void {
        worker.first = null;
        worker.dropped = false;
        // Finish before the timer wheel can observe the retired SSE handle.
        worker.app.sse_pool.drain();
        try token.complete(if (failed) "500 Internal Server Error" else "200 OK", "ok");
        try expect(worker.dropped);
        const expected: ?mcp.Failure = if (failed) error.HandlerStatus else null;
        try std.testing.expectEqual(expected, worker.cause);
    }

    fn run(worker: *Worker) void {
        worker.app.run() catch |err| {
            worker.failure = err;
        };
    }

    fn echo(ctx: *anyopaque, req: *api.Request, token: api.AsyncResponse) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const current = Echo{
            .token = token,
            .request = req,
            .context = req.mcp.?,
            .value = req.get_param("id").?,
        };
        const first = worker.first orelse {
            worker.first = current;
            return;
        };
        worker.first = null;
        complete_pair(first, current) catch |err| {
            worker.failure = err;
            for ([_]api.AsyncResponse{ first.token, token }) |pending| {
                if (pending.is_pending()) pending.complete("500 Internal Server Error", "") catch |failure| {
                    worker.failure = failure;
                };
            }
        };
    }

    fn complete_pair(first: Echo, second: Echo) !void {
        try expect(first.token.is_pending());
        // Detect reuse before reading any data through the retained views.
        if (first.request == second.request) return error.SharedDeferredRequest;
        if (first.context == second.context) return error.SharedDeferredContext;
        if (first.value.ptr == second.value.ptr) return error.SharedDeferredParameter;
        try strings("alpha", first.request.get_param("id").?);
        try strings("{\"id\":\"alpha\"}", first.request.body);
        try strings("14", first.request.get_header("Content-Length").?);
        try strings("11", first.context.request_id);
        try strings("12", second.context.request_id);
        for ([_]Echo{ first, second }) |call| {
            try call.token.sleep_complete(1, "200 OK", "", call.value);
        }
    }

    fn large(ctx: *anyopaque, _: *api.Request, token: api.AsyncResponse) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        token.sleep_complete(1, "200 OK", "", &large_body) catch |err| {
            worker.failure = err;
        };
    }

    fn resume_echo(ctx: *anyopaque) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const first = worker.first.?;
        worker.first = null;
        first.token.complete("200 OK", first.value) catch |err| {
            worker.failure = err;
        };
    }

    fn park(ctx: *anyopaque, req: *api.Request, res: *api.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        const first = worker.first orelse return res.end_best_effort("409 Conflict", "");
        const mode = req.get_param("mode").?;
        const failed = std.mem.eql(u8, mode, "failed");
        if (failed or std.mem.eql(u8, mode, "close")) {
            worker.complete_closed(first.token, failed) catch |err| {
                worker.failure = err;
            };
            return res.end_best_effort("200 OK", "");
        }
        if (std.mem.eql(u8, mode, "complete")) {
            worker.first = null;
            first.token.sleep_complete(1, "200 OK", "", first.value) catch |err| {
                worker.failure = err;
            };
        } else {
            first.token.sleep(1, worker, resume_echo) catch |err| {
                worker.failure = err;
            };
        }
        const alarm = &worker.server.alarm;
        const call = &worker.server.channels[0].pending;
        if (alarm.state == .idle or alarm.deadline_ms > call.wake_ms) worker.failure = error.LateAlarm;
        res.end_best_effort("200 OK", "");
    }

    fn notify(ctx: *anyopaque, _: *api.Request, res: *api.Response) void {
        const worker: *Worker = @ptrCast(@alignCast(ctx));
        worker.server.notify_tools_changed();
        res.end("200 OK", "") catch |err| {
            worker.failure = err;
        };
    }
};

fn exercise(comptime scenario: fn (u16) anyerror!void, comptime queue_bytes: usize) !void {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    var app = try App.init_configured(std.testing.io, allocator.allocator(), .{
        .max_connections = 3,
        .max_sse_sessions = 2,
        .sse_pending_bytes = queue_bytes,
    });
    defer app.deinit();
    var worker = Worker{ .app = &app };
    worker.server.config.context = &worker;
    worker.server.config.audit = Worker.audit;
    _ = try app.get_async_context("/echo/:id", &worker, Worker.echo);
    _ = try app.describe(.get, "/echo/:id", &.{
        .operation_id = "echo",
        .input_schema = .{ .object = &.{.{
            .name = "id",
            .schema = .{ .string = .{ .max_length = 5 } },
        }} },
        .mcp = .{},
    });
    _ = try app.get_async_context("/large", &worker, Worker.large);
    _ = try app.describe(.get, "/large", &.{ .mcp = .{} });
    _ = try app.get_context("/notify", &worker, Worker.notify);
    _ = try app.get_context("/park/:mode", &worker, Worker.park);
    _ = try app.mcp(&worker.server);
    try app.listen("127.0.0.1", 0);
    app.cluster_wakeup = try support.xev.Async.init();
    const port = try support.tcp.listener_port(&app.listeners[0]);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    const result = scenario(port);
    app.request_shutdown();
    thread.join();
    if (worker.failure) |err| return err;
    try result;
    try std.testing.expectEqual(0, app.sse_pool.active_count());
    try std.testing.expectEqual(1, allocator.allocations);
    try expect(!allocator.has_induced_failure);
}

fn connect(port: u16) !loopback.Handle {
    const client = try loopback.connect(port);
    errdefer loopback.close(client);
    try support.tcp.set_receive_timeout(client, 5000);
    return client;
}

fn send(client: loopback.Handle, sid: ?*const SessionId, body: ?[]const u8) !void {
    var fields: [128]u8 = undefined;
    const session = if (sid) |id|
        try std.fmt.bufPrint(&fields, "Mcp-Session-Id: {s}\r\nMCP-Protocol-Version: 2025-11-25\r\n", .{id})
    else
        "";
    var request: [1024]u8 = undefined;
    const data = body orelse "";
    const bytes = try std.fmt.bufPrint(&request, "{s} /mcp HTTP/1.1\r\nHost: localhost\r\n{s}" ++
        "Accept: application/json, text/event-stream\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}", .{ if (body == null) "GET" else "POST", session, data.len, data });
    try socket.write_socket_request(std.testing.io, client, bytes);
}

fn read_exact(client: loopback.Handle, output: []u8) !void {
    var offset: usize = 0;
    while (offset < output.len) {
        const count = try socket.read_pattern_socket(client, output[offset..]);
        if (count == 0) return error.TruncatedResponse;
        offset += count;
    }
}

fn read_until(client: loopback.Handle, output: []u8, end: []const u8) ![]const u8 {
    for (1..output.len + 1) |n| {
        try read_exact(client, output[n - 1 .. n]);
        if (std.mem.endsWith(u8, output[0..n], end)) return output[0 .. n - end.len];
    }
    return error.ResponseTooLarge;
}

fn field(head: []const u8, prefix: []const u8) ![]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, prefix)) return line[prefix.len..];
    }
    return error.MissingHeader;
}

fn receive(client: loopback.Handle, comptime status: []const u8, storage: []u8) ![]const u8 {
    const head = try read_until(client, storage, "\r\n\r\n");
    try expect(std.mem.startsWith(u8, head, "HTTP/1.1 " ++ status ++ "\r\n"));
    if (support.http_response.headers_have_token(head, "Transfer-Encoding", "chunked")) {
        try expect(support.http_response.headers_have_token(head, "Content-Type", "text/event-stream"));
        return head;
    }
    var body: [512]u8 = undefined;
    _ = try read_body(client, head, &body);
    return head;
}

fn read_body(client: loopback.Handle, head: []const u8, body: []u8) ![]const u8 {
    const len = try std.fmt.parseInt(usize, try field(head, "Content-Length: "), 10);
    if (len > body.len) return error.ResponseTooLarge;
    try read_exact(client, body[0..len]);
    return body[0..len];
}

fn initialize(client: loopback.Handle, events: bool) !SessionId {
    try send(client, null,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}}
    );
    var storage: [512]u8 = undefined;
    const head = try read_until(client, &storage, "\r\n\r\n");
    try expect(std.mem.startsWith(u8, head, "HTTP/1.1 200 OK\r\n"));
    var body: [512]u8 = undefined;
    const result = try read_body(client, head, &body);
    const capability = if (events) "\"listChanged\":true" else "\"listChanged\":false";
    try expect(std.mem.indexOf(u8, result, capability) != null);
    const id = try field(head, "Mcp-Session-Id: ");
    try std.testing.expectEqual(mcp.sessions.id_length, id.len);
    const session = id[0..mcp.sessions.id_length].*;
    try send(client, &session,
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    );
    _ = try receive(client, "202 Accepted", &storage);
    return session;
}

fn expect_event(client: loopback.Handle, data: []const u8, terminal: bool) !void {
    var line: [16]u8 = undefined;
    const len = try std.fmt.parseInt(usize, try read_until(client, &line, "\r\n"), 16);
    if (len == 0) return error.MissingSseEvent;
    var record: [pending_bytes + 2]u8 = undefined;
    if (len > pending_bytes) return error.RecordTooLarge;
    try read_exact(client, record[0 .. len + 2]);
    try strings(data, record[0..len]);
    try strings("\r\n", record[len..][0..2]);
    if (!terminal) return;
    try read_exact(client, line[0..5]);
    try strings("0\r\n\r\n", line[0..5]);
}

fn echo_pair(port: u16) !void {
    const a = try connect(port);
    defer loopback.close(a);
    const b = try connect(port);
    defer loopback.close(b);
    const first = try initialize(a, true);
    const second = try initialize(b, true);
    var storage: [512]u8 = undefined;
    try send(a, &first,
        \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"echo","arguments":{"id":"alpha"}}}
    );
    _ = try receive(a, "200 OK", &storage);
    try send(b, &second,
        \\{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"echo","arguments":{"id":"bravo"}}}
    );
    _ = try receive(b, "200 OK", &storage);
    try expect_event(a, "data: " ++
        \\{"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"alpha"}],"structuredContent":{"text":"alpha"}},"id":11}
    ++ "\n\n", true);
    try expect_event(b, "data: " ++
        \\{"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"bravo"}],"structuredContent":{"text":"bravo"}},"id":12}
    ++ "\n\n", true);
}

fn overflow(port: u16) !void {
    const client = try connect(port);
    defer loopback.close(client);
    const sid = try initialize(client, true);
    try send(client, &sid,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"large"}}
    );
    var storage: [512]u8 = undefined;
    _ = try receive(client, "200 OK", &storage);
    try expect_event(client, "data: " ++
        \\{"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"Internal error"}],"structuredContent":{"error":"Internal error"},"isError":true},"id":2}
    ++ "\n\n", true);
}

fn parked_echo(client: loopback.Handle, sid: *const SessionId, control: loopback.Handle, comptime mode: []const u8) !void {
    var storage: [512]u8 = undefined;
    try send(client, sid,
        \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"echo","arguments":{"id":"alpha"}}}
    );
    _ = try receive(client, "200 OK", &storage);
    try socket.write_socket_request(std.testing.io, control, "GET /park/" ++ mode ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    _ = try receive(control, "200 OK", &storage);
}

fn park_from_http(port: u16) !void {
    const client = try connect(port);
    defer loopback.close(client);
    const sid = try initialize(client, true);
    const control = try connect(port);
    defer loopback.close(control);
    inline for (.{ "resume", "complete" }) |mode| {
        try parked_echo(client, &sid, control, mode);
        try expect_event(client, "data: " ++
            \\{"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"alpha"}],"structuredContent":{"text":"alpha"}},"id":11}
        ++ "\n\n", true);
    }
}

fn closed_from_http(port: u16) !void {
    const client = try connect(port);
    defer loopback.close(client);
    const sid = try initialize(client, true);
    const control = try connect(port);
    defer loopback.close(control);
    var storage: [5]u8 = undefined;
    inline for (.{ "close", "failed" }) |mode| {
        try parked_echo(client, &sid, control, mode);
        try read_exact(client, &storage);
        try strings("0\r\n\r\n", &storage);
    }
}

fn changes(port: u16) !void {
    const client = try connect(port);
    defer loopback.close(client);
    const sid = try initialize(client, true);
    try send(client, &sid, null);
    var storage: [512]u8 = undefined;
    _ = try receive(client, "200 OK", &storage);
    try expect_event(client, ": connected\n\n", false);
    const control = try connect(port);
    defer loopback.close(control);
    try socket.write_socket_request(std.testing.io, control, "GET /notify HTTP/1.1\r\nHost: localhost\r\n\r\n");
    _ = try receive(control, "200 OK", &storage);
    try expect_event(client, "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n", false);
}

fn small_queue(port: u16) !void {
    const client = try connect(port);
    defer loopback.close(client);
    const sid = try initialize(client, false);
    var storage: [512]u8 = undefined;
    try send(client, &sid, null);
    _ = try receive(client, "405 Method Not Allowed", &storage);
    try send(client, &sid,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"large"}}
    );
    _ = try receive(client, "503 Service Unavailable", &storage);
}

test "MCP deferred calls retain independent requests until both delayed echoes finish" {
    try exercise(echo_pair, pending_bytes);
}

test "MCP deferred tokens parked by a later HTTP callback pull the alarm forward" {
    try exercise(park_from_http, pending_bytes);
}

test "MCP deferred completion after stream closure preserves the actual audit cause" {
    try exercise(closed_from_http, pending_bytes);
}

test "MCP deferred result within the tool budget but above SSE capacity sends a terminal error" {
    try exercise(overflow, pending_bytes);
}

test "MCP deferred GET subscription receives tools changed after the initial comment" {
    try exercise(changes, 512 + @sizeOf(u32));
}

test "MCP deferred streams require room for a bounded error before sending headers" {
    try exercise(small_queue, 64);
    try exercise(small_queue, 512 + @sizeOf(u32) - 1);
}

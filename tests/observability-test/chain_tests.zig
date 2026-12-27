//! Run two HTTP requests, a PostgreSQL query and a single-slot event queue
//! on one worker. Only the test driver uses the blocking client.
const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const uz = support.public_api;
const trace = uz.trace;
const diagnostics = uz.diagnostics;
const metrics_enabled = @import("module_options").metrics;
const fixture = @import("../sql-test/sql_test_support.zig");
const field = @import("otlp_tests.zig").field;
const App = uz.App(4);
const upstream = "00-11111111111111111111111111111111-2222222222222222-01";
const state = "vendor=fixture";
const payload = "private-object";

fn entropy(ctx: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const next: *u8 = @ptrCast(ctx.?);
    @memset(bytes, next.*);
    next.* += 1;
}

fn now() u64 {
    return support.observe_clock.unix_ns(testing.io);
}

// The sender's slot is reusable before the deferred work runs.
fn envelope(handle: trace.Handle) trace.Headers {
    const parent = trace.parent(handle);
    const text = trace.format_traceparent(parent.context) catch @panic("invalid generated context");
    var headers = trace.Headers{};
    trace.add_header(&headers, "traceparent", &text);
    trace.add_header(&headers, "tracestate", parent.tracestate);
    return headers;
}

const Chain = struct {
    app: *App,
    service: *uz.sql.Sql,
    tracer: *trace.Worker,
    port: u16,
    connection: uz.client.ClientConnection,
    token: uz.AsyncResponse = undefined,
    query: uz.sql.Query = undefined,
    data: fixture.QueryCapture = .{},
    sql_parent: trace.Headers = .{},
    upload: diagnostics.Activity = undefined,
    pending: trace.Headers = .{},
    object: [payload.len]u8 = undefined,
    released: bool = false,
    failure: ?anyerror = null,

    fn run(self: *Chain) void {
        self.app.run() catch |err| {
            self.failure = err;
        };
    }

    fn binding(self: *Chain, parent: trace.Parent) diagnostics.Binding {
        return .{
            .tracer = self.tracer,
            .parent = parent,
            .metrics = if (metrics_enabled) self.app.metrics() else {},
        };
    }

    fn fail(self: *Chain, err: anyerror) void {
        self.failure = err;
        self.token.complete("502 Bad Gateway", "") catch |failure| {
            self.failure = failure;
        };
    }

    fn lookup(ctx: *anyopaque, request: *uz.Request, token: uz.AsyncResponse) void {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        self.token = token;
        self.query = .{
            .statement = .{ .name = "lookup_object", .sql = "SELECT $1::text /* private-sql */" },
            .params = &.{.{ .value = .{ .text = payload } }},
            .trace_parent = request.trace_span(),
            .context = self,
            .callback = put,
        };
        self.service.db.query(&self.query) catch |err| return self.fail(err);
        if (self.query.trace_child) |child| self.sql_parent = envelope(child);
    }

    fn put(ctx: *anyopaque, outcome: uz.sql.QueryOutcome) void {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        fixture.QueryCapture.complete(&self.data, outcome);
        if (self.data.failure) |failure| return self.fail(failure);
        const parent = trace.extract(&self.sql_parent) orelse return self.fail(error.MissingSqlSpan);
        self.upload = diagnostics.begin(self.binding(parent), .s3_put_object, now());
        self.connection.start(.{
            .loop = self.app.loop.get_xev_loop(),
            .io = testing.io,
            .request = .{
                .method = .put,
                .host = "127.0.0.1",
                .path = "/bucket/private-key?signature=private-signature",
                .body = self.data.text[0..self.data.text_len],
                .trace_parent = self.upload.span,
                .metrics = if (metrics_enabled) self.app.metrics() else {},
            },
            .options = .{ .port = self.port, .read_timeout_ms = 3000 },
            .ssl_ctx = null,
            .slot_index = 0,
            .context = self,
            .callback = consume,
            .release_context = self,
            .release_callback = release,
        }) catch |err| {
            diagnostics.finish(&self.upload, .failed, now());
            return self.fail(err);
        };
    }

    fn release(ctx: *anyopaque, _: *uz.client.ClientConnection) void {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        self.released = true;
    }

    // Local path-style PutObject fixture. Saving the object produces a job.
    fn store(ctx: *anyopaque, request: *uz.Request, response: *uz.Response) void {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        const server = request.trace_span() orelse return response.end_best_effort("500 Missing Span", "");
        if (request.body.len != self.object.len) return response.end_best_effort("400 Bad Request", "");
        @memcpy(&self.object, request.body);
        var send = diagnostics.begin(self.binding(trace.parent(server)), .job_enqueue, now());
        if (send.span) |span| self.pending = envelope(span);
        diagnostics.finish(&send, .ok, now());
        response.end_best_effort("200 OK", "");
    }

    fn consume(ctx: *anyopaque, result: uz.client.FetchOutcome) void {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        const ok = result == .response and result.response.status == 200;
        diagnostics.finish(&self.upload, if (ok) .ok else .failed, now());
        if (!ok) return self.fail(error.UploadFailed);
        const parent = trace.extract(&self.pending) orelse return self.fail(error.NoJob);
        var job = diagnostics.begin(self.binding(parent), .job_execute, now());
        self.pending = .{};
        const matches = std.mem.eql(u8, &self.object, payload);
        diagnostics.finish(&job, if (matches) .ok else .failed, now());
        if (!matches) return self.fail(error.BadPayload);
        self.token.complete("200 OK", "indexed") catch |err| {
            self.failure = err;
        };
    }
};

test "observability chain: HTTP to PostgreSQL to S3 PutObject to queued job in one OTLP trace" {
    const password = try fixture.required_env("UWZ_SQL_TEST_PASSWORD");
    defer {
        std.crypto.secureZero(u8, password);
        testing.allocator.free(password);
    }
    const ca = try fixture.required_env_z("UWZ_SQL_TEST_CA_PATH");
    defer testing.allocator.free(ca);
    const port = try fixture.required_env("UWZ_SQL_TEST_TLS_PORT");
    defer testing.allocator.free(port);
    var slots: [6]trace.Slot = @splat(.{});
    var storage: [8]trace.Span = undefined;
    var next: u8 = 1;
    var tracer: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &storage },
        .entropy = .{ .context = &next, .fill = entropy },
    };
    var allocator = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var app = try App.init_configured(testing.io, allocator.allocator(), .{
        .max_connections = 4,
        .enable_dev_log = false,
        .observability = metrics_enabled,
    });
    defer app.deinit();
    try app.set_tracer(&tracer);
    var sql = try uz.sql.Sql.init(testing.allocator, .{
        .user = "uwz_test",
        .database = "uwz_test",
        .password = password,
        .port = try std.fmt.parseInt(u16, port, 10),
        .tls = .{ .ca_path = ca, .server_name = "localhost" },
        .limits = .{ .max_message_bytes = 64 * 1024, .max_response_bytes = 64 * 1024 },
    });
    sql.db.diagnostics.metrics = app.metrics();
    app.provide(sql.hooks()) catch |err| {
        sql.db.deinit();
        return err;
    };
    var chain = Chain{
        .app = &app,
        .service = &sql,
        .tracer = &tracer,
        .port = 0,
        .connection = .{ .timer = try support.xev.Timer.init() },
    };
    defer chain.connection.timer.deinit();
    _ = try app.get_async_context("/index/:key", &chain, Chain.lookup);
    _ = try app.route_context(.put, "/bucket/:key", &chain, Chain.store);
    try app.listen("127.0.0.1", 0);
    chain.port = try support.tcp.listener_port(&app.listeners[0]);
    app.cluster_wakeup = try support.xev.Async.init();
    var fetch: uz.client.FetchStorage = .{};
    const outcome = request: {
        const thread = try std.Thread.spawn(.{}, Chain.run, .{&chain});
        defer {
            app.request_shutdown();
            thread.join();
        }
        break :request try uz.client.fetch_blocking(testing.io, .{
            .host = "127.0.0.1",
            .path = "/index/private-key?token=private-token",
            .headers = &.{
                .{ .name = "Traceparent", .value = upstream },
                .{ .name = "Tracestate", .value = state },
                .{ .name = "Authorization", .value = "Bearer private-auth" },
            },
        }, .{ .port = chain.port, .read_timeout_ms = 15000 }, &fetch);
    };
    if (chain.failure) |failure| return failure;
    try testing.expect(outcome == .response);
    try testing.expectEqual(200, outcome.response.status);
    try testing.expectEqualStrings("indexed", outcome.response.body);
    try testing.expect(chain.released);
    try testing.expect(!allocator.has_induced_failure);
    try testing.expectEqual(1, allocator.allocations);
    if (metrics_enabled) {
        const registry = app.metrics().?;
        try testing.expectEqual(2, registry.get(.http_requests));
        inline for (.{ .sql_queries, .s3_calls, .client_calls, .jobs_enqueued, .jobs_completed }) |key| {
            try testing.expectEqual(1, uz.metrics.get(registry, key));
        }
    }
    try verify_trace(&tracer);
}

fn verify_trace(tracer: *trace.Worker) !void {
    var spans: [7]trace.Span = undefined;
    for (&spans) |*span| try testing.expect(trace.pop(&tracer.queue, span));
    try testing.expectEqual(0, trace.pending(&tracer.queue));
    try testing.expectEqual(0, trace.dropped(tracer));
    var buffer: [8192]u8 = undefined;
    const encoded = try uz.otlp.encode(&spans, .{ .service_name = "indexer" }, &buffer);
    try testing.expect(std.mem.find(u8, encoded, "private-") == null);
    try testing.expect(std.mem.find(u8, encoded, "lookup_object") != null);
    const resources = (try field(encoded, 1, 0)).bytes;
    const scope = (try field(resources, 2, 0)).bytes;
    const names = [_][]const u8{ "GET", "sql.query", "s3.PutObject", "PUT", "PUT", "job.enqueue", "job.execute" };
    const kinds = [_]trace.Kind{ .server, .client, .client, .client, .server, .producer, .consumer };
    const root = try trace.parse_traceparent(upstream);
    var parent = root.span_id;
    for (names, kinds) |name, kind| {
        const index = for (&spans, 0..) |*span, i| {
            if (span.kind == kind and std.mem.eql(u8, name, span.name[0..span.name_len])) break i;
        } else return error.MissingSpan;
        const wire = (try field(scope, 2, index)).bytes;
        try testing.expectEqualSlices(u8, &root.trace_id, (try field(wire, 1, 0)).bytes);
        try testing.expectEqualSlices(u8, &parent, (try field(wire, 4, 0)).bytes);
        try testing.expectEqualStrings(state, (try field(wire, 3, 0)).bytes);
        try testing.expectEqualStrings(name, (try field(wire, 5, 0)).bytes);
        try testing.expectEqual(@backingInt(kind), (try field(wire, 6, 0)).varint);
        const status = (try field(wire, 15, 0)).bytes;
        try testing.expectEqual(1, (try field(status, 3, 0)).varint);
        const id = (try field(wire, 2, 0)).bytes;
        try testing.expect(!std.mem.eql(u8, &parent, id));
        @memcpy(&parent, id);
    }
}

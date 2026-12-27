const std = @import("std");
const support = @import("test_support");
const options = @import("module_options");
const uz = support.public_api;
const testing = std.testing;
const App = uz.App(2);
const config: uz.ServerConfig = .{
    .max_connections = 2,
    .enable_dev_log = false,
    .observability = true,
    .metrics_path = "/private/stats",
};

const Capture = struct {
    bytes: [16 * 1024]u8 = undefined,
    len: usize = 0,

    fn end(context: *anyopaque, status: []const u8, headers: []const u8, body: []const u8) !void {
        const self: *Capture = @ptrCast(@alignCast(context));
        const result = try std.fmt.bufPrint(&self.bytes, "{s}\r\n{s}\r\n{s}", .{ status, headers, body });
        self.len = result.len;
    }

    fn begin(_: *anyopaque, _: []const u8, _: []const u8) !void {
        return error.UnexpectedStream;
    }

    fn write(_: *anyopaque, _: []const u8) !void {
        return error.UnexpectedStream;
    }

    fn finish(_: *anyopaque) !void {
        return error.UnexpectedStream;
    }
};

fn scrape(app: *App, capture: *Capture, accept: ?[]const u8) ![]const u8 {
    return scrape_fields(app, capture, if (accept) |field| &.{field} else &.{});
}

fn scrape_fields(app: *App, capture: *Capture, fields: []const []const u8) ![]const u8 {
    const route = app.router.match(config.metrics_path, .get) orelse return error.MissingRoute;
    const binding = route.handler.?.contextual;
    var request: uz.Request = .{ .method = "GET", .path = config.metrics_path };
    for (fields) |value| try request.add_header("Accept", value);
    var response: uz.Response = .{ .target = .{ .http3 = .{
        .context = capture,
        .end_fn = Capture.end,
        .begin_fn = Capture.begin,
        .write_fn = Capture.write,
        .finish_fn = Capture.finish,
    } } };
    capture.len = 0;
    binding.callback(binding.context, &request, &response);
    try testing.expect(response.is_complete());
    return capture.bytes[0..capture.len];
}

test "observability scrape stays hidden by default and when compiled out" {
    const hidden: uz.ServerConfig = .{ .max_connections = 2, .enable_dev_log = false };
    var app = try App.init_configured(testing.io, testing.allocator, if (options.metrics) hidden else config);
    defer app.deinit();
    try app.listen("127.0.0.1", 0);
    try testing.expect(app.metrics() == null);
    try testing.expect(app.router.match("/metrics", .get) == null);
    try testing.expect(app.router.match(config.metrics_path, .get) == null);
}

test "observability scrape selects a supported version across repeated Accept fields" {
    if (!options.metrics) return;
    var app = try App.init_configured(testing.io, testing.allocator, config);
    defer app.deinit();
    try app.listen("127.0.0.1", 0);
    var capture = Capture{};
    const open = try scrape_fields(&app, &capture, &.{
        "text/plain;q=0",
        "application/openmetrics-text;version=\"1.0.0\";charset=UTF-8",
    });
    try testing.expect(std.mem.endsWith(u8, open, "# EOF\n"));
    const unsupported = try scrape(&app, &capture, "application/openmetrics-text;version=0.0.1");
    try testing.expect(std.mem.startsWith(u8, unsupported, "406 "));
    const fallback = try scrape(&app, &capture, "application/openmetrics-text;version=0.0.1,text/plain;version=0.0.4;q=0.4");
    try testing.expect(std.mem.startsWith(u8, fallback, "200 OK\r\nContent-Type: text/plain;"));
    const refused = try scrape_fields(&app, &capture, &.{ "*/*", "text/plain;q=0,application/openmetrics-text;q=0" });
    try testing.expect(std.mem.startsWith(u8, refused, "406 "));
}

test "observability scrape aggregates producer drops and sink failures exactly once" {
    if (!options.metrics) return;
    var app = try App.init_configured(testing.io, testing.allocator, config);
    defer app.deinit();
    var lines: [1]uz.logging.Line = undefined;
    var ring: uz.logging.Ring = undefined;
    try uz.logging.init(&ring, &lines, .{});
    try app.set_access_log(&ring);
    var request: uz.Request = .{ .method = "GET", .path = "/" };
    for (0..2) |_| {
        support.observe_http.begin(&app.observation, &request, .http1);
        support.observe_http.finish(&request, 200, "127.0.0.1");
    }
    const fail = struct {
        fn write(_: *anyopaque, _: []const u8) uz.logging.SinkError!void {
            return error.NoSpaceLeft;
        }
    }.write;
    var consumer = uz.logging.Consumer{};
    try uz.logging.start(&consumer, &ring, testing.io, .{ .callback = .{ .context = &ring, .write = fail } });
    uz.logging.request_stop(&consumer);
    try testing.expectError(error.NoSpaceLeft, uz.logging.join(&consumer));
    try testing.expectEqual(2, uz.logging.dropped(&ring));
    for (0..2) |_| {
        const snapshot = app.metrics_snapshot().?;
        try testing.expectEqual(2, uz.metrics.get(&snapshot, .access_log_drops));
    }
}

test "observability scrape includes direct access log drops across workers" {
    if (!options.metrics) return;
    var group = try App.cluster(2).init_with_options(
        testing.allocator,
        testing.io,
        config,
        .{ .cpu_affinity = false },
    );
    defer group.deinit();
    var storage: [2][1]uz.logging.Line = undefined;
    var rings: [2]uz.logging.Ring = undefined;
    const record = uz.logging.Record{
        .timestamp = 1,
        .client_ip = "127.0.0.1",
        .method = "GET",
        .path = "/",
        .status = 200,
        .bytes_sent = 0,
        .latency_us = 1,
    };
    for (&rings, &storage, 0..) |*ring, *lines, index| {
        const app = group.worker(index).?;
        try uz.logging.init(ring, lines, .{});
        try app.set_access_log(ring);
        try testing.expect(uz.logging.enqueue(ring, record));
        try testing.expect(!uz.logging.enqueue(ring, record));
        var request: uz.Request = .{ .method = "GET", .path = "/" };
        support.observe_http.begin(&app.observation, &request, .http1);
        support.observe_http.finish(&request, 200, "127.0.0.1");
        try testing.expectEqual(2, uz.logging.dropped(ring));
        try testing.expectEqual(1, uz.metrics.get(app.metrics().?, .access_log_drops));
    }
    for (0..2) |index| {
        const snapshot = group.worker(index).?.metrics_snapshot().?;
        try testing.expectEqual(4, uz.metrics.get(&snapshot, .access_log_drops));
    }
}

const Small = uz.ConfiguredAppWithTimeout(2, 1024, 4096, 0);

const Window = struct {
    callback: ?uz.StreamProducer = null,
    context: *anyopaque = undefined,
    bytes: [16 * 1024]u8 = undefined,
    written: usize = 0,
    available: usize = 17,
    attempts: u8 = 0,

    fn end(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) !void {
        return error.WouldBlock;
    }

    fn arm(ctx: *anyopaque, status: []const u8, _: []const u8, context: *anyopaque, callback: uz.StreamProducer) !bool {
        const self: *Window = @ptrCast(@alignCast(ctx));
        try testing.expectEqualStrings("200 OK", status);
        self.callback = callback;
        self.context = context;
        return false;
    }

    fn write(ctx: *anyopaque, bytes: []const u8) !void {
        const self: *Window = @ptrCast(@alignCast(ctx));
        if (bytes.len > self.available) return error.WouldBlock;
        @memcpy(self.bytes[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
        self.available -= bytes.len;
    }

    fn finish(ctx: *anyopaque) !void {
        const self: *Window = @ptrCast(@alignCast(ctx));
        self.attempts += 1;
        if (self.attempts == 1) return error.WouldBlock;
    }
};

test "observability scrape keeps a blocked snapshot until cancellation or the final drain" {
    if (!options.metrics) return;
    var app = try App.init_configured(testing.io, testing.allocator, config);
    defer app.deinit();
    try app.listen("127.0.0.1", 0);
    const binding = app.router.match(config.metrics_path, .get).?.handler.?.contextual;
    var other = Capture{};
    for ([_]bool{ true, false }) |cancel| {
        var request: uz.Request = .{ .method = "GET", .path = config.metrics_path };
        try request.add_header("Accept", "application/openmetrics-text");
        support.observe_http.begin(&app.observation, &request, .http3);
        var window = Window{};
        var response: uz.Response = .{ .target = .{ .http3 = .{
            .context = &window,
            .end_fn = Window.end,
            .begin_fn = Capture.begin,
            .begin_stream_fn = Window.arm,
            .write_fn = Window.write,
            .finish_fn = Window.finish,
        } } };
        binding.callback(binding.context, &request, &response);
        const produce = window.callback orelse return error.NoProducer;
        try testing.expectEqual(.pending, try produce(window.context, &response));
        try testing.expectEqual(17, window.written);
        const busy = try scrape(&app, &other, null);
        try testing.expect(std.mem.startsWith(u8, busy, "503 "));
        if (cancel) {
            support.observe_http.abort(&request, "");
        } else {
            window.available = window.bytes.len - window.written;
            try testing.expectEqual(.pending, try produce(window.context, &response));
            const length = window.written;
            try testing.expect(std.mem.endsWith(u8, window.bytes[0..length], "# EOF\n"));
            try testing.expect(std.mem.startsWith(u8, try scrape(&app, &other, null), "503 "));
            try testing.expectEqual(.done, try produce(window.context, &response));
            try testing.expectEqual(length, window.written);
            try testing.expectEqual(2, window.attempts);
            support.observe_http.finish(&request, 200, "");
        }
        try testing.expect(std.mem.startsWith(u8, try scrape(&app, &other, null), "200 "));
    }
}

fn run_small(app: *Small) void {
    app.run() catch @panic("small scrape server failed");
}

test "observability scrape drains the complete representation through a 4 KiB ring" {
    if (!options.metrics) return;
    var allocations = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var app = try Small.init_configured(testing.io, allocations.allocator(), .{
        .max_connections = 2,
        .max_ws_message_size = 1024,
        .write_queue_size = 4096,
        .idle_timeout_ms = 0,
        .enable_dev_log = false,
        .observability = true,
    });
    defer app.deinit();
    try app.listen("127.0.0.1", 0);
    const port = try support.tcp.listener_port(&app.listeners[0]);
    app.cluster_wakeup = try support.xev.Async.init();
    {
        const thread = try std.Thread.spawn(.{}, run_small, .{&app});
        defer {
            app.request_shutdown();
            thread.join();
        }
        var storage: uz.client.FetchStorage = .{};
        for (0..2) |_| {
            const result = try uz.client.fetch_blocking(testing.io, .{
                .host = "127.0.0.1",
                .path = "/metrics",
                .headers = &.{.{ .name = "Accept", .value = "application/openmetrics-text" }},
            }, .{ .port = port, .read_timeout_ms = 3000 }, &storage);
            try testing.expect(result == .response);
            try testing.expectEqual(200, result.response.status);
            try testing.expect(result.response.body.len > 4096);
            try testing.expect(std.mem.endsWith(u8, result.response.body, "# EOF\n"));
        }
    }
    try testing.expectEqual(1, allocations.allocations);
    try testing.expect(!allocations.has_induced_failure);
}

test "observability scrape aggregates all worker slabs and negotiates text without allocation" {
    if (!options.metrics) return;
    var allocations = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var group = try App.cluster(2).init_with_options(
        allocations.allocator(),
        testing.io,
        config,
        .{ .cpu_affinity = false },
    );
    defer group.deinit();
    try group.listen("127.0.0.1", 0);
    const first = group.worker(0).?;
    const second = group.worker(1).?;
    allocations.fail_index = allocations.alloc_index;
    first.metrics().?.add(.http_requests, 2);
    second.metrics().?.add(.http_requests, 5);
    try testing.expect(first.router.match("/metrics", .get) == null);
    var capture: Capture = .{};
    const text = try scrape(first, &capture, null);
    try testing.expect(std.mem.startsWith(u8, text, "200 OK\r\nContent-Type: text/plain; version=0.0.4"));
    try testing.expect(std.mem.find(u8, text, "uwz_http_requests_total 7\n") != null);
    try testing.expect(std.mem.find(u8, text, "uwz_http_latency_microseconds_count 0\n") != null);
    try testing.expect(!std.mem.endsWith(u8, text, "# EOF\n"));

    const open = try scrape(second, &capture, "text/plain;q=0.2, application/openmetrics-text;version=1.0.0");
    try testing.expect(std.mem.startsWith(u8, open, "200 OK\r\nContent-Type: application/openmetrics-text; version=1.0.0"));
    try testing.expect(std.mem.find(u8, open, "uwz_http_requests_total 7\n") != null);
    try testing.expect(std.mem.endsWith(u8, open, "# EOF\n"));
    const refused = try scrape(first, &capture, "text/plain;q=0, application/openmetrics-text;q=0");
    try testing.expect(std.mem.startsWith(u8, refused, "406 Not Acceptable"));
    try testing.expect(!allocations.has_induced_failure);
}

test "observability route templates never substitute path or wildcard captures" {
    var bundle = support.radix.DefaultBundle{};
    var router = try support.radix.Router.init(bundle.storage());
    const handler = struct {
        fn call(_: *uz.Request, _: *uz.Response) void {}
    }.call;
    try router.get("/items/:id", handler);
    try router.get("/items/all", handler);
    try router.get("/bucket/*path", handler);
    var request: uz.Request = .{ .path = "/items/customer-secret" };
    const matched = router.match_request(&request, .get).?;
    try testing.expectEqualStrings("/items/customer-secret", matched.path);
    try testing.expectEqualStrings("/items/:id", matched.template);
    try testing.expectEqualStrings("/items/all", router.match("/items/all", .get).?.template);
    try testing.expectEqualStrings("/bucket/*path", router.match("/bucket/private/image", .get).?.template);
}

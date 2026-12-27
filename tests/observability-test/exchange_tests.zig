const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const options = @import("module_options");
const observe = support.observe_http;
const metrics = support.metrics;
const uz = support.public_api;
const trace = uz.trace;
const logging = uz.logging;

const incoming = "00-11111111111111111111111111111111-2222222222222222-01";

fn entropy(_: ?*anyopaque, output: []u8) error{EntropyFailed}!void {
    @memset(output, 0x33);
}

test "HTTP observation names WebTransport CONNECT before middleware and admission" {
    if (!options.trace) return;
    const Hooks = struct {
        fn datagram(_: *anyopaque, _: u64, _: []const u8) void {}
        fn accept(_: *anyopaque, _: *uz.Request, response: *uz.Response) void {
            response.end_best_effort("200 OK", "");
        }
        fn reject(_: *anyopaque, _: *uz.Request, response: *uz.Response) support.radix.MiddlewareResult {
            response.end_best_effort("403 Forbidden", "");
            return .stop;
        }
        fn end(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) !void {}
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
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var tracer: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &storage },
        .entropy = .{ .fill = entropy, .context = null },
    };
    const worker: observe.Worker = .{ .io = testing.io, .tracer = &tracer };
    var bundle = support.radix.DefaultBundle{};
    var router = try support.radix.Router.init(bundle.storage());
    var routes: support.webtransport_endpoints.Registry = .{};
    _ = try routes.register_datagram("/session/private", Hooks.datagram, &bundle);
    try router.route_context(.connect, "/session/:room", &bundle, Hooks.accept);
    for ([_]bool{ false, true }) |reject| {
        if (reject) try router.use(&bundle, Hooks.reject);
        var request: uz.Request = .{ .method = "CONNECT", .path = "/session/private" };
        try request.add_header("Origin", "https://example.test");
        var response: uz.Response = .{ .target = .{ .http3 = .{
            .context = &bundle,
            .end_fn = Hooks.end,
            .begin_fn = Hooks.begin,
            .write_fn = Hooks.write,
            .finish_fn = Hooks.finish,
        } } };
        observe.begin(&worker, &request, .http3);
        const admission = support.webtransport_admission.admit(&router, &routes, &request, &response);
        try testing.expectEqual(reject, admission == .rejected);
        observe.finish(&request, if (reject) 403 else 200, "");
        var span: trace.Span = undefined;
        try testing.expect(trace.pop(&tracer.queue, &span));
        try testing.expectEqualStrings("/session/:room", try attribute(&span, "http.route"));
        try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "private") == null);
    }
}

test "HTTP observation uses Unix timestamps and monotonic elapsed time" {
    const clocks = support.observe_clock;
    const started = clocks.monotonic_ns(testing.io);
    const timestamp = clocks.unix_ns(testing.io);
    try testing.expect(timestamp > 1_600_000_000 * std.time.ns_per_s);
    try testing.expect(clocks.monotonic_ns(testing.io) >= started);
}

test "HTTP observation formats the peer IP without a port or zone lookup" {
    var buf: [64]u8 = undefined;
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 39999);
    const dual = try std.Io.net.IpAddress.parseIp6("::ffff:192.0.2.1", 4000);
    const local = try std.Io.net.IpAddress.parseIp6("2001:db8::1", 80);
    try testing.expectEqualStrings("127.0.0.1", observe.format_ip(loopback, &buf));
    try testing.expectEqualStrings("192.0.2.1", observe.format_ip(dual, &buf));
    try testing.expectEqualStrings("2001:db8::1", observe.format_ip(local, &buf));
    try testing.expectEqualStrings("", observe.format_ip(local, buf[0..1]));
}

test "HTTP observation counts only accepted ring bytes across connections" {
    if (!options.metrics) return;
    var registry: metrics.Registry = .{};
    metrics.set_pool(&registry, .ring, 0, 20);
    var a: [10]u8 = undefined;
    var b: [10]u8 = undefined;
    var left: support.tcp.TcpConnection = .{ .socket = undefined, .is_writing = true, .write_queue = &a, .metrics = &registry };
    var right: support.tcp.TcpConnection = .{ .socket = undefined, .is_writing = true, .write_queue = &b, .metrics = &registry };
    try left.write_data("0123456789");
    try right.write_data("0123456");
    try testing.expectEqual(17, metrics.get(&registry, .write_queue_depth));
    try testing.expect(!metrics.diagnostics(&registry, .ring).warning);
    try testing.expectError(error.WouldBlock, left.write_data("x"));
    try testing.expectEqual(17, metrics.diagnostics(&registry, .ring).active);
    try right.write_data("7");
    try testing.expect(metrics.diagnostics(&registry, .ring).warning);
}

test "HTTP observation records one bounded access line on terminal response and counts overflow" {
    var registry: metrics.Registry = .{};
    var slots: [1]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &slots, .{});
    const worker: observe.Worker = .{ .io = testing.io, .registry = &registry, .access_log = &ring };
    var request: uz.Request = .{ .method = "POST", .path = "/users/42", .query = "token=secret" };
    try request.add_header("Authorization", "Bearer secret");
    observe.begin(&worker, &request, .http1);
    observe.route(&request, "/users/:id");
    observe.sent(&request, 8);
    observe.sent(&request, 42);
    var line: logging.Line = undefined;
    try testing.expect(logging.read(&ring, &line) == null);
    observe.finish(&request, 201, "127.0.0.1");
    observe.abort(&request, "127.0.0.1");
    if (options.metrics) {
        try testing.expectEqual(1, registry.get(.http_requests));
        try testing.expectEqual(0, metrics.get(&registry, .access_log_drops));
    }
    observe.begin(&worker, &request, .http1);
    observe.finish(&request, 404, "127.0.0.1");
    if (options.metrics) try testing.expectEqual(1, metrics.get(&registry, .access_log_drops));
    const record = logging.read(&ring, &line) orelse return error.MissingAccess;
    try testing.expect(std.mem.find(u8, record, "\"client_ip\":\"127.0.0.1\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"path\":\"/users/42\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"status\":201,\"bytes_sent\":50,") != null);
    try testing.expect(std.mem.find(u8, record, "secret") == null);
    try testing.expectEqual(1, logging.dropped(&ring));
}

test "HTTP observation continues inbound headers on a server span and protects request clones" {
    if (!options.trace) return;
    var span_slots: [1]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var tracer: trace.Worker = .{
        .slots = &span_slots,
        .queue = .{ .storage = &storage },
        .entropy = .{ .fill = entropy, .context = null },
    };
    const worker: observe.Worker = .{ .io = testing.io, .tracer = &tracer };
    var request: uz.Request = .{ .method = "GET", .path = "/users/secret", .query = "key=secret" };
    try request.add_header("traceparent", incoming);
    try request.add_header("TraceState", "tenant=1");
    try request.add_header("Tracestate", "second=2");
    try request.add_header("Cookie", "secret");
    observe.begin(&worker, &request, .http2);
    observe.route(&request, "/users/:id");
    const handle = request.trace_span() orelse return error.MissingSpan;
    try testing.expectEqualStrings("tenant=1,second=2", trace.parent(handle).tracestate);
    var owned = try request.clone(testing.allocator);
    defer owned.deinit();
    try testing.expect(owned.view().trace_span() == null);
    try testing.expectEqual(handle.context, uz.StreamingRequest.from_request(&request).trace_span().?.context);
    observe.sent(&request, 42);
    observe.finish(&request, 503, "127.0.0.1");
    try testing.expect(request.trace_span() == null);
    try testing.expectEqual(1, trace.pending(&tracer.queue));
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&tracer.queue, &span));
    try testing.expectEqual(trace.Kind.server, span.kind);
    try testing.expectEqual(trace.Status.failed, span.status);
    try testing.expectEqual(@as([16]u8, @splat(0x11)), span.context.trace_id);
    try testing.expectEqual(@as([8]u8, @splat(0x22)), span.parent_span_id.?);
    try testing.expect(span.end_ns >= span.start_ns);
    try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "secret") == null);
    try testing.expectEqualStrings("GET", try attribute(&span, "http.request.method"));
    try testing.expectEqualStrings("/users/:id", try attribute(&span, "http.route"));
    try testing.expectEqual(503, try number(&span, "http.response.status_code"));
    try testing.expectEqual(42, try number(&span, "http.response.body.size"));
    try testing.expect(try number(&span, "uwz.latency_us") >= 0);

    observe.begin(&worker, &request, .http2);
    observe.abort(&request, "");
    observe.abort(&request, "");
    try testing.expect(trace.pop(&tracer.queue, &span));
    try testing.expectEqual(trace.Status.failed, span.status);
    try testing.expectEqualStrings("unmatched", try attribute(&span, "http.route"));
    try testing.expect(!trace.pop(&tracer.queue, &span));
}

fn attribute(span: *const trace.Span, name: []const u8) ![]const u8 {
    for (span.attributes[0..span.attribute_count]) |*entry| {
        if (std.mem.eql(u8, entry.key[0..entry.key_len], name)) return entry.value[0..entry.value_len];
    }
    return error.MissingAttribute;
}

fn number(span: *const trace.Span, name: []const u8) !i64 {
    for (span.attributes[0..span.attribute_count]) |*entry| {
        if (std.mem.eql(u8, entry.key[0..entry.key_len], name)) return entry.integer orelse error.WrongType;
    }
    return error.MissingAttribute;
}

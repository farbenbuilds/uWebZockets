//! zig build observability -Dtrace=true
//! Open http://127.0.0.1:3000/dashboard for sample lookups and raw metrics.
const std = @import("std");
const uz = @import("uWebZockets");
const App = uz.App(8);
const CsPrng = std.Random.DefaultCsprng;
pub const std_options: std.Options = .{ .log_level = .info };

fn entropy(ctx: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const source: *CsPrng = @ptrCast(@alignCast(ctx orelse return error.EntropyFailed));
    source.random().bytes(bytes);
}

fn unix_ns(io: std.Io) u64 {
    return @intCast(std.math.clamp(std.Io.Clock.now(.real, io).nanoseconds, 0, std.math.maxInt(u64)));
}

fn item(ctx: *anyopaque, request: *uz.Request, response: *uz.Response) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const span = request.trace_span();
    const start = unix_ns(app.io);
    const hit = std.mem.eql(u8, request.get_param("id") orelse "", "greeting");
    uz.diagnostics.cache(.{
        .metrics = app.metrics(),
        .tracer = if (span) |handle| handle.worker else null,
        .parent = if (span) |handle| uz.trace.parent(handle) else null,
    }, if (hit) .hit else .miss, start, unix_ns(app.io));
    if (!hit) return response.end_best_effort("404 Not Found", "missing");
    response.end_best_effort("200 OK", "hello");
}

fn ready(ctx: *anyopaque, _: *uz.Request, response: *uz.Response) void {
    const app: *const App = @ptrCast(@alignCast(ctx));
    const headers = "Cache-Control: no-store\r\nContent-Type: text/plain; charset=utf-8\r\n";
    // Keep the service name and readiness reason on the worker.
    if (app.service_readiness() != null) {
        return response.end_with_headers_best_effort("503 Service Unavailable", headers, "unavailable");
    }
    response.end_with_headers_best_effort("200 OK", headers, "ready");
}

/// Borrow the worker's counters for the lifetime of the listener.
const Dashboard = struct {
    registry: *const uz.metrics.Registry,
    tracer: *const uz.trace.Worker,
    exporter: *const uz.otlp.Exporter,
};

fn dashboard(ctx: *anyopaque, _: *uz.Request, response: *uz.Response) void {
    const worker: *const Dashboard = @ptrCast(@alignCast(ctx));
    const page = @embedFile("observability_dashboard.html");
    // Only six unsigned counters enter the markup, each at most 20 decimal digits.
    var buffer: [page.len + 6 * 20]u8 = undefined;
    const body = std.fmt.bufPrint(&buffer, page, .{
        .requests = worker.registry.get(.http_requests),
        .hits = uz.metrics.get(worker.registry, .cache_hits),
        .misses = uz.metrics.get(worker.registry, .cache_misses),
        .delivered = worker.exporter.sent.load(.monotonic),
        .pending = uz.trace.pending(&worker.tracer.queue),
        .dropped = uz.trace.dropped(worker.tracer),
    }) catch return response.end_best_effort("500 Internal Server Error", "dashboard unavailable");
    response.end_with_headers_best_effort(
        "200 OK",
        "Content-Type: text/html; charset=utf-8\r\n" ++
            "Cache-Control: no-store\r\n" ++
            "Referrer-Policy: no-referrer\r\n" ++
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; " ++
            "base-uri 'none'; frame-ancestors 'none'\r\n",
        body,
    );
}

fn destination(init: std.process.Init) !uz.otlp.Destination {
    const env = init.environ_map;
    const host = env.get("UWZ_OTLP_HOST") orelse return .development;
    const ca = env.get("UWZ_OTLP_CA") orelse return error.MissingCollectorCa;
    return .{ .https = .{
        .host = host,
        .authority = env.get("UWZ_OTLP_AUTHORITY") orelse return error.MissingCollectorAuthority,
        .ca_path = try init.arena.allocator().dupeSentinel(u8, ca, 0),
        .port = try std.fmt.parseInt(u16, env.get("UWZ_OTLP_PORT") orelse "4318", 10),
    } };
}

pub fn main(init: std.process.Init) !void {
    const port = try std.fmt.parseInt(u16, init.environ_map.get("UWZ_HTTP_PORT") orelse "3000", 10);
    if (port == 0) return error.InvalidPort;
    // Seed once at startup. The worker draws IDs from its own generator.
    var seed: [CsPrng.secret_seed_length]u8 = undefined;
    try std.Io.randomSecure(init.io, &seed);
    var source = CsPrng.init(seed);
    std.crypto.secureZero(u8, &seed);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&source));
    var slots: [16]uz.trace.Slot = @splat(.{});
    var completed: [32]uz.trace.Span = undefined;
    var tracer: uz.trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &completed },
        .entropy = .{ .context = &source, .fill = entropy },
    };
    var exporter: uz.otlp.Exporter = .{
        .queue = &tracer.queue,
        .config = .{
            .resource = .{ .service_name = "catalog" },
            .destination = try destination(init),
            .flush_interval_ms = 250,
        },
    };
    var lines: [32]uz.logging.Line = undefined;
    var ring: uz.logging.Ring = undefined;
    try uz.logging.init(&ring, &lines, .{ .format = .json });
    var access: uz.logging.Service = .{ .ring = &ring, .sink = .{ .file = .stdout() } };

    var app = try App.init_configured(init.io, init.gpa, .{
        .max_connections = 8,
        .observability = true,
        .enable_dev_log = false,
    });
    defer app.deinit();
    try app.set_access_log(&ring);
    try app.set_tracer(&tracer);
    try app.provide(uz.logging.service_hooks(&access));
    try app.provide(uz.otlp.hooks(&exporter));
    _ = try app.get_context("/ready", &app, ready);
    _ = try app.get_context("/items/:id", &app, item);
    var worker: Dashboard = .{
        .registry = app.metrics() orelse return error.MetricsUnavailable,
        .tracer = &tracer,
        .exporter = &exporter,
    };
    _ = try app.get_context("/dashboard", &worker, dashboard);
    try app.listen("127.0.0.1", port);
    try app.catch_shutdown_signals();
    try app.run();
}

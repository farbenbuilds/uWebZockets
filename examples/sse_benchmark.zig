//! Linux TLS benchmark server. Run the client with benchmarks/sse_delivery.mjs.

const std = @import("std");
const linux = std.os.linux;
const uz = @import("uWebZockets");
const xev = @import("xev");

const subscribers = 64;
const events = 32_000;
const interval: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };

const Benchmark = struct {
    io: std.Io,
    feed: uz.SseFeed,
    timer_fd: linux.fd_t,
    loop: *xev.Loop = undefined,
    completion: xev.Completion = .{},
    sessions: [subscribers]uz.SseSession = undefined,
    count: usize = 0,
    sequence: usize = 0,
    started: bool = false,
};

fn subscribe(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
    const state: *Benchmark = @ptrCast(@alignCast(context));
    if (state.started or state.count == subscribers) {
        response.end_best_effort("503 Service Unavailable", "Subscriber set is full");
        return;
    }
    state.sessions[state.count] = response.begin_sse(request, .{ .feed = &state.feed }) catch |err| {
        response.end_best_effort("503 Service Unavailable", @errorName(err));
        return;
    };
    state.count += 1;
}

fn start(context: *anyopaque, _: *uz.Request, response: *uz.Response) void {
    const state: *Benchmark = @ptrCast(@alignCast(context));
    if (state.started or state.count != subscribers) {
        response.end_best_effort("409 Conflict", "Expected 64 established subscriptions");
        return;
    }
    const timer: linux.itimerspec = .{ .it_interval = interval, .it_value = interval };
    if (linux.errno(linux.timerfd_settime(state.timer_fd, .{ .ABSTIME = false }, &timer, null)) != .SUCCESS) {
        response.end_best_effort("500 Internal Server Error", "Failed to start periodic timer");
        return;
    }
    state.started = true;
    response.end_best_effort("200 OK", "Started");
    xev.File.initFd(state.timer_fd).poll(state.loop, &state.completion, .read, Benchmark, state, on_tick);
}

fn on_tick(
    context: ?*Benchmark,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    readiness: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    const state = context.?;
    _ = readiness catch |err| return finish(state, err);
    var expirations: u64 = undefined;
    const len = linux.read(state.timer_fd, std.mem.asBytes(&expirations).ptr, @sizeOf(u64));
    if (linux.errno(len) == .INTR) return .rearm;
    if (len != @sizeOf(u64)) return finish(state, error.TimerReadFailed);
    const ready: usize = @intCast(@min(expirations, events - state.sequence));
    return publish_ticks(state, ready) catch |err| finish(state, err);
}

fn publish_ticks(state: *Benchmark, count: usize) !xev.CallbackAction {
    for (0..count) |_| {
        var payload: [64]u8 = @splat('x');
        const published: u64 = @intCast(std.Io.Clock.now(.awake, state.io).nanoseconds);
        _ = try std.fmt.bufPrint(&payload, "{d:0>20} {d:0>8} ", .{ published, state.sequence });
        const result = try state.feed.publish(null, &payload, null);
        if (result.queued != subscribers or result.dropped != 0 or result.disconnected != 0) {
            return error.SubscriberLostEvent;
        }
        state.sequence += 1;
    }
    if (state.sequence < events) return .rearm;
    return finish(state, null);
}

fn finish(state: *Benchmark, failure: ?anyerror) xev.CallbackAction {
    if (failure) |err| std.log.err("SSE publication {d} failed: {}", .{ state.sequence, err });
    for (state.sessions[0..state.count]) |session| session.close();
    return .disarm;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 5) return error.ExpectedBindPortCertificateAndKey;
    const port = try std.fmt.parseInt(u16, args[2], 10);
    const timer_fd = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true });
    if (linux.errno(timer_fd) != .SUCCESS) return error.TimerCreationFailed;
    defer _ = linux.close(@intCast(timer_fd));

    var state: Benchmark = .{
        .io = init.io,
        .feed = try uz.SseFeed.init(init.gpa, 1, 1024),
        .timer_fd = @intCast(timer_fd),
    };
    defer state.feed.deinit(init.gpa);

    var app = try uz.Server.builder(init.io).with_max_clients(subscribers + 2)
        .with_sse_sessions(subscribers, 16 * 1024)
        .with_max_h2_body_size(1024).with_max_h2_header_block_size(4096)
        .with_idle_timeout_ms(0).build(init.gpa);
    defer app.deinit();

    app.tls_ctx = try uz.tls.TlsContext.init(try allocator.dupeSentinel(u8, args[3], 0), try allocator.dupeSentinel(u8, args[4], 0));
    state.loop = app.loop.get_xev_loop();
    _ = try app.get_context("/events", &state, subscribe);
    _ = try app.route_context(.post, "/start", &state, start);
    try app.listen(args[1], port);
    try app.run();
}

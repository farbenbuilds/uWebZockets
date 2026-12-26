const std = @import("std");
const xev = @import("xev");
const support = @import("test_support");
const loop = support.loop;
const tcp = support.tcp;
const sockaddr = std.os.windows.ws2_32.sockaddr;

extern "ws2_32" fn getsockname(socket: usize, address: *sockaddr, length: *c_int) callconv(.winapi) c_int;
/// Winsock reports WSAENOTSOCK for a retired handle.
const LastErrorFn = *const fn () callconv(.winapi) c_int;
const last_error = @extern(LastErrorFn, .{ .name = "WSAGetLastError", .library_name = "ws2_32" });

/// Probe the original bound socket without posting any additional IOCP work.
fn socket_open(fd: xev.SocketFd) !bool {
    var address: sockaddr.in = undefined;
    var length: c_int = @sizeOf(sockaddr.in);
    if (getsockname(@intFromPtr(fd), @ptrCast(&address), &length) == 0) return true;
    const wsa_not_socket = 10038;
    if (last_error() == wsa_not_socket) return false;
    return error.SocketProbeFailed;
}

const sql = support.sql;
const Connection = sql.connection.Connection;

/// Check retirement at the instant the owner may reuse the slot.
const Capture = struct {
    conn: *Connection,
    calls: usize = 0,
    retired: bool = false,

    fn closed(context: *anyopaque, _: usize, failure: sql.RuntimeError) void {
        const capture: *Capture = @ptrCast(@alignCast(context));
        const conn = capture.conn;
        capture.calls += 1;
        capture.retired = failure == error.ConnectionClosed and conn.phase == .dormant and
            conn.close_complete and conn.options.cancel_key == null and
            !conn.connect_active and !conn.read_active and !conn.write_active and
            !conn.connect_cancel_active and !conn.read_cancel_active and !conn.write_cancel_active and
            conn.connect_completion.state() == .dead and conn.connect_cancel.state() == .dead and
            conn.read_completion.state() == .dead and conn.read_cancel.state() == .dead and
            conn.write_completion.state() == .dead and conn.write_cancel.state() == .dead;
    }
};

fn unexpected_accept(_: xev.TCP, _: ?*anyopaque) void {
    @panic("no accept posted");
}

fn unexpected_ready(_: *anyopaque, _: usize) void {
    @panic("silent peer cannot authenticate");
}

fn unexpected_complete(_: *anyopaque, _: usize, _: sql.QueryOutcome) void {
    @panic("no query submitted");
}

const Stage = enum { connect, startup };
const timeout_ms = 2000;

fn drain(conn: *Connection, deadline: u64) !void {
    while (conn.phase != .dormant) {
        if (conn.options.scheduler.current_time_ms() >= deadline) return error.DrainTimeout;
        try conn.options.loop.xev_loop.run(.no_wait);
    }
}

fn stop_on_error(conn: *Connection) void {
    if (conn.phase == .dormant) return;
    conn.stop(error.ConnectionClosed);
    drain(conn, conn.options.scheduler.current_time_ms() + timeout_ms) catch |err| {
        // IOCP may still own OVERLAPPED storage in this stack frame.
        std.log.err("SQL IOCP cleanup failed before socket retirement: {}", .{err});
        std.process.exit(1);
    };
}

fn check_stop(stage: Stage, key: ?sql.connection.CancelKey) !void {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var scheduler = try support.timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    // Leave the peer in the listener backlog so the startup read stays pending.
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    defer tcp.close_socket(xev.tcp_fd(server.listener));
    const port = try tcp.listener_port(&server);
    var transmit: [256]u8 = undefined;
    var conn = Connection{ .transmit = &transmit };
    var capture = Capture{ .conn = &conn };
    for (1..3) |count| {
        try conn.start(.{
            .loop = &event_loop,
            .scheduler = &scheduler,
            .io = std.testing.io,
            .config = .{ .port = port, .user = "fixture", .database = "fixture", .allow_plaintext = true },
            .index = 0,
            .context = &capture,
            .ready = unexpected_ready,
            .closed = Capture.closed,
            .complete = unexpected_complete,
            .cancel_key = key,
        });
        errdefer stop_on_error(&conn);
        const fd = xev.tcp_fd(conn.socket);
        const deadline = scheduler.current_time_ms() + timeout_ms;
        while (stage == .startup and conn.connect_active) {
            if (scheduler.current_time_ms() >= deadline) return error.ConnectTimeout;
            try event_loop.xev_loop.run(.no_wait);
        }
        conn.stop(error.ConnectionClosed);
        conn.stop(error.QueryTimeout);
        const open = socket_open(fd);
        const pending = !conn.close_complete and conn.phase == .closing and capture.calls == count - 1;
        const armed = switch (stage) {
            .connect => conn.connect_active and conn.connect_cancel_active,
            .startup => conn.read_active and conn.read_cancel_active and conn.write_active and conn.write_cancel_active,
        };
        try drain(&conn, deadline);
        try std.testing.expect(try open);
        try std.testing.expect(pending);
        try std.testing.expect(armed);
        try std.testing.expectEqual(count, capture.calls);
        try std.testing.expect(capture.retired);
        try std.testing.expect(!try socket_open(fd));
    }
}

test "sql-iocp: stop before connect dispatch retains the socket through cancellation" {
    try check_stop(.connect, null);
}

test "sql-iocp: stop with startup read and write retains the socket through cancellation" {
    try check_stop(.startup, null);
}

test "sql-iocp: stop CancelRequest before connect dispatch" {
    try check_stop(.connect, .{ .pid = 1, .secret = 2 });
}

test "sql-iocp: stop CancelRequest with read and write pending" {
    try check_stop(.startup, .{ .pid = 1, .secret = 2 });
}

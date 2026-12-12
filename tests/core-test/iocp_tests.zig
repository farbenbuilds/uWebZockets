const std = @import("std");
const xev = @import("xev");
const support = @import("test_support");
const loop = support.loop;
const tcp = support.tcp;
const sockaddr = std.os.windows.ws2_32.sockaddr;

extern "ws2_32" fn getsockname(socket: usize, address: *sockaddr, length: *c_int) callconv(.winapi) c_int;
extern "ws2_32" fn connect(socket: usize, address: *const sockaddr, length: c_int) callconv(.winapi) c_int;
/// Winsock reports WSAENOTSOCK for a retired handle.
const LastErrorFn = *const fn () callconv(.winapi) c_int;
const last_error = @extern(LastErrorFn, .{ .name = "WSAGetLastError", .library_name = "ws2_32" });

/// Probe the original bound socket without posting any additional IOCP work.
pub fn socket_open(fd: xev.SocketFd) !bool {
    var address: sockaddr.in = undefined;
    var length: c_int = @sizeOf(sockaddr.in);
    if (getsockname(@intFromPtr(fd), @ptrCast(&address), &length) == 0) return true;
    const wsa_not_socket = 10038;
    if (last_error() == wsa_not_socket) return false;
    return error.SocketProbeFailed;
}

/// Keep the first failure visible even if cancellation itself fails while draining.
pub fn expect_pending(fd: xev.SocketFd, complete: bool) !void {
    try std.testing.expectEqual(true, try socket_open(fd));
    try std.testing.expectEqual(false, complete);
}

fn unexpected_accept(socket: xev.TCP, _: ?*anyopaque) void {
    tcp.close_socket(xev.tcp_fd(socket));
    @panic("unexpected peer on isolated listener");
}

test "iocp-retire: queued accept without a peer" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    const fd = xev.tcp_fd(server.listener);
    tcp.accept_start(&server, &event_loop);
    tcp.close_server(&server, &event_loop);
    tcp.close_server(&server, &event_loop);

    // Capture the pre-tick state, then drain before returning an error.
    const pending = expect_pending(fd, server.close_complete);
    const armed = server.accept_completion.state() == .active and
        server.accept_cancel_completion.state() == .active;
    try loop.run(&event_loop);
    try pending;
    try std.testing.expect(armed);
    try std.testing.expect(server.close_complete);
    try std.testing.expect(!try socket_open(fd));
    try std.testing.expect(server.accept_completion.state() == .dead);
    try std.testing.expect(server.accept_cancel_completion.state() == .dead);
}

/// Record ownership at the exact point where the pool may reuse the slot.
const Release = struct {
    count: usize = 0,
    retired: bool = false,

    fn record(context: *anyopaque, conn: *tcp.TcpConnection) void {
        const release: *Release = @ptrCast(@alignCast(context));
        release.count += 1;
        release.retired = conn.close_complete and !conn.read_active and !conn.is_writing and
            !conn.read_cancel_active and !conn.write_cancel_active and
            conn.read_completion.state() == .dead and conn.write_completion.state() == .dead and
            conn.read_cancel_completion.state() == .dead and conn.write_cancel_completion.state() == .dead;
    }
};

const Operation = enum { read, write };

fn check_connection(operation: Operation) !void {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    defer tcp.close_socket(xev.tcp_fd(server.listener));

    // The listener backlog keeps the peer silent without a second watcher.
    const port = try tcp.listener_port(&server);
    const address = sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    const socket = try xev.TCP.init(try std.Io.net.IpAddress.parse("127.0.0.1", port));
    const fd = xev.tcp_fd(socket);
    if (connect(@intFromPtr(fd), @ptrCast(&address), @sizeOf(sockaddr.in)) != 0) {
        tcp.close_socket(fd);
        return error.ConnectFailed;
    }
    var release = Release{};
    var buffer = [_]u8{'x'};
    var conn = tcp.TcpConnection{
        .socket = socket,
        .loop = event_loop.get_xev_loop(),
        .pool_ptr = &release,
        .on_close_cb = Release.record,
        .write_queue = &buffer,
    };
    switch (operation) {
        .read => {
            tcp.read_start(&conn, &event_loop);
            try xev.submit(conn.loop);
        },
        .write => {
            conn.write_len = buffer.len;
            conn.arm_write();
        },
    }
    tcp.close_connection(&conn);
    tcp.close_connection(&conn);
    const pending = expect_pending(fd, conn.close_complete);
    const armed = release.count == 0 and switch (operation) {
        .read => conn.read_active and conn.read_cancel_active,
        .write => conn.is_writing and conn.write_cancel_active,
    };
    try loop.run(&event_loop);
    try pending;
    try std.testing.expect(armed);
    try std.testing.expect(!try socket_open(fd));
    try std.testing.expect(release.retired);
    try std.testing.expectEqual(@as(usize, 1), release.count);
    tcp.release_closed_connection(&conn);
    try std.testing.expectEqual(@as(usize, 1), release.count);
}

test "iocp-retire: active TCP read" {
    try check_connection(.read);
}

test "iocp-retire: queued TCP write" {
    try check_connection(.write);
}

/// The callback can synchronously return the slot to a new owner.
const Reuse = struct {
    event_loop: *loop.Loop,
    server: *tcp.TcpServer,
    conn: tcp.TcpConnection = .{ .socket = undefined },
    releases: usize = 0,

    fn accepted(socket: xev.TCP, context: ?*anyopaque) void {
        const state: *Reuse = @ptrCast(@alignCast(context.?));
        state.conn.socket = socket;
        state.conn.pool_ptr = state;
        state.conn.on_close_cb = released;
        tcp.read_start(&state.conn, state.event_loop);
        tcp.close_server(state.server, state.event_loop);
    }

    fn released(context: *anyopaque, conn: *tcp.TcpConnection) void {
        const state: *Reuse = @ptrCast(@alignCast(context));
        state.releases += 1;
        // A second release would consume the new owner's callback.
        conn.pool_ptr = context;
        conn.on_close_cb = released;
    }
};

test "iocp-retire: closing inside accept disarms the listener and EOF releases once" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server: tcp.TcpServer = undefined;
    var state = Reuse{ .event_loop = &event_loop, .server = &server };
    server = try tcp.init_server("127.0.0.1", 0, Reuse.accepted, &state);
    defer tcp.deinit_server(&server);
    var transferred = false;
    errdefer if (!transferred) tcp.close_socket(xev.tcp_fd(server.listener));
    const port = try tcp.listener_port(&server);
    const address = sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    const socket = try xev.TCP.init(try std.Io.net.IpAddress.parse("127.0.0.1", port));
    const fd = xev.tcp_fd(socket);
    defer tcp.close_socket(fd);
    if (connect(@intFromPtr(fd), @ptrCast(&address), @sizeOf(sockaddr.in)) != 0) return error.ConnectFailed;
    if (shutdown(@intFromPtr(fd), 1) != 0) return error.ShutdownFailed;
    tcp.accept_start(&server, &event_loop);
    transferred = true;
    try loop.run(&event_loop);
    try std.testing.expect(server.close_complete);
    try std.testing.expect(server.accept_completion.state() == .dead);
    try std.testing.expectEqual(@as(usize, 1), state.releases);
}

extern "ws2_32" fn shutdown(socket: usize, how: c_int) callconv(.winapi) c_int;

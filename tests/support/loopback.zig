//! Zig's threaded Windows sockets are AFD handles. Winsock options and
//! synchronous send/recv require a socket opened by the same provider.
const std = @import("std");
const c = @import("c");
const tcp = @import("test_support").tcp;
const windows = @import("builtin").os.tag == .windows;
const net = std.Io.net;

pub const Handle = net.Socket.Handle;

/// Close the peer before the client, which owns the Winsock startup reference.
pub const Pair = struct {
    client: Handle,
    peer: Handle,
};

fn open_windows() !Handle {
    var info: c.WSADATA = undefined;
    if (c.WSAStartup(0x0202, &info) != 0) return error.WinsockStartupFailed;
    errdefer _ = c.WSACleanup();
    const socket = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (socket == c.INVALID_SOCKET) return error.SocketCreationFailed;
    errdefer _ = c.closesocket(socket);
    const timeout: u32 = 5_000;
    if (c.setsockopt(socket, c.SOL_SOCKET, c.SO_SNDTIMEO, @ptrCast(&timeout), @sizeOf(u32)) != 0) return error.SocketOptionFailed;
    return @ptrFromInt(socket);
}

fn loopback_address(port: u16) c.sockaddr_in {
    var address = c.sockaddr_in{ .sin_family = c.AF_INET, .sin_port = c.htons(port) };
    address.sin_addr.S_un.S_addr = c.htonl(0x7f000001);
    return address;
}

pub fn connect(port: u16) !Handle {
    if (!windows) {
        var address = try net.IpAddress.parse("127.0.0.1", port);
        return (try address.connect(std.testing.io, .{ .mode = .stream })).socket.handle;
    }
    const socket = try open_windows();
    errdefer close(socket);
    const address = loopback_address(port);
    if (c.connect(@intFromPtr(socket), @ptrCast(&address), @sizeOf(c.sockaddr_in)) != 0) return error.ConnectFailed;
    return socket;
}

pub fn close(socket: Handle) void {
    tcp.close_socket(socket);
    if (windows) std.debug.assert(c.WSACleanup() == 0);
}

pub fn pair() !Pair {
    if (!windows) {
        const io = std.testing.io;
        var address = try net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        const client = try connect(listener.socket.address.getPort());
        errdefer close(client);
        return .{ .client = client, .peer = (try listener.accept(io)).socket.handle };
    }
    const listener = try listen_windows();
    defer close(listener.handle);
    const client = try connect(listener.port);
    errdefer close(client);
    const peer = c.accept(@intFromPtr(listener.handle), null, null);
    if (peer == c.INVALID_SOCKET) return error.AcceptFailed;
    return .{ .client = client, .peer = @ptrFromInt(peer) };
}

/// Ephemeral Winsock listener with its assigned host-order port.
pub const Listener = struct {
    handle: Handle,
    port: u16,
};

pub fn listen_windows() !Listener {
    const listener = try open_windows();
    errdefer close(listener);
    const fd = @intFromPtr(listener);
    var address = loopback_address(0);
    var size: c_int = @sizeOf(c.sockaddr_in);
    if (c.bind(fd, @ptrCast(&address), size) != 0) return error.BindFailed;
    if (c.listen(fd, 1) != 0) return error.ListenFailed;
    if (c.getsockname(fd, @ptrCast(&address), &size) != 0) return error.SocketNameFailed;
    return .{ .handle = listener, .port = c.ntohs(address.sin_port) };
}

pub fn write(io: std.Io, handle: Handle, bytes: []const u8) !usize {
    if (windows) {
        const length: c_int = @intCast(@min(bytes.len, std.math.maxInt(c_int)));
        const count = c.send(@intFromPtr(handle), bytes.ptr, length, 0);
        if (count < 0) return error.SocketWriteFailed;
        return @intCast(count);
    }
    const result = try io.operate(.{ .net_write = .{ .socket_handle = handle, .data = &.{bytes} } });
    return result.net_write;
}

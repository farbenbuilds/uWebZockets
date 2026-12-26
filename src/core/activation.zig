//! Linux listener takeover through a rolling pair or systemd activation.

const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const linux = std.os.linux;

/// The service manager passes consecutive descriptors after standard I/O.
pub const first_fd: i32 = 3;

// Linux UAPI sock_filter and sock_fprog for SO_ATTACH_REUSEPORT_CBPF.
const SocketFilter = extern struct {
    code: u16,
    jt: u8 = 0,
    jf: u8 = 0,
    k: u32,
};

const SocketProgram = extern struct {
    len: u16,
    filter: *const SocketFilter,
};

/// TCP numbers a reuseport group in listen order. Select the successor
/// while both are present. With a sole listener the out-of-range index falls
/// back to that socket. Removing the incumbent moves the successor to zero.
pub fn select_successor(fd: i32) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const select = SocketFilter{ .code = linux.BPF.RET | linux.BPF.K, .k = 1 };
    const program = SocketProgram{ .len = 1, .filter = &select };
    const bytes = std.mem.asBytes(&program);
    const result = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.ATTACH_REUSEPORT_CBPF, bytes, bytes.len);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .PERM, .ACCES => return error.PermissionDenied,
        .NOPROTOOPT, .INVAL, .OPNOTSUPP => return error.RollingListenerUnsupported,
        else => return error.RollingListenerSetupFailed,
    }
}

fn positive_decimal(raw: ?[]const u8) error{InvalidActivation}!u31 {
    const field = raw orelse return error.InvalidActivation;
    // The kernel's pid and fd types are signed 32-bit values. Zig's integer
    // parser also accepts separators that do not belong in these fields.
    if (field.len > 10 or std.mem.findScalar(u8, field, '_') != null) return error.InvalidActivation;
    const value = std.fmt.parseUnsigned(u31, field, 10) catch return error.InvalidActivation;
    if (value == 0) return error.InvalidActivation;
    return value;
}

/// Verify the complete range before the caller indexes its listener storage.
pub fn count(environ: *const std.process.Environ.Map, capacity: usize) !usize {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const pid = environ.get("LISTEN_PID");
    const fds = environ.get("LISTEN_FDS");
    if (pid == null and fds == null) return error.MissingActivation;
    if (try positive_decimal(pid) != linux.getpid()) return error.ActivationPidMismatch;
    const total = try positive_decimal(fds);
    if (total > std.math.maxInt(i32) - first_fd + 1) return error.InvalidActivation;
    if (total > capacity) return error.TooManyListeners;
    return total;
}

fn socket_option(fd: i32, name: u32) error{InvalidActivationSocket}!c_int {
    var value: c_int = undefined;
    var length: linux.socklen_t = @sizeOf(c_int);
    const result = linux.getsockopt(fd, linux.SOL.SOCKET, name, @ptrCast(&value), &length);
    if (linux.errno(result) != .SUCCESS or length != @sizeOf(c_int)) return error.InvalidActivationSocket;
    return value;
}

/// Read the bound address without changing the listener or taking ownership.
pub fn inspect(fd: i32) !std.Io.net.IpAddress {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (fd < first_fd) return error.InvalidActivationSocket;
    if (try socket_option(fd, linux.SO.TYPE) != linux.SOCK.STREAM) return error.InvalidActivationSocket;
    if (try socket_option(fd, linux.SO.PROTOCOL) != linux.IPPROTO.TCP) return error.InvalidActivationSocket;
    if (try socket_option(fd, linux.SO.ACCEPTCONN) != 1) return error.InvalidActivationSocket;

    var address: std.Io.Threaded.PosixAddress = undefined;
    var length: linux.socklen_t = @sizeOf(std.Io.Threaded.PosixAddress);
    const result = linux.getsockname(fd, &address.any, &length);
    if (linux.errno(result) != .SUCCESS or length < @sizeOf(linux.sa_family_t)) return error.InvalidActivationSocket;
    switch (address.any.family) {
        linux.AF.INET => if (length != @sizeOf(linux.sockaddr.in)) return error.InvalidActivationSocket,
        linux.AF.INET6 => if (length != @sizeOf(linux.sockaddr.in6)) return error.InvalidActivationSocket,
        else => return error.InvalidActivationSocket,
    }
    return std.Io.Threaded.addressFromPosix(&address);
}

fn descriptor_control(fd: i32, command: i32, arg: usize) error{ActivationFlagsFailed}!usize {
    const result = linux.fcntl(fd, command, arg);
    if (linux.errno(result) != .SUCCESS) return error.ActivationFlagsFailed;
    return result;
}

/// Wrap the same descriptor after validation. Ownership stays with the caller
/// on failure. Never clear O_NONBLOCK, which is shared with other service instances.
pub fn adopt(fd: i32) !xev.TCP {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    _ = try inspect(fd);
    const needs_nonblocking = xev.linux_listener_needs_nonblocking();
    const status = if (needs_nonblocking) try descriptor_control(fd, linux.F.GETFL, 0) else 0;
    const flags = try descriptor_control(fd, linux.F.GETFD, 0);
    const needs_cloexec = flags & linux.FD_CLOEXEC == 0;
    if (needs_cloexec) _ = try descriptor_control(fd, linux.F.SETFD, flags | linux.FD_CLOEXEC);
    const nonblocking: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
    if (needs_nonblocking and status & nonblocking == 0) {
        _ = descriptor_control(fd, linux.F.SETFL, status | nonblocking) catch |err| {
            if (needs_cloexec) _ = try descriptor_control(fd, linux.F.SETFD, flags);
            return err;
        };
    }
    return xev.TCP.initFd(fd);
}

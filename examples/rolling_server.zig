//! Start two workers on the same Linux port, then signal the older process.
//! A systemd socket unit can instead supply listening TCP descriptors.
const std = @import("std");
const uz = @import("uWebZockets");

pub const std_options: std.Options = .{ .log_level = .info };

const Worker = struct {
    label: []const u8,
};

fn identify(context: *anyopaque, _: *uz.Request, response: *uz.Response) void {
    const worker: *const Worker = @ptrCast(@alignCast(context));
    response.end_best_effort("200 OK", worker.label);
}

fn echo(ws: *uz.WebSocket, message: []const u8, opcode: uz.Opcode) void {
    ws.send(message, opcode) catch ws.terminate();
}

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var worker = Worker{ .label = env.get("UWZ_WORKER") orelse "ready" };
    // The optional self-signed listener is for local TLS testing only.
    var app = if (env.get("UWZ_EXAMPLE_TLS") != null)
        try uz.App(96).init_https_ephemeral(init.io)
    else
        try uz.Server.builder(init.io).with_max_clients(96).with_drain_grace_ms(2000).build(init.gpa);
    defer app.deinit();
    _ = try app.get_context("/", &worker, identify);
    _ = try app.route_context(.post, "/", &worker, identify);
    _ = try app.ws("/live", .{ .message = echo });
    try app.catch_shutdown_signals();
    if (env.get("LISTEN_FDS") != null or env.get("LISTEN_PID") != null) {
        try app.listen_systemd(env);
    } else {
        const port = try std.fmt.parseInt(u16, env.get("UWZ_HTTP_PORT") orelse "3000", 10);
        try app.listen_reuse_port("127.0.0.1", port);
    }
    std.log.info("rolling worker ready", .{});
    try app.run();
}

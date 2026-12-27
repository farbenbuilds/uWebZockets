//! A private, fixed-object MinIO route. Only the outbound connection uses TLS.
const std = @import("std");
const uz = @import("uWebZockets");
const local_config = @import("s3_local_config.zig");
const log = std.log.scoped(.s3_example);

const Context = struct {
    service: uz.s3.S3,
    object: uz.s3.Object,
    bytes: [8192]u8 = undefined,
    token: ?uz.AsyncResponse = null,
};

fn complete(token: uz.AsyncResponse, status: []const u8, body: []const u8) void {
    if (!token.is_pending()) return;
    const headers = "Content-Type: application/octet-stream\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n";
    token.complete_with_headers(status, headers, body) catch |err| {
        log.debug("Object response failed ({s})", .{@errorName(err)});
    };
}

fn on_object(context: *anyopaque, result: uz.s3.Result) void {
    const state: *Context = @ptrCast(@alignCast(context));
    const token = state.token.?;
    state.token = null;
    if (result.outcome == .failure) {
        const missing = result.outcome.failure == error.NotFound or result.outcome.failure == error.NoSuchKey;
        return complete(token, if (missing) "404 Not Found" else "502 Bad Gateway", "");
    }
    complete(token, "200 OK", state.bytes[0..@intCast(result.delivered_bytes)]);
}

fn get_object(context: *anyopaque, _: *uz.Request, token: uz.AsyncResponse) void {
    const state: *Context = @ptrCast(@alignCast(context));
    if (state.token != null) return complete(token, "503 Service Unavailable", "");
    const get: uz.s3.Get = .{ .object = state.object, .destination = .{ .buffer = &state.bytes } };
    uz.s3.submit(&state.service, .{ .get_object = get }, .{ .context = state, .callback = on_object }) catch
        return complete(token, "503 Service Unavailable", "");
    state.token = token;
}

pub fn main(init: std.process.Init) !void {
    var local: local_config.Local = undefined;
    try local_config.load(&local, init);
    var state: Context = .{ .service = .{ .config = local.config }, .object = local.object };
    const port = try std.fmt.parseUnsigned(u16, init.environ_map.get("UWZ_HTTP_PORT") orelse "3000", 10);
    var app = try uz.App(8).init(init.io);
    defer app.deinit();
    try app.provide(uz.s3.hooks(&state.service));
    _ = try app.get_async_context("/object", &state, get_object);
    try app.listen("127.0.0.1", port);
    try app.catch_shutdown_signals();
    try app.run();
}

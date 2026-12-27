//! A local signer and a separate uploader. The URL alone grants a short-lived PUT.
const std = @import("std");
const uz = @import("uWebZockets");
const local_config = @import("s3_local_config.zig");

pub fn main(init: std.process.Init) !void {
    var local: local_config.Local = undefined;
    try local_config.load(&local, init);
    const now = std.Io.Clock.now(.real, init.io).toSeconds();
    if (now < 0) return error.InvalidTimestamp;
    var buffer: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const url = try uz.s3.presign(&buffer, local.config, .{
        .object = local.object,
        .method = .put,
        .unix_seconds = @intCast(now),
        .expires_seconds = 60,
    });
    try upload(init.io, local.config.endpoint, local.config.ca_path, url);
    std.log.info("Uploaded the example object", .{});
}

/// Only the URL conveys access. The signer retains its secret. Keep the same
/// TLS destination and send the escaped request target without re-encoding.
fn upload(io: std.Io, endpoint: uz.s3.Endpoint, ca_path: [:0]const u8, url: []const u8) !void {
    const authority = std.mem.cutPrefix(u8, url, "https://") orelse return error.InvalidUrl;
    const path = std.mem.findScalar(u8, authority, '/') orelse return error.InvalidUrl;
    var storage: uz.client.FetchStorage = undefined;
    const outcome = try uz.client.fetch_blocking(io, .{
        .method = .put,
        .host = endpoint.peer,
        .authority = endpoint.authority,
        .path = authority[path..],
        .body = "Hello from the presigned uploader",
    }, .{ .tls = .{ .ca_path = ca_path }, .port = endpoint.port }, &storage);
    if (outcome == .failure or outcome.response.status != 200) return error.UploadFailed;
}

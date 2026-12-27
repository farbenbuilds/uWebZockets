//! Run with zig build sse_tokens.
//! To choose a port, run zig build and then ./zig-out/bin/sse_tokens 7071.
//! Subscribe with curl -N http://127.0.0.1:7070/tokens.
//! In another shell, POST each token as the body to /tokens, then POST /done.

const std = @import("std");
const uz = @import("uWebZockets");

const TokenStream = struct {
    session: ?uz.SseSession = null,
};

fn subscribe(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
    const stream: *TokenStream = @ptrCast(@alignCast(context));
    stream.session = response.begin_sse(request, .{}) catch |err| {
        response.end_best_effort("503 Service Unavailable", @errorName(err));
        return;
    };
}

fn token(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
    const stream: *TokenStream = @ptrCast(@alignCast(context));
    const session = stream.session orelse {
        response.end_best_effort("409 Conflict", "No active subscriber");
        return;
    };
    const result = session.send_event("token", request.body, null) catch |err| {
        response.end_best_effort("400 Bad Request", @errorName(err));
        return;
    };
    switch (result) {
        .queued => response.end_best_effort("204 No Content", ""),
        .dropped, .disconnected => response.end_best_effort("503 Service Unavailable", @tagName(result)),
    }
}

fn finish(context: *anyopaque, _: *uz.Request, response: *uz.Response) void {
    const stream: *TokenStream = @ptrCast(@alignCast(context));
    if (stream.session) |session| session.close();
    stream.session = null;
    response.end_best_effort("204 No Content", "");
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) return error.ExpectedOptionalPort;
    const port = if (args.len == 2) try std.fmt.parseInt(u16, args[1], 10) else 7070;
    var stream: TokenStream = .{};
    var app = try uz.Server.builder(init.io).with_max_clients(16)
        .with_sse_sessions(1, 4096).build(init.gpa);
    defer app.deinit();
    _ = try app.get_context("/tokens", &stream, subscribe);
    _ = try app.route_context(.post, "/tokens", &stream, token);
    _ = try app.route_context(.post, "/done", &stream, finish);
    try app.listen("127.0.0.1", port);
    try app.run();
}

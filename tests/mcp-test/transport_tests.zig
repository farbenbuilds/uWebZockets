const std = @import("std");
const test_support = @import("test_support");
const api = test_support.public_api;
const http = api.mcp.transport;
const expect = std.testing.expect;
const expect_error = std.testing.expectError;
const expect_string = std.testing.expectEqualStrings;

test "MCP transport requires explicit positive media ranges even across field lines" {
    var request = api.Request{ .method = "POST", .path = "/mcp" };
    try request.add_header("Content-Type", "application/json; charset=UTF-8");
    try expect_error(error.NotAcceptable, http.check(&request, .{}));
    try request.add_header("Accept", "application/json, */*");
    try expect_error(error.NotAcceptable, http.check(&request, .{}));
    try request.add_header("ACCEPT", "Text/Event-Stream; q=0.5");
    try http.check(&request, .{});
    try request.add_header("accept", "text/event-stream;q=0");
    try expect_error(error.NotAcceptable, http.check(&request, .{}));
    request = .{ .method = "GET" };
    try request.add_header("accept", "text/event-stream");
    try http.check(&request, .{});
    request.method = "HEAD";
    try expect_error(error.MethodNotAllowed, http.check(&request, .{}));
    request = .{ .method = "DELETE" };
    try http.check(&request, .{});
}

test "MCP transport rejects ambiguous JSON framing, oversized bodies, headers and unsafe limits" {
    var req = api.Request{ .method = "POST", .body = "12345" };
    try req.add_header("accept", "application/json, text/event-stream");
    try expect_error(error.UnsupportedMediaType, http.check(&req, .{}));
    try req.add_header("content-type", "text/plain");
    try expect_error(error.UnsupportedMediaType, http.check(&req, .{}));
    req.header_values[1] = "application/json; charset=latin1";
    try expect_error(error.UnsupportedMediaType, http.check(&req, .{}));
    req.header_values[1] = "application/json";
    try expect_error(error.PayloadTooLarge, http.check(&req, .{ .request_bytes = 4 }));
    try expect_error(error.HeadersTooLarge, http.check(&req, .{ .header_bytes = 40 }));
    try http.check(&req, .{});
    try req.add_header("content-type", "application/json");
    try expect_error(error.UnsupportedMediaType, http.check(&req, .{}));
    try expect(!(http.Limits{ .result_bytes = std.math.maxInt(usize) }).valid());
    try expect(!(http.Limits{ .event_bytes = 1 }).valid());
    try expect((http.Limits{}).valid());
}

test "MCP transport constructs an exact bounded target without forwarding framing or session ids" {
    var req = api.Request{ .method = "POST", .path = "/mcp" };
    try req.add_header("authorization", "Bearer synthetic");
    try req.add_header("Cookie", "session=cookie");
    try req.add_header("mcp-session-id", "private");
    try req.add_header("Content-Length", "700");
    try req.add_header("Accept", "text/event-stream");
    try req.add_header("X-CSRF-Token", "proof");
    try req.add_header("X-Tenant", "42");
    var scratch: http.Synthetic = undefined;
    const args = "{\"id\":42,\"part\":\"e\\u0061rth\"}";
    const route = try scratch.prepare(&req, .query, "/planets/:id/:part", args, "true");
    try expect_string("QUERY", route.method);
    try expect_string("/planets/42/earth", route.target);
    try expect_string(route.path, route.target);
    try expect_string("true", route.body);
    try expect_string("4", route.get_header("content-length").?);
    try expect_string("application/json", route.get_header("accept").?);
    try expect_string("proof", route.get_header("x-csrf-token").?);
    try expect_string("Bearer synthetic", route.get_header("Authorization").?);
    try expect_string("session=cookie", route.get_header("cookie").?);
    try expect_string("42", route.get_header("x-tenant").?);
    try expect(route.get_header("mcp-session-id") == null);
    try expect(req.mcp == null);
    try expect_string("/mcp", req.path);
}

test "MCP transport path parameters cannot select a different path" {
    var scratch: http.Synthetic = undefined;
    const request = api.Request{};
    for ([_][]const u8{ "{}", "{\"id\":\"..\"}", "{\"id\":\".\"}", "{\"id\":\"a/b\"}", "{\"id\":\"a?x\"}", "{\"id\":\"%2e\"}", "{\"id\":\"\"}", "{\"id\":null}", "{\"id\":1,\"id\":2}" }) |args| {
        try expect_error(error.InvalidArguments, scratch.prepare(&request, .get, "/private/:id", args, args));
    }
}

const BindingProbe = struct {
    loopback: bool = false,

    fn start(context: *anyopaque, worker: *const api.modules.WorkerContext) api.modules.ServiceError!void {
        const self: *BindingProbe = @ptrCast(@alignCast(context));
        self.loopback = worker.loopback_only;
        return error.InvalidConfiguration;
    }

    fn stop(_: *anyopaque, _: *const api.modules.WorkerContext) void {}
};

test "MCP transport development policy checks the bound listeners before any worker accepts" {
    for ([_][]const u8{ "127.0.0.1", "0.0.0.0" }, [_]bool{ true, false }) |address, expected| {
        var probe: BindingProbe = .{};
        var app = try api.App(2).init(std.testing.io);
        defer app.deinit();
        try app.provide(.{ .name = "probe", .context = &probe, .start = BindingProbe.start, .stop = BindingProbe.stop });
        try app.listen(address, 0);
        try expect_error(error.InvalidConfiguration, app.run());
        try std.testing.expectEqual(expected, probe.loopback);
    }
}

test "MCP transport canonicalizes JSON integer captures and preserves string spelling" {
    var storage: http.Synthetic = undefined;
    for ([_][]const u8{ "3e0", "3e+0", "3.0", "0.03e2", "30e-1" }) |value| {
        var buf: [64]u8 = undefined;
        const raw = try std.fmt.bufPrint(&buf, "{{\"id\":{s}}}", .{value});
        const req = try storage.prepare(&.{}, .get, "/p/:id", raw, raw);
        try expect_string("/p/3", req.target);
    }
    const req = try storage.prepare(&.{}, .get, "/p/:id", "{\"id\":\"3.0\"}", "");
    try expect_string("/p/3.0", req.target);
}

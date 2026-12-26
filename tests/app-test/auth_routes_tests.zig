//! Loopback correctness fixture for the production-stack auth routes.
const std = @import("std");
const support = @import("test_support");
const auth_routes = @import("auth_routes");
const vectors = @import("../support/jwt_vectors.zig");
const uz = support.public_api;

const Secrets = struct {
    const signing_key: [32]u8 = @splat(0x23);
    const session_key: uz.sessions.Key = .{ .id = 1, .material = @splat(0x54) };

    fn now(_: *anyopaque) i64 {
        return 100;
    }

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const next: *u64 = @ptrCast(@alignCast(context));
        defer next.* += 1;
        return next.*;
    }
};

fn make_bearer(out: []u8, comptime subject: []const u8) []const u8 {
    const payload = "{\"iss\":\"fixture\",\"aud\":\"production-stack\",\"sub\":\"" ++ subject ++ "\",\"exp\":200}";
    const prefix = "Bearer ";
    @memcpy(out[0..prefix.len], prefix);
    const token = vectors.sign_hs256(out[prefix.len..], &Secrets.signing_key, "{\"alg\":\"HS256\"}", payload);
    return out[0 .. prefix.len + token.len];
}

const Run = struct {
    app: *auth_routes.App,
    failure: ?anyerror = null,

    fn run(self: *Run) void {
        self.app.run() catch |err| {
            self.failure = err;
        };
    }
};

fn fetch(storage: *uz.client.FetchStorage, port: u16, method: uz.client.Method, path: []const u8, headers: []const uz.client.Header) !uz.client.ResponseView {
    const result = try uz.client.fetch_blocking(std.testing.io, .{
        .host = "127.0.0.1",
        .authority = "localhost",
        .method = method,
        .path = path,
        .headers = headers,
    }, .{ .port = port, .tls = .{ .verify = false }, .read_timeout_ms = 2000 }, storage);
    return switch (result) {
        .response => |response| response,
        .failure => error.FetchFailed,
    };
}

fn field(response: uz.client.ResponseView, name: []const u8) ![]const u8 {
    for (response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return error.MissingHeader;
}

fn expect_challenge(view: uz.client.ResponseView, expected: []const u8) !void {
    try std.testing.expectEqual(401, view.status);
    try std.testing.expectEqualStrings("no-store", try field(view, "cache-control"));
    try std.testing.expectEqualStrings(expected, try field(view, "www-authenticate"));
    try std.testing.expectError(error.MissingHeader, field(view, "set-cookie"));
    try std.testing.expectEqual(0, view.body.len);
    for (view.headers) |header| try std.testing.expect(std.mem.indexOf(u8, header.value, "refused-marker") == null);
}

fn check_bearer_challenges(port: u16, storage: *uz.client.FetchStorage, valid: uz.client.Header) !void {
    const challenge = "Bearer realm=\"uwz\"";
    const invalid = challenge ++ ", error=\"invalid_token\"";
    const refused: uz.client.Header = .{ .name = "Authorization", .value = "Bearer refused-marker" };
    try expect_challenge(try fetch(storage, port, .get, "/bearer", &.{}), challenge);
    try expect_challenge(try fetch(storage, port, .post, "/login", &.{}), challenge);
    try expect_challenge(try fetch(storage, port, .get, "/bearer", &.{refused}), invalid);
    try expect_challenge(try fetch(storage, port, .post, "/login", &.{refused}), invalid);
    try expect_challenge(try fetch(storage, port, .post, "/login", &.{ valid, refused }), challenge);
    var buffer: [320]u8 = undefined;
    const spaced = try std.fmt.bufPrint(&buffer, "beAREr   {s}", .{valid.value["Bearer ".len..]});
    const accepted = try fetch(storage, port, .get, "/bearer", &.{.{ .name = "Authorization", .value = spaced }});
    try std.testing.expectEqual(200, accepted.status);
    try std.testing.expectError(error.MissingHeader, field(accepted, "www-authenticate"));
    const disabled = try fetch(storage, port, .get, "/jwks-bearer", &.{valid});
    try std.testing.expectEqual(503, disabled.status);
    try std.testing.expectEqualStrings("no-store", try field(disabled, "cache-control"));
    try std.testing.expectError(error.MissingHeader, field(disabled, "www-authenticate"));
}

test "auth routes handle bearer login, session CSRF and logout over loopback" {
    var next_epoch: u64 = 1;
    const clock: uz.sessions.Clock = .{ .context = &next_epoch, .now = Secrets.now };
    var keys = [_]uz.jwt.Key{.{ .material = try uz.jwt.hs256_key(&Secrets.signing_key) }};
    defer keys[0].material.clear();
    var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    var app = try auth_routes.App.init_configured(std.testing.io, allocations.allocator(), .{ .max_connections = 16 });
    defer app.deinit();
    app.tls_ctx = try support.tls.TlsContext.init_ephemeral(.{});
    var routes: auth_routes.Routes = .{ .keys = &keys, .issuer = "fixture", .audience = "production-stack", .clock = clock };
    try routes.configure(&app, .{
        .active_key = &Secrets.session_key,
        .nonce_source = .{ .context = &next_epoch, .reserve = Secrets.reserve },
        .clock = clock,
        .audience = "production-stack",
    });
    try app.listen("127.0.0.1", 0);
    app.cluster_wakeup = try support.xev.Async.init();
    const port = try support.tcp.listener_port(&app.listeners[0]);
    var run: Run = .{ .app = &app };
    {
        const thread = try std.Thread.spawn(.{}, Run.run, .{&run});
        defer {
            app.request_shutdown();
            thread.join();
        }
        try check_auth_requests(port);
    }
    if (run.failure) |err| return err;
    // The server's Zig allocator supplies only the startup slab.
    try std.testing.expectEqual(1, allocations.allocations);
    try std.testing.expectEqual(0, allocations.resize_index);
    try std.testing.expect(!allocations.has_induced_failure);
}

fn check_auth_requests(port: u16) !void {
    var storage: uz.client.FetchStorage = .{};
    try std.testing.expectEqual(@as(u16, 401), (try fetch(&storage, port, .get, "/session", &.{})).status);
    var bearer_storage: [256]u8 = undefined;
    const bearer = [_]uz.client.Header{.{ .name = "Authorization", .value = make_bearer(&bearer_storage, "test-user") }};
    try check_bearer_challenges(port, &storage, bearer[0]);
    const bearer_result = try fetch(&storage, port, .get, "/bearer", &bearer);
    try std.testing.expectEqual(@as(u16, 200), bearer_result.status);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", try field(bearer_result, "content-type"));
    try std.testing.expectEqualStrings("nosniff", try field(bearer_result, "x-content-type-options"));
    try std.testing.expectEqualStrings("test-user", bearer_result.body);

    const login = try fetch(&storage, port, .post, "/login", &bearer);
    try std.testing.expectEqual(@as(u16, 204), login.status);
    const set_cookie = try field(login, "set-cookie");
    try std.testing.expect(std.mem.indexOf(u8, set_cookie, "Secure") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_cookie, "HttpOnly") != null);
    const pair = set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?];
    var cookie: uz.sessions.CookieBuffer = undefined;
    @memcpy(cookie[0..pair.len], pair);
    const session_header: uz.client.Header = .{ .name = "Cookie", .value = cookie[0..pair.len] };
    const protected = try fetch(&storage, port, .get, "/session", &.{session_header});
    try std.testing.expectEqual(@as(u16, 200), protected.status);
    var csrf: uz.sessions.CsrfBuffer = undefined;
    try std.testing.expectEqual(csrf.len, protected.body.len);
    @memcpy(&csrf, protected.body);
    try std.testing.expectEqual(@as(u16, 401), (try fetch(&storage, port, .post, "/logout", &.{session_header})).status);
    const logout = try fetch(&storage, port, .post, "/logout", &.{ session_header, .{ .name = "X-CSRF-Token", .value = &csrf } });
    try std.testing.expectEqual(@as(u16, 204), logout.status);
    try std.testing.expect(std.mem.indexOf(u8, try field(logout, "set-cookie"), "Max-Age=0") != null);
    try std.testing.expectEqual(@as(u16, 200), (try fetch(&storage, port, .get, "/session", &.{session_header})).status);
    try check_login_limit(port, &storage, session_header, &csrf);
}

fn check_login_limit(port: u16, storage: *uz.client.FetchStorage, original: uz.client.Header, csrf: []const u8) !void {
    const subject: [uz.sessions.max_payload_bytes + 1]u8 = @splat('s');
    var buffer: [1024]u8 = undefined;
    const at_limit = make_bearer(&buffer, subject[0..uz.sessions.max_payload_bytes]);
    const accepted = try fetch(storage, port, .post, "/login", &.{.{ .name = "Authorization", .value = at_limit }});
    try std.testing.expectEqual(204, accepted.status);
    const set_cookie = try field(accepted, "set-cookie");
    const pair = set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?];
    try check_parallel_sessions(port, original, .{ .name = "Cookie", .value = pair }, csrf);

    const over = make_bearer(&buffer, &subject);
    const headers = [_]uz.client.Header{.{ .name = "Authorization", .value = over }};
    const bearer = try fetch(storage, port, .get, "/bearer", &headers);
    try std.testing.expectEqual(200, bearer.status);
    try std.testing.expectEqualStrings(&subject, bearer.body);
    const rejected = try fetch(storage, port, .post, "/login", &headers);
    try expect_challenge(rejected, "Bearer realm=\"uwz\", error=\"invalid_token\"");
}

fn check_parallel_sessions(port: u16, first: uz.client.Header, second: uz.client.Header, csrf: []const u8) !void {
    var left: uz.client.FetchStorage = .{};
    var right: uz.client.FetchStorage = .{};
    const io = std.testing.io;
    const headers = [_]uz.client.Header{first};
    var pending = try io.concurrent(fetch, .{ &left, port, .get, "/session", &headers });
    const second_result = fetch(&right, port, .get, "/session", &.{second});
    const original = try pending.await(io);
    const other = try second_result;
    try std.testing.expectEqual(200, original.status);
    try std.testing.expectEqual(200, other.status);
    try std.testing.expectEqualStrings(csrf, original.body);
    try std.testing.expectEqual(csrf.len, other.body.len);
    try std.testing.expect(!std.mem.eql(u8, csrf, other.body));
    const mismatch = try fetch(&left, port, .post, "/logout", &.{ first, .{ .name = "X-CSRF-Token", .value = other.body } });
    try std.testing.expectEqual(401, mismatch.status);
    try std.testing.expectError(error.MissingHeader, field(mismatch, "set-cookie"));
}

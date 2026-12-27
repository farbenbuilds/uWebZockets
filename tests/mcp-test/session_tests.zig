const std = @import("std");
const testing = std.testing;
const api = @import("test_support").public_api;
const sessions = api.mcp.sessions;
const security = api.mcp.security;

const version = "2025-11-25";
const origin = "https://client.example";

test "MCP session copies the principal and binds the opaque ID to it until the deadline" {
    var table: sessions.Table = .{};
    var principal = "alice".*;
    const first = try sessions.create(&table, @splat(0xab), &principal, version, 9, 10);
    @memset(&principal, 'x');
    const slot = &table.slots[first.index];
    try testing.expectEqualStrings("abababababababababababababababab", &slot.id);
    try testing.expectEqualStrings(version, slot.version);
    try testing.expect(!slot.initialized);
    try testing.expectEqual(first, sessions.lookup(&table, &slot.id, "alice", 18).?);
    try testing.expect(sessions.lookup(&table, &slot.id, "bob", 18) == null);
    try testing.expect(sessions.lookup(&table, &slot.id, &principal, 18) == null);
    try testing.expect(sessions.lookup(&table, slot.id[0..31], "alice", 18) == null);
    try testing.expect(sessions.lookup(&table, &slot.id, "alice", 19) == null);
    try testing.expect(sessions.expired(&table, 18) == null);
    try testing.expectEqual(first, sessions.expired(&table, 19).?);
    try testing.expect(sessions.current(&table, first));
    try testing.expectError(error.DuplicateId, sessions.create(
        &table,
        @splat(0xab),
        "bob",
        version,
        20,
        10,
    ));
}

test "MCP session rejects malformed principals and unrepresentable deadlines" {
    var table: sessions.Table = .{};
    const oversized: [65]u8 = @splat('b');
    for ([_][]const u8{ "", &oversized, "a\r\nb", "a b", "\"alice\"" }) |principal| {
        try testing.expectError(error.InvalidPrincipal, sessions.create(
            &table,
            @splat(1),
            principal,
            version,
            0,
            1,
        ));
        try testing.expect(!sessions.consume_principal(&table, .{}, principal, 0));
    }
    try testing.expectError(error.InvalidTtl, sessions.create(
        &table,
        @splat(1),
        "a",
        version,
        0,
        0,
    ));
    try testing.expectError(error.InvalidTtl, sessions.create(
        &table,
        @splat(1),
        "a",
        version,
        std.math.maxInt(u64),
        1,
    ));
    try testing.expect(sessions.expired(&table, std.math.maxInt(u64)) == null);
}

test "MCP session expiry cannot recycle slots until explicit generation-checked teardown" {
    var table: sessions.Table = .{};
    for (0..sessions.capacity) |i| {
        _ = try sessions.create(&table, @splat(@intCast(i)), "a", version, 0, i + 1);
    }
    try testing.expectError(error.Full, sessions.create(
        &table,
        @splat(255),
        "b",
        version,
        1,
        10,
    ));
    const expired = sessions.expired(&table, 1).?;
    table.slots[expired.index].initialized = true;
    try testing.expect(sessions.remove(&table, expired));
    try testing.expect(!sessions.remove(&table, expired));
    const replacement = try sessions.create(&table, @splat(255), "b", version, 1, 10);
    try testing.expectEqual(expired.index, replacement.index);
    try testing.expect(!table.slots[replacement.index].initialized);
    try testing.expect(!sessions.current(&table, expired));
    try testing.expect(!sessions.remove(&table, expired));
    try testing.expect(sessions.current(&table, replacement));
    try testing.expect(!sessions.remove(&table, .{ .index = sessions.capacity, .generation = 1 }));
    for (0..sessions.capacity) |_| {
        try testing.expect(sessions.remove(&table, sessions.expired(&table, 100).?));
    }
    try testing.expect(sessions.expired(&table, 100) == null);
}

test "MCP session exhausted generations retire without hiding later duplicate IDs" {
    var table: sessions.Table = .{};
    table.slots[0].generation = std.math.maxInt(u64) - 1;
    const last = try sessions.create(&table, @splat(1), "a", version, 0, 2);
    try testing.expectEqual(std.math.maxInt(u64), last.generation);
    try testing.expect(sessions.remove(&table, last));
    const next = try sessions.create(&table, @splat(2), "b", version, 0, 2);
    try testing.expect(next.index != last.index);
    const later = try sessions.create(&table, @splat(3), "c", version, 0, 2);
    try testing.expect(sessions.remove(&table, next));
    const duplicate = sessions.create(&table, @splat(3), "d", version, 1, 2);
    try testing.expectError(error.DuplicateId, duplicate);
    try testing.expect(sessions.current(&table, later));
}

test "MCP session rate limits survive session churn and reject principal table overflow" {
    var table: sessions.Table = .{};
    const rates: sessions.RateLimits = .{ .window_ms = 10, .per_principal = 2, .per_session = 1 };
    try testing.expect(sessions.valid_rates(rates));
    try testing.expect(!sessions.valid_rates(.{ .window_ms = 0 }));
    try testing.expect(!sessions.consume_principal(&table, .{ .window_ms = 0 }, "a", 0));
    var principal = "a".*;
    try testing.expect(sessions.consume_principal(&table, rates, &principal, 10));
    const first = try sessions.create(&table, @splat(1), "a", version, 10, 100);
    try testing.expect(sessions.consume_session(&table, rates, first, 10));
    try testing.expect(!sessions.consume_session(&table, rates, first, 11));
    try testing.expect(sessions.remove(&table, first));
    const second = try sessions.create(&table, @splat(2), "a", version, 11, 100);
    try testing.expect(!sessions.consume_session(&table, rates, first, 11));
    try testing.expect(sessions.consume_session(&table, rates, second, 11));
    for (1..sessions.capacity) |i| {
        principal[0] = @intCast('a' + i);
        try testing.expect(sessions.consume_principal(&table, rates, &principal, 13));
    }
    try testing.expect(sessions.consume_principal(&table, rates, "a", 14));
    try testing.expect(!sessions.consume_principal(&table, rates, "new", 19));
    try testing.expect(!sessions.consume_principal(&table, rates, "a", 19));
    try testing.expect(!sessions.consume_principal(&table, rates, "a", 9));
    try testing.expect(sessions.consume_principal(&table, rates, "new", 20));
    try testing.expect(sessions.consume_session(&table, rates, second, 21));
    try testing.expect(!sessions.consume_session(&table, rates, second, 111));
}

test "MCP session tool limits are per registered tool and stricter for destructive calls" {
    var table: sessions.Table = .{};
    const rates: sessions.RateLimits = .{
        .window_ms = 10,
        .per_tool = 2,
        .per_destructive_tool = 1,
    };
    try testing.expect(sessions.consume_tool(&table, rates, 0, true, 0));
    try testing.expect(!sessions.consume_tool(&table, rates, 0, true, 1));
    try testing.expect(sessions.consume_tool(&table, rates, 1, false, 1));
    try testing.expect(sessions.consume_tool(&table, rates, 1, false, 2));
    try testing.expect(!sessions.consume_tool(&table, rates, 1, false, 3));
    try testing.expect(!sessions.consume_tool(&table, rates, sessions.max_tools, false, 4));
    try testing.expect(sessions.consume_tool(&table, rates, 0, true, 10));
}

fn identity(context: ?*anyopaque, _: *const api.Request) ?security.Identity {
    const value: *const security.Identity = @ptrCast(@alignCast(context orelse return null));
    return value.*;
}

fn verify_csrf(context: ?*anyopaque, _: *const api.Request, token: []const u8) bool {
    return context != null and std.mem.eql(u8, token, "csrf-value");
}

test "MCP session policy requires authentication except in explicit development mode" {
    var request: api.Request = .{};
    try testing.expectError(error.Unauthorized, security.authorize(.{}, &request));
    const dev: security.Policy = .{ .unauthenticated_loopback_development = true };
    try testing.expectEqual(.development, (try security.authorize(dev, &request)).scheme);
    var policy: security.Policy = .{ .authenticate = identity };
    try testing.expectError(error.Unauthorized, security.authorize(policy, &request));
    var user: security.Identity = .{ .principal = "user:1", .scheme = .mtls };
    policy.context = &user;
    try testing.expectEqualStrings("user:1", (try security.authorize(policy, &request)).principal);
    user.scheme = .development;
    try testing.expectError(error.Unauthorized, security.authorize(policy, &request));
    user.scheme = .bearer;
    try testing.expectError(error.Unauthorized, security.authorize(policy, &request));
    try request.add_header("Authorization", "Bearer a_b.c-d~e+f/g==");
    try testing.expectEqual(.bearer, (try security.authorize(policy, &request)).scheme);
    user.principal = "secret\nlog";
    try testing.expectError(error.Unauthorized, security.authorize(policy, &request));
    policy.unauthenticated_loopback_development = true;
    try testing.expect(!security.valid_policy(policy));
    try testing.expectError(error.Unauthorized, security.authorize(policy, &request));
}

test "MCP session policy verifies a separate CSRF token on every cookie request" {
    var user: security.Identity = .{ .principal = "alice", .scheme = .cookie };
    var policy: security.Policy = .{ .context = &user, .authenticate = identity };
    var request: api.Request = .{};
    try testing.expectError(error.Unauthorized, security.authorize(policy, &request));
    try request.add_header("Cookie", "theme=red; session_id=a");
    try request.add_header("Mcp-Session-Id", "csrf-value");
    try testing.expectError(error.Forbidden, security.authorize(policy, &request));
    try request.add_header("x-csrf-token", "csrf-value");
    try testing.expectError(error.Forbidden, security.authorize(policy, &request));
    policy.verify_csrf = verify_csrf;
    try testing.expectEqual(.cookie, (try security.authorize(policy, &request)).scheme);
    request.header_values[2] = "unrelated";
    try testing.expectError(error.Forbidden, security.authorize(policy, &request));
}

test "MCP session browser requests require an exact allowed Origin even in development" {
    var request: api.Request = .{};
    try request.add_header("Sec-Fetch-Site", "same-origin");
    const policy: security.Policy = .{
        .allowed_origins = &.{origin},
        .unauthenticated_loopback_development = true,
    };
    try testing.expect(security.valid_policy(policy));
    try testing.expectError(error.Forbidden, security.authorize(policy, &request));
    try request.add_header("Origin", origin);
    _ = try security.authorize(policy, &request);
    request.header_values[1] = origin ++ ".unexpected";
    try testing.expectError(error.Forbidden, security.authorize(policy, &request));
    for ([_][]const u8{ "null", "*", "file://test", origin ++ "/path", "https://a@b" }) |bad| {
        try testing.expect(!security.valid_policy(.{ .allowed_origins = &.{bad} }));
    }
}

test "MCP session origins accept literal addresses and reject ambiguous authorities" {
    const policy: security.Policy = .{
        .allowed_origins = &.{ "https://[::1]:8443", "http://127.0.0.1:8080" },
        .unauthenticated_loopback_development = true,
    };
    try testing.expect(security.valid_policy(policy));
    var request: api.Request = .{};
    try request.add_header("origin", policy.allowed_origins[0]);
    for (policy.allowed_origins) |allowed| {
        request.header_values[0] = allowed;
        _ = try security.authorize(policy, &request);
    }
    for ([_][]const u8{
        "https://[::1]suffix", "https://[::1]:8_443",            "https://[::1]:65536",
        "https://*.example",   "http://127.0.0.1:8080#fragment", "https://localhost?x",
    }) |bad| {
        request.header_values[0] = bad;
        try testing.expectError(error.InvalidHeader, security.authorize(policy, &request));
    }
    request.header_values[0] = "null";
    try testing.expectError(error.Forbidden, security.authorize(policy, &request));
}

test "MCP session policy rejects duplicate fields including spilled header slots" {
    var user: security.Identity = .{ .principal = "alice", .scheme = .bearer };
    const policy: security.Policy = .{
        .context = &user,
        .authenticate = identity,
        .verify_csrf = verify_csrf,
        .allowed_origins = &.{origin},
    };
    const names = [_][]const u8{ "Authorization", "Cookie", "X-CSRF-Token", "Origin" };
    const values = [_][]const u8{ "Bearer token", "id=1", "csrf", origin };
    for (names, values) |name, value| {
        var extra_names: [1][]const u8 = undefined;
        var extra_values: [1][]const u8 = undefined;
        var request: api.Request = .{
            .extra_header_names = &extra_names,
            .extra_header_values = &extra_values,
        };
        try request.add_header(name, value);
        for (1..request.header_names.len) |_| try request.add_header("Extra", "v");
        var lower: [32]u8 = undefined;
        try request.add_header(std.ascii.lowerString(&lower, name), value);
        try testing.expectError(error.InvalidHeader, security.authorize(policy, &request));
    }
}

test "MCP session policy rejects malformed or oversized security fields before callbacks" {
    var user: security.Identity = .{ .principal = "alice", .scheme = .mtls };
    const policy: security.Policy = .{ .context = &user, .authenticate = identity };
    const oversized: [4097]u8 = @splat('a');
    const names = [_][]const u8{
        "Authorization", "Authorization", "Authorization", "Authorization", "X-CSRF-Token",
        "Cookie",        "Cookie",        "Origin",        "Origin",        "X-CSRF-Token",
    };
    const values = [_][]const u8{
        "Bearer ",    "Basic abc", "Bearer a b",            "Bearer a=b", "abc,def",
        "id=a; id=b", "malformed", origin ++ " " ++ origin, &oversized,   &oversized,
    };
    for (names, values) |name, value| {
        var request: api.Request = .{};
        try request.add_header(name, value);
        try testing.expectError(error.InvalidHeader, security.authorize(policy, &request));
    }
    var request: api.Request = .{};
    const header = "Mcp-Session-Id";
    try testing.expect(try security.unique_header(&request, header, 4) == null);
    try request.add_header(header, "abcd");
    try testing.expectEqualStrings("abcd", (try security.unique_header(&request, header, 4)).?);
    try testing.expectError(error.InvalidHeader, security.unique_header(&request, header, 3));
    try request.add_header("mcp-session-id", "abcd");
    try testing.expectError(error.InvalidHeader, security.unique_header(&request, header, 4));
}

test "MCP session optional fields reject blank or non-printable values" {
    const name = "Mcp-Protocol-Version";
    for ([_][]const u8{ "", " ", "   ", "a\tb", "a\nb", "\x7f", "\x80" }) |value| {
        var request: api.Request = .{};
        try request.add_header(name, value);
        try testing.expectError(error.InvalidHeader, security.unique_header(&request, name, 10));
    }
}

test "MCP session accepts the Node SDK's lone CORS mode on authenticated non-cookie requests" {
    var user: security.Identity = .{ .principal = "catalog", .scheme = .bearer };
    const policy = security.Policy{ .context = &user, .authenticate = identity };
    var req: api.Request = .{};
    try req.add_header("Authorization", "Bearer example");
    try req.add_header("Sec-Fetch-Mode", "cors");
    try testing.expectEqual(.bearer, (try security.authorize(policy, &req)).scheme);
    try testing.expectError(error.Forbidden, security.authorize(.{ .unauthenticated_loopback_development = true }, &req));
    for ([_][]const u8{ "Sec-Fetch-Site", "Sec-Fetch-Dest", "Sec-Fetch-User", "Cookie", "Origin" }) |name| {
        var browser = req;
        try browser.add_header(name, if (std.mem.eql(u8, name, "Origin")) origin else "id=1");
        try testing.expectError(error.Forbidden, security.authorize(policy, &browser));
    }
    req.header_values[1] = "navigate";
    try testing.expectError(error.Forbidden, security.authorize(policy, &req));
}

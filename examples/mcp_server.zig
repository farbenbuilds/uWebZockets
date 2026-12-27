//! Run with two independent 64-character secrets in UWZ_MCP_TOKEN and
//! UWZ_MCP_CONFIRM. The second belongs to a trusted approval client only.
const std = @import("std");
const uz = @import("uWebZockets");
const mcp = uz.mcp;
pub const std_options: std.Options = .{ .log_level = .info };

const names = [_][]const u8{ "Mercury", "Venus", "Earth", "Mars", "Jupiter", "Saturn", "Uranus", "Neptune" };
const json = "Content-Type: application/json\r\n";
const planet_id: mcp.schema.Schema = .{ .object = &.{
    .{ .name = "id", .schema = .{ .integer = .{ .minimum = 1, .maximum = names.len } } },
} };

const Catalog = struct {
    present: [names.len]bool = @splat(true),
    approval: *const [64]u8,
    server: *mcp.Server,
};

fn authenticate(context: ?*anyopaque, req: *const uz.Request) ?mcp.security.Identity {
    const auth: *const uz.middleware.Auth = @ptrCast(@alignCast(context orelse return null));
    if (!auth.accepts(req)) return null;
    return .{ .principal = "catalog-demo", .scheme = .bearer };
}

// The approval travels outside the model's tool arguments. A real application
// should consume a one-use decision bound to the principal and operation.
fn approved(catalog: *const Catalog, req: *const uz.Request) bool {
    const value = req.get_unique_header("x-mcp-confirm") orelse return false;
    if (value.len != 64) return false;
    return std.crypto.timing_safe.eql([64]u8, value[0..64].*, catalog.approval.*);
}

fn confirm(
    context: ?*anyopaque,
    user: mcp.security.Identity,
    req: *const uz.Request,
    name: []const u8,
    _: []const u8,
) bool {
    const catalog: *const Catalog = @ptrCast(@alignCast(context orelse return false));
    return user.scheme == .bearer and std.mem.eql(u8, name, "erase") and approved(catalog, req);
}

fn index(req: *const uz.Request) ?usize {
    const id = std.fmt.parseInt(usize, req.get_param("id") orelse return null, 10) catch return null;
    if (id == 0 or id > names.len) return null;
    return id - 1;
}

fn planet(context: *anyopaque, req: *uz.Request, res: *uz.Response) void {
    const catalog: *Catalog = @ptrCast(@alignCast(context));
    const i = index(req) orelse return res.end_best_effort("400 Bad Request", "");
    if (!catalog.present[i]) return res.end_best_effort("404 Not Found", "");
    if (std.mem.eql(u8, req.method, "DELETE")) {
        if (!approved(catalog, req)) return res.end_best_effort("403 Forbidden", "");
        catalog.present[i] = false;
        if (std.mem.allEqual(bool, &catalog.present, false)) catalog.server.notify_tools_changed();
        return res.end_best_effort("204 No Content", "");
    }
    var data: [64]u8 = undefined;
    const body = std.fmt.bufPrint(&data, "{{\"name\":\"{s}\"}}", .{names[i]}) catch
        return res.end_best_effort("500 Internal Server Error", "");
    res.end_with_headers_best_effort("200 OK", json, body);
}

fn visible(context: ?*anyopaque, _: mcp.security.Identity, name: []const u8) bool {
    const catalog: *const Catalog = @ptrCast(@alignCast(context orelse return false));
    return !std.mem.eql(u8, name, "erase") or !std.mem.allEqual(bool, &catalog.present, false);
}

fn wait(req: *uz.Request, token: uz.AsyncResponse) void {
    const ms = std.fmt.parseInt(u32, req.get_param("ms") orelse "", 10) catch 0;
    if (ms == 0 or ms > 30_000) {
        token.complete("400 Bad Request", "") catch return;
        return;
    }
    if (req.mcp) |tool| {
        if (tool.progress) |progress| progress.report(0, ms) catch return;
    }
    token.sleep_complete(ms, "200 OK", json, "{\"done\":true}") catch return;
}

fn secret(value: ?[]const u8) !*const [64]u8 {
    const bytes = value orelse return error.MissingDemoSecret;
    if (bytes.len != 64) return error.InvalidDemoSecret;
    for (bytes) |c| if (!std.ascii.isHex(c)) return error.InvalidDemoSecret;
    return bytes[0..64];
}

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const bearer = try secret(env.get("UWZ_MCP_TOKEN"));
    const approval = try secret(env.get("UWZ_MCP_CONFIRM"));
    if (std.crypto.timing_safe.eql([64]u8, bearer.*, approval.*)) return error.ReusedDemoSecret;
    const port = try std.fmt.parseInt(u16, env.get("UWZ_HTTP_PORT") orelse "3000", 10);
    const ttl = try std.fmt.parseInt(u64, env.get("UWZ_MCP_SESSION_TTL_MS") orelse "60000", 10);
    var auth = uz.middleware.auth(.{ .bearer = &.{.{ .token = bearer }} });
    var server: mcp.Server = .{};
    var catalog = Catalog{ .approval = approval, .server = &server };
    server.config = .{
        .auth = .{ .context = &auth, .authenticate = authenticate },
        .context = &catalog,
        .confirm = confirm,
        .visible = visible,
        .ttl_ms = ttl,
        .timeout_ms = 35_000,
    };
    var app = try uz.App(16).init_configured(init.io, init.gpa, .{
        .max_connections = 16,
        .max_sse_sessions = 16,
        .sse_pending_bytes = 32 * 1024,
        .enable_dev_log = false,
    });
    defer app.deinit();
    _ = try app.use(&auth, uz.middleware.Auth.handler);
    _ = try app.get_context("/planet/:id", &catalog, planet);
    _ = try app.describe(.get, "/planet/:id", &.{
        .operation_id = "planet_lookup",
        .summary = "Look up a planet by number",
        .input_schema = planet_id,
        .output_schema = .{ .object = &.{.{ .name = "name", .schema = .{ .string = .{ .max_length = 16 } } }} },
        .mcp = .{},
    });
    _ = try app.route_async(.get, "/wait/:ms", wait);
    _ = try app.describe(.get, "/wait/:ms", &.{
        .operation_id = "wait",
        .summary = "Wait for a bounded number of milliseconds",
        .input_schema = .{ .object = &.{.{ .name = "ms", .schema = .{ .integer = .{ .minimum = 1, .maximum = 30_000 } } }} },
        .mcp = .{},
    });
    _ = try app.route_context(.delete, "/planet/:id", &catalog, planet);
    _ = try app.describe(.delete, "/planet/:id", &.{
        .operation_id = "erase",
        .summary = "Remove one entry from this in-memory catalog after approval",
        .input_schema = planet_id,
        .mcp = .{ .annotations = .{ .destructive_hint = true } },
    });
    _ = try app.mcp(&server);
    try app.listen("127.0.0.1", port);
    try app.catch_shutdown_signals();
    try app.run();
}

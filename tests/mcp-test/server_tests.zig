const std = @import("std");
const support = @import("test_support");
const api = support.public_api;
const mcp = api.mcp;
const App = api.App(2);
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const contains = std.mem.indexOf;

const init_body =
    \\{"jsonrpc":"2.0","id":"start","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
;
const init_done =
    \\{"jsonrpc":"2.0","method":"notifications/initialized"}
;
const list =
    \\{"jsonrpc":"2.0","id":1,"method":"tools/list"}
;
const call =
    \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"planet_lookup","arguments":{"id":3}}}
;
const change =
    \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"erase"}}
;
const lookup: mcp.Metadata = .{
    .operation_id = "planet_lookup",
    .summary = "Look up a planet",
    .input_schema = .{ .object = &.{.{ .name = "id", .schema = .{ .integer = .{ .minimum = 1, .maximum = 42 } } }} },
    .output_schema = .{ .object = &.{.{ .name = "name", .schema = .{ .string = .{ .max_length = 20 } } }} },
    .mcp = .{},
};

const Reply = struct {
    abort_request: ?*api.Request = null,
    status: []const u8 = "",
    fields: [1024]u8 = undefined,
    data: [mcp.transport.max_response_bytes]u8 = undefined,
    fields_len: usize = 0,
    len: usize = 0,

    fn capture(ctx: *anyopaque, status: []const u8, fields: []const u8, payload: []const u8) !void {
        const self: *Reply = @ptrCast(@alignCast(ctx));
        if (fields.len > self.fields.len or payload.len > self.data.len) return error.BufferOverflow;
        self.status = status;
        if (self.abort_request) |req| {
            support.observe_http.abort(req, "");
            return error.WouldBlock;
        }
        @memcpy(self.fields[0..fields.len], fields);
        @memcpy(self.data[0..payload.len], payload);
        self.fields_len = fields.len;
        self.len = payload.len;
    }

    fn begin(_: *anyopaque, _: []const u8, _: []const u8) !void {
        return error.UnexpectedStream;
    }
    fn write(_: *anyopaque, _: []const u8) !void {
        return error.UnexpectedStream;
    }
    fn finish(_: *anyopaque) !void {
        return error.UnexpectedStream;
    }
    fn body(self: *const Reply) []const u8 {
        return self.data[0..self.len];
    }
};

fn authenticate(_: ?*anyopaque, req: *const api.Request) ?mcp.security.Identity {
    const bearer = req.get_header("authorization") orelse return null;
    if (std.mem.eql(u8, bearer, "Bearer secret")) return .{ .principal = "test", .scheme = .bearer };
    if (std.mem.eql(u8, bearer, "Bearer other")) return .{ .principal = "other", .scheme = .bearer };
    return null;
}

const Fixture = struct {
    app: App = undefined,
    server: mcp.Server = .{ .config = .{ .auth = .{ .authenticate = authenticate } } },
    scheduler: support.timer.Scheduler = undefined,
    reply: Reply = .{},
    auth: []const u8 = "Bearer secret",
    sid: [mcp.sessions.id_length]u8 = undefined,
    active: bool = false,
    middleware_calls: usize = 0,
    calls: usize = 0,
    block: bool = false,
    confirmed: bool = false,
    reject_output: bool = false,
    observation: ?*const support.observe_http.Worker = null,
    dropped: bool = false,
    stop_in_middleware: bool = false,
    stop_in_handler: bool = false,
    audits: usize = 0,
    failure: ?mcp.Failure = null,
    principal_stable: bool = false,

    fn audit(ctx: ?*anyopaque, entry: mcp.Audit) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx.?));
        self.failure = entry.failure;
        self.dropped = entry.status == .dropped and entry.request_id == 1 and
            std.mem.eql(u8, entry.tool, "planet_lookup") and std.mem.eql(u8, entry.principal, "test");
    }

    fn init(self: *Fixture) !void {
        // Select libxev's worker backend before constructing its timer.
        self.app = try App.init(std.testing.io);
        errdefer self.app.deinit();
        self.scheduler = try support.timer.Scheduler.init(std.testing.io);
        errdefer self.scheduler.deinit();
        _ = try self.app.use(self, policy);
        _ = try self.app.route_context(.get, "/planet/:id", self, planet);
        _ = try self.app.describe(.get, "/planet/:id", &lookup);
        _ = try self.app.delete("/erase", erase);
        _ = try self.app.describe(.delete, "/erase", &.{ .mcp = .{ .annotations = .{ .destructive_hint = false } } });
    }

    fn worker(self: *Fixture) api.modules.WorkerContext {
        return .{
            .worker_index = 0,
            .io = std.testing.io,
            .loop = &self.app.loop,
            .scheduler = &self.scheduler,
            .config = &self.app.worker_config,
            .loopback_only = true,
        };
    }

    fn start(self: *Fixture) !void {
        _ = try self.app.mcp(&self.server);
        try self.app.services.start(&self.worker());
    }

    fn deinit(self: *Fixture) void {
        self.app.services.stop(&self.worker());
        self.scheduler.deinit();
        self.app.deinit();
    }

    fn policy(context: *anyopaque, req: *api.Request, res: *api.Response) api.MiddlewareResult {
        const self: *Fixture = @ptrCast(@alignCast(context));
        if (req.mcp == null) return .continue_dispatch;
        self.middleware_calls += 1;
        if (self.stop_in_middleware) self.app.services.quiesce(0);
        if (!self.block) return .continue_dispatch;
        res.end_best_effort("403 Forbidden", "secret SQL /internal");
        return .stop;
    }

    fn planet(context: *anyopaque, req: *api.Request, res: *api.Response) void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.stop_in_handler) self.app.services.quiesce(0);
        const meta = req.mcp orelse return;
        if (!std.mem.eql(u8, meta.principal, "test") or !std.mem.eql(u8, meta.session_id, &self.sid)) return;
        if (!std.mem.eql(u8, meta.request_id, "2") or !std.mem.eql(u8, meta.tool_name, "planet_lookup")) return;
        if (meta.deadline_ms == 0 or meta.progress != null or req.has_header("Mcp-Session-Id")) return;
        if (!std.mem.eql(u8, req.get_param("id") orelse return, "3") or authenticate(null, req) == null) return;
        if (!std.mem.eql(u8, req.body, "{\"id\":3}")) return;
        res.end_with_headers_best_effort("200 OK", "Content-Type: application/json\r\n", "{\"name\":\"Earth\"}");
    }

    fn erase(_: *api.Request, res: *api.Response) void {
        res.end_best_effort("204 No Content", "");
    }

    fn send(self: *Fixture, method: support.radix.HttpMethod, body: []const u8) !void {
        var req = api.Request{ .method = method.name(), .path = "/mcp", .target = "/mcp", .body = body };
        self.reply = .{ .abort_request = if (self.reject_output) &req else null };
        defer self.reply.abort_request = null;
        req.observation.worker = self.observation;
        if (self.auth.len > 0) try req.add_header("Authorization", self.auth);
        try req.add_header("Content-Type", "application/json");
        try req.add_header("Accept", "application/json, text/event-stream");
        if (self.active) {
            try req.add_header("Mcp-Session-Id", &self.sid);
            try req.add_header("MCP-Protocol-Version", mcp.protocol_version);
        }
        var res = api.Response{ .target = .{ .http3 = .{
            .context = &self.reply,
            .end_fn = Reply.capture,
            .begin_fn = Reply.begin,
            .write_fn = Reply.write,
            .finish_fn = Reply.finish,
        } } };
        const route = self.app.router.match_explicit_request(&req, method) orelse return error.RouteNotFound;
        const handler = (route.handler orelse return error.RouteNotFound).contextual;
        if (self.app.router.run_middleware(&req, &res) != .stop) handler.callback(handler.context, &req, &res);
        try expect(self.reply.status.len > 0);
    }

    fn open(self: *Fixture) !void {
        try self.send(.post, init_body);
        try strings("200 OK", self.reply.status);
        const fields = self.reply.fields[0..self.reply.fields_len];
        const key = "Mcp-Session-Id: ";
        const at = (contains(u8, fields, key) orelse return error.NoSession) + key.len;
        @memcpy(&self.sid, fields[at..][0..self.sid.len]);
        self.active = true;
        try expect(contains(u8, fields, "Cache-Control: no-store") != null);
        try expect(contains(u8, self.reply.body(), "\"capabilities\":{\"tools\":{\"listChanged\":false}") != null);
        try expect(contains(u8, self.reply.body(), "\"id\":\"start\"") != null);
    }

    fn ready(self: *Fixture) !void {
        try self.start();
        try self.open();
        try self.send(.post, init_done);
        try strings("202 Accepted", self.reply.status);
        try strings("", self.reply.body());
    }
};

test "MCP server uses one privileged endpoint with explicit negotiation and principal binding" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.start();
    f.auth = "";
    try f.send(.post, init_body);
    try strings("401 Unauthorized", f.reply.status);
    f.auth = "Bearer secret";
    try f.send(.post, list);
    try strings("400 Bad Request", f.reply.status);
    try f.send(.post,
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"invalid","capabilities":{},"clientInfo":{"name":"client","version":"1"}}}
    );
    try expect(contains(u8, f.reply.body(), "\"code\":-32602") != null);
    try f.open();
    try f.send(.post, list);
    try expect(contains(u8, f.reply.body(), "\"error\"") != null);
    try f.send(.post, init_done);
    try strings("202 Accepted", f.reply.status);
    f.auth = "Bearer other";
    try f.send(.post, list);
    try strings("404 Not Found", f.reply.status);
    f.auth = "Bearer secret";
    try f.send(.post, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":0}");
    try strings("{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":0}", f.reply.body());
    try expect(f.server.alarm.state != .idle);
    try f.send(.delete, "");
    try strings("204 No Content", f.reply.status);
    try expect(f.server.alarm.state == .idle);
    try f.send(.post, list);
    try strings("404 Not Found", f.reply.status);
}

test "MCP server JSON tools share middleware, handler, schema and bounded errors" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.ready();
    try f.send(.post, list);
    const body = f.reply.body();
    try expect(contains(u8, body, "\"tools\":[{\"name\":\"planet_lookup\",\"title\":\"Look up a planet\"") != null);
    try expect(contains(u8, body, "\"outputSchema\":") != null);
    try expect(contains(u8, body, "erase") == null);
    try f.send(.post, call);
    try strings(
        \\{"jsonrpc":"2.0","result":{"content":[{"type":"text","text":"{\"name\":\"Earth\"}"}],"structuredContent":{"name":"Earth"}},"id":2}
    , f.reply.body());
    try equal(1, f.calls);
    f.block = true;
    try f.send(.post, call);
    try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
    try expect(contains(u8, f.reply.body(), "secret") == null);
    // The SDK validates every structuredContent object against the success schema.
    try expect(contains(u8, f.reply.body(), "structuredContent") == null);
    try expect(contains(u8, f.reply.body(), "{\\\"error\\\":\\\"Access denied\\\"}") != null);
    try f.send(.post,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"planet_lookup","arguments":{"id":100}}}
    );
    try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
    try expect(contains(u8, f.reply.body(), "structuredContent") == null);
    try f.send(.post, change);
    try expect(contains(u8, f.reply.body(), "\"code\":-32602") != null);
    try equal(1, f.calls);
    try equal(2, f.middleware_calls);
}

test "MCP server mount validates before mutation and denies loopback bypass on other binds" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.ttl_ms = 0;
    try std.testing.expectError(error.InvalidConfiguration, f.app.mcp(&f.server));
    try equal(0, f.app.services.count);
    f.server.config.ttl_ms = 1000;
    f.server.config.auth = .{ .unauthenticated_loopback_development = true };
    _ = try f.app.mcp(&f.server);
    var w = f.worker();
    w.loopback_only = false;
    try std.testing.expectError(error.InvalidConfiguration, f.app.services.start(&w));
}

fn confirm(ctx: ?*anyopaque, user: mcp.security.Identity, _: *const api.Request, tool: []const u8, args: []const u8) bool {
    const f: *Fixture = @ptrCast(@alignCast(ctx.?));
    return f.confirmed and std.mem.eql(u8, user.principal, "test") and std.mem.eql(u8, tool, "erase") and std.mem.eql(u8, args, "{}");
}

test "MCP server filters by allowlist and requires application approval despite a safe hint" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.context = &f;
    f.server.config.confirm = confirm;
    f.server.config.allowlist = &.{"erase"};
    f.server.config.rates.per_destructive_tool = 2;
    try f.ready();
    try f.send(.post, list);
    try expect(contains(u8, f.reply.body(), "erase") != null);
    try expect(contains(u8, f.reply.body(), "planet_lookup") == null);
    try f.send(.post, call);
    try expect(contains(u8, f.reply.body(), "\"code\":-32602") != null);
    try f.send(.post, change);
    try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
    try equal(0, f.middleware_calls);
    f.confirmed = true;
    try f.send(.post, change);
    try strings("{\"jsonrpc\":\"2.0\",\"result\":{\"content\":[]},\"id\":3}", f.reply.body());
    try equal(1, f.middleware_calls);
    try f.send(.post, change);
    try strings("429 Too Many Requests", f.reply.status);
    try equal(1, f.middleware_calls);
}

fn private_response(req: *api.Request, res: *api.Response) void {
    if (std.mem.eql(u8, req.path, "/private")) {
        return res.end_best_effort("500 Internal Server Error", "secret SQL diagnostic");
    }
    if (std.mem.eql(u8, req.path, "/oversize")) return res.end_best_effort("200 OK", &@as([129]u8, @splat('x')));
    if (std.mem.eql(u8, req.path, "/escaped")) return res.end_best_effort("200 OK", &@as([100]u8, @splat(1)));
    if (std.mem.eql(u8, req.path, "/ambiguous")) {
        const fields = "Content-Type: text/plain\r\nContent-Type: application/json\r\n";
        return res.end_with_headers_best_effort("200 OK", fields, "secret");
    }
    if (std.mem.eql(u8, req.path, "/invalid")) {
        return res.end_with_headers_best_effort("200 OK", "Content-Type: application/json\r\n", "{\"debug\":\"secret\"}");
    }
    if (std.mem.eql(u8, req.path, "/unknown_type")) {
        return res.end_with_headers_best_effort("200 OK", "Content-Type: application/secret\r\n", "secret");
    }
    if (std.mem.eql(u8, req.path, "/bad_json")) {
        return res.end_with_headers_best_effort("200 OK", "Content-Type: application/json\r\n", "{secret}");
    }
    if (std.mem.eql(u8, req.path, "/no_reply")) return;
    res.end_best_effort("200 OK", "secret fallback route");
}

fn invoke(comptime name: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"" ++ name ++ "\"}}";
}

test "MCP server masks diagnostics, schema violations and output overflow, and prevents route substitution" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    _ = try f.app.get("/planet/3", private_response);
    const Case = struct { name: []const u8, failure: mcp.Failure };
    const cases = [_]Case{
        .{ .name = "private", .failure = error.HandlerStatus },
        .{ .name = "oversize", .failure = error.ResultTooLarge },
        .{ .name = "invalid", .failure = error.InvalidOutput },
        .{ .name = "unknown_type", .failure = error.UnsupportedMediaType },
        .{ .name = "bad_json", .failure = error.InvalidPayload },
        .{ .name = "no_reply", .failure = error.IncompleteResponse },
        .{ .name = "escaped", .failure = error.ResponseTooLarge },
        .{ .name = "ambiguous", .failure = error.InvalidHeaders },
    };
    inline for (cases) |case| {
        const name = case.name;
        _ = try f.app.get("/" ++ name, private_response);
        _ = try f.app.describe(.get, "/" ++ name, &.{
            .mcp = .{},
            .output_schema = if (comptime std.mem.eql(u8, name, "invalid")) lookup.output_schema else null,
        });
    }
    f.server.config.limits.result_bytes = 128;
    f.server.config.limits.response_bytes = 512;
    f.server.config.context = &f;
    f.server.config.audit = Fixture.audit;
    try f.ready();
    inline for (cases) |case| {
        try f.send(.post, invoke(case.name));
        try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
        try expect(contains(u8, f.reply.body(), "secret") == null);
        try expect(contains(u8, f.reply.body(), @errorName(case.failure)) == null);
        try equal(@as(?mcp.Failure, case.failure), f.failure);
    }
    try f.send(.post, call);
    try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
    try expect(contains(u8, f.reply.body(), "secret") == null);
    try expect(f.failure == null);
    try equal(0, f.calls);
}

test "MCP server enforces bounded single-message errors and both request budgets" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.rates.per_session = 5;
    f.server.config.limits.argument_bytes = 2;
    try f.ready();
    try f.send(.post, "[]");
    try expect(contains(u8, f.reply.body(), "\"code\":-32600") != null);
    try f.send(.post, "{");
    try expect(contains(u8, f.reply.body(), "\"code\":-32700") != null);
    try f.send(.post, "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"resources/list\"}");
    try expect(contains(u8, f.reply.body(), "\"code\":-32601") != null);
    try f.send(.post, call);
    try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
    try equal(0, f.calls);
    try f.send(.post, list);
    try strings("429 Too Many Requests", f.reply.status);
}

fn respond(req: *api.Request, res: *api.Response) void {
    if (std.mem.eql(u8, req.path, "/bytes")) {
        return res.end_with_headers_best_effort("200 OK", "Content-Type: application/octet-stream\r\n", "\x00\xff");
    }
    if (std.mem.eql(u8, req.path, "/chunks")) {
        res.begin_chunked("200 OK", "Content-Type: text/plain\r\n") catch return;
        res.write_chunk("hu") catch return;
        res.write_chunk("ge") catch return;
        res.end_chunks() catch return;
        return;
    }
    res.end_best_effort("200 OK", "hello");
}

fn rpc_result(rpc: *support.json_rpc.Call) support.json_rpc.HandlerError!void {
    if (rpc.abort_signal == null) return error.InvalidParams;
    try rpc.checkpoint();
    try rpc.result(.{ .number = 42 });
}

fn rpc_failure(_: *support.json_rpc.Call) support.json_rpc.HandlerError!void {
    return error.InternalError;
}

test "MCP server audits a well-formed internal RPC error without exposing the diagnostic" {
    var f: Fixture = .{};
    var service = support.json_rpc.Service{};
    try service.register("answer", rpc_failure);
    try f.init();
    defer f.deinit();
    _ = try f.app.rpc("/answer", &service);
    _ = try f.app.describe(.post, "/answer", &.{ .mcp = .{ .procedure = "answer" } });
    f.server.config.confirm = allow_rpc;
    f.server.config.context = &f;
    f.server.config.audit = Fixture.audit;
    try f.ready();
    try f.send(.post, invoke("answer"));
    try expect(contains(u8, f.reply.body(), "\"isError\":true") != null);
    try expect(contains(u8, f.reply.body(), "RpcFailure") == null);
    try equal(@as(?mcp.Failure, error.RpcFailure), f.failure);
}

test "MCP server handles bounded chunked, text, binary and pinned RPC results" {
    var f: Fixture = .{};
    var service = support.json_rpc.Service{};
    try service.register("answer", rpc_result);
    try f.init();
    defer f.deinit();
    inline for (.{ "/bytes", "/chunks", "/plain" }) |path| {
        _ = try f.app.get(path, respond);
        _ = try f.app.describe(.get, path, &.{ .mcp = .{} });
    }
    _ = try f.app.rpc("/answer", &service);
    _ = try f.app.describe(.post, "/answer", &.{ .mcp = .{ .procedure = "answer" } });
    f.server.config.confirm = allow_rpc;
    try f.ready();
    inline for (.{ "bytes", "chunks", "plain", "answer" }, .{
        "\"blob\":\"AP8=\"",
        "\"structuredContent\":{\"text\":\"huge\"}",
        "\"structuredContent\":{\"text\":\"hello\"}",
        "\"structuredContent\":{\"number\":42}",
    }) |name, fragment| {
        try f.send(.post, invoke(name));
        try expect(contains(u8, f.reply.body(), fragment) != null);
    }
}

fn allow_rpc(_: ?*anyopaque, _: mcp.security.Identity, _: *const api.Request, tool: []const u8, _: []const u8) bool {
    return std.mem.eql(u8, tool, "answer");
}

fn deferred(_: *api.Request, token: api.AsyncResponse) void {
    token.sleep_complete(10, "200 OK", "", "done") catch return;
}

test "MCP server refuses to execute an async tool without a live SSE transport" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    _ = try f.app.route_async(.get, "/deferred", deferred);
    _ = try f.app.describe(.get, "/deferred", &.{ .mcp = .{} });
    try f.ready();
    try f.send(.post, invoke("deferred"));
    try strings("503 Service Unavailable", f.reply.status);
    try equal(0, f.calls);
    try f.send(.post, call);
    try equal(1, f.calls);
    f.app.services.quiesce(0);
    try expect(f.app.services.drained());
    try f.send(.post, list);
    try strings("503 Service Unavailable", f.reply.status);
}

test "MCP server can reuse the HTTP bearer decision without sending a second challenge" {
    const policy = api.middleware.auth(.{ .bearer = &.{.{ .token = "example" }} });
    var req: api.Request = .{};
    try expect(!policy.accepts(&req));
    try req.add_header("Authorization", "Bearer example");
    try expect(policy.accepts(&req));
    try req.add_header("authorization", "Bearer example");
    try expect(!policy.accepts(&req));
}

const CloseProbe = struct {
    fixture: *Fixture,
    woke: bool = false,
    admitted: bool = false,

    fn wake(ctx: *anyopaque, _: u32) void {
        const self: *CloseProbe = @ptrCast(@alignCast(ctx));
        const f = self.fixture;
        self.woke = true;
        self.admitted = mcp.sessions.lookup(&f.server.table, &f.sid, "test", f.scheduler.current_time_ms()) != null;
    }

    fn occupancy(_: *anyopaque, _: u32) usize {
        return 0;
    }

    fn delete_on_close(ctx: *anyopaque, _: u32) void {
        const self: *CloseProbe = @ptrCast(@alignCast(ctx));
        const f = self.fixture;
        if (f.server.channels[0].pending.phase != .idle or self.woke) return;
        self.woke = true;
        f.send(.delete, "") catch return;
        self.admitted = std.mem.eql(u8, "204 No Content", f.reply.status);
    }
};

test "MCP server rechecks session ownership after a timeout wakes a buffered DELETE" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.ready();
    try f.send(.post, call);
    var probe = CloseProbe{ .fixture = &f };
    var pool = try support.sse.Pool.init(std.testing.allocator, 1, 2048);
    defer pool.deinit(std.testing.allocator);
    const sub = try pool.acquire(.{});
    defer sub.slot.release();
    sub.slot.binding = .{
        .context = &probe,
        .wake = CloseProbe.delete_on_close,
        .abort = CloseProbe.delete_on_close,
        .occupancy = CloseProbe.occupancy,
    };
    // Place the prior call exactly at its deadline, ahead of the wheel tick.
    const pending = &f.server.channels[0].pending;
    pending.phase = .running;
    pending.deadline_ms = 0;
    pending.stream = sub;
    try f.send(.post, call);
    try expect(probe.woke and probe.admitted);
    try equal(1, f.calls);
    try strings("404 Not Found", f.reply.status);
    try expect(pending.phase == .idle);
}

test "MCP server retires a session before its GET close wakes a buffered request" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.ready();
    var probe = CloseProbe{ .fixture = &f };
    var pool = try support.sse.Pool.init(std.testing.allocator, 1, 2048);
    defer pool.deinit(std.testing.allocator);
    const sub = try pool.acquire(.{});
    defer sub.slot.release();
    sub.slot.binding = .{ .context = &probe, .wake = CloseProbe.wake, .abort = CloseProbe.wake, .occupancy = CloseProbe.occupancy };
    f.server.channels[0].listener = sub;
    try f.send(.delete, "");
    try expect(probe.woke);
    try expect(!probe.admitted);
}

test "MCP server disconnects a slow GET subscriber without retiring its session" {
    var registry: support.metrics.Registry = .{};
    const worker = support.observe_http.Worker{ .io = std.testing.io, .registry = &registry };
    var f: Fixture = .{ .observation = &worker };
    try f.init();
    defer f.deinit();
    try f.ready();
    // The transport takes no bytes. A single event fits, but two cannot queue.
    var pool = try support.sse.Pool.init(std.testing.allocator, 1, 112);
    defer pool.deinit(std.testing.allocator);
    const sub = try pool.acquire(.{ .overflow = .disconnect });
    defer sub.slot.release();
    f.server.channels[0].listener = sub;
    f.server.notify_tools_changed();
    try expect(sub.slot.pending != 0);
    try expect(!sub.slot.closing);
    const first = sub.slot.pending;
    f.server.notify_tools_changed();
    try expect(sub.slot.closing);
    try expect(f.server.channels[0].listener == null);
    f.server.notify_tools_changed();
    try equal(first, sub.slot.pending);
    if (@import("module_options").metrics) {
        try equal(1, registry.mcp[@backingInt(support.metrics.McpEvent.dropped)]);
    }
    try f.send(.post, list);
    try strings("200 OK", f.reply.status);
}

fn positional(rpc: *support.json_rpc.Call) support.json_rpc.HandlerError!void {
    const raw = rpc.params orelse return error.InvalidParams;
    if (!std.mem.eql(u8, raw, "[1,2]")) return error.InvalidParams;
    try rpc.result(.{ .sum = 3 });
}

test "MCP server unwraps positional arrays for a pinned procedure" {
    var f: Fixture = .{};
    var service = support.json_rpc.Service{};
    try service.register("sum", positional);
    try f.init();
    defer f.deinit();
    _ = try f.app.rpc("/answer", &service);
    _ = try f.app.describe(.post, "/answer", &.{
        .input_schema = .{ .array = &.{ .integer = .{} } },
        .mcp = .{ .procedure = "sum" },
    });
    f.server.config.confirm = allow_rpc;
    try f.ready();
    try f.send(.post,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"answer","arguments":{"input":[1,2]}}}
    );
    try expect(contains(u8, f.reply.body(), "\"structuredContent\":{\"sum\":3}") != null);
}

test "MCP server advertises GET notifications only on transports supporting SSE" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.start();
    try f.open();
    try expect(contains(u8, f.reply.body(), "\"listChanged\":true") == null);
    try f.send(.post, init_done);
    try f.send(.get, "");
    try strings("405 Method Not Allowed", f.reply.status);
    try expect(contains(u8, f.reply.fields[0..f.reply.fields_len], "Allow: POST, DELETE") != null);
}

fn stop_at_callback(ctx: ?*anyopaque) *Fixture {
    const f: *Fixture = @ptrCast(@alignCast(ctx.?));
    f.app.services.quiesce(0);
    return f;
}

fn stop_auth(ctx: ?*anyopaque, req: *const api.Request) ?mcp.security.Identity {
    _ = stop_at_callback(ctx);
    return authenticate(null, req);
}

fn stop_visibility(ctx: ?*anyopaque, _: mcp.security.Identity, _: []const u8) bool {
    _ = stop_at_callback(ctx);
    return true;
}

fn expire_visibility(ctx: ?*anyopaque, _: mcp.security.Identity, _: []const u8) bool {
    const f: *Fixture = @ptrCast(@alignCast(ctx.?));
    f.server.table.slots[0].expires_ms = 0;
    f.server.notify_tools_changed();
    return true;
}

fn stop_confirm(ctx: ?*anyopaque, _: mcp.security.Identity, _: *const api.Request, _: []const u8, _: []const u8) bool {
    _ = stop_at_callback(ctx);
    return true;
}

fn stop_audit(ctx: ?*anyopaque, entry: mcp.Audit) void {
    const f = stop_at_callback(ctx);
    f.audits += 1;
    f.principal_stable = std.mem.eql(u8, entry.principal, "test");
}

test "MCP server shutdown during authentication cannot create a session" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.auth = .{ .context = &f, .authenticate = stop_auth };
    try f.start();
    try f.send(.post, init_body);
    try expect(!f.server.table.slots[0].active);
    try strings("503 Service Unavailable", f.reply.status);
}

test "MCP server shutdown during tool visibility blocks both discovery and dispatch" {
    for ([_][]const u8{ call, list }) |body| {
        var f: Fixture = .{};
        try f.init();
        defer f.deinit();
        f.server.config.context = &f;
        f.server.config.visible = stop_visibility;
        try f.ready();
        try f.send(.post, body);
        try equal(0, f.middleware_calls);
        try strings("503 Service Unavailable", f.reply.status);
    }
}

test "MCP server shutdown during confirmation cannot invoke a destructive tool" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.context = &f;
    f.server.config.confirm = stop_confirm;
    try f.ready();
    try f.send(.post, change);
    try equal(0, f.middleware_calls);
    try strings("503 Service Unavailable", f.reply.status);
}

test "MCP server visibility refresh cannot use a session retired during the callback" {
    for ([_][]const u8{ call, list }) |body| {
        var f: Fixture = .{};
        try f.init();
        defer f.deinit();
        f.server.config.context = &f;
        f.server.config.visible = expire_visibility;
        try f.ready();
        try f.send(.post, body);
        try expect(f.server.running);
        try equal(0, f.middleware_calls);
        try strings("404 Not Found", f.reply.status);
    }
}

test "MCP server shutdown during middleware cancels the pending handler" {
    var f: Fixture = .{ .stop_in_middleware = true };
    try f.init();
    defer f.deinit();
    // A second callback must never see the first one's retired request.
    _ = try f.app.use(&f, Fixture.policy);
    try f.ready();
    try f.send(.post, call);
    try equal(1, f.middleware_calls);
    try equal(0, f.calls);
    try strings("503 Service Unavailable", f.reply.status);
}

test "MCP server shutdown during a synchronous handler still terminates the POST" {
    var f: Fixture = .{ .stop_in_handler = true };
    try f.init();
    defer f.deinit();
    try f.ready();
    try f.send(.post, call);
    try equal(1, f.calls);
    try strings("503 Service Unavailable", f.reply.status);
}

test "MCP server shutdown during audit preserves the principal and records a single outcome" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.context = &f;
    f.server.config.audit = stop_audit;
    try f.ready();
    try f.send(.post, call);
    try equal(1, f.audits);
    try expect(f.principal_stable);
    try strings("200 OK", f.reply.status);
}

test "MCP server records session rollback after a failed write clears the exchange" {
    var registry: support.metrics.Registry = .{};
    const worker = support.observe_http.Worker{ .io = std.testing.io, .registry = &registry };
    var f: Fixture = .{ .observation = &worker, .reject_output = true };
    try f.init();
    defer f.deinit();
    try f.start();
    try f.send(.post, init_body);
    try strings("503 Service Unavailable", f.reply.status);
    try expect(!f.server.table.slots[0].active);
    if (@import("module_options").metrics) {
        try equal(1, registry.mcp[@backingInt(support.metrics.McpEvent.session_opened)]);
        try equal(1, registry.mcp[@backingInt(support.metrics.McpEvent.session_closed)]);
    }
}

test "MCP server records dropped JSON output after a successful handler" {
    var registry: support.metrics.Registry = .{};
    const worker = support.observe_http.Worker{ .io = std.testing.io, .registry = &registry };
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.server.config.context = &f;
    f.server.config.audit = Fixture.audit;
    f.observation = &worker;
    try f.ready();
    f.reject_output = true;
    try f.send(.post, call);
    try equal(1, f.calls);
    try expect(f.dropped);
    if (@import("module_options").metrics) {
        try equal(1, registry.mcp[@backingInt(support.metrics.McpEvent.dropped)]);
    }
}

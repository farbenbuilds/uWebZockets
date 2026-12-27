//! A tools-only Streamable HTTP server. One stable instance belongs to one
//! worker and is registered after all tool descriptions have been attached.
const std = @import("std");
const radix = @import("../router/radix.zig");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const sse = @import("../http/sse.zig");
const service = @import("../modules/service.zig");
const timer = @import("../core/timer.zig");
const TimerNode = @import("../core/timer_wheel.zig").TimerNode;
const observer = @import("../observability/http.zig");
const release = @import("../version.zig");
const registry = @import("registry.zig");
const security = @import("security.zig");
const sessions = @import("sessions.zig");
const wire = @import("wire.zig");
const results = @import("results.zig");
const transport = @import("transport.zig");
const reply = @import("reply.zig");
const observation = @import("observation.zig");
const invocation = @import("invocation.zig");
const log = std.log.scoped(.mcp);

/// Called for both discovery and invocation, in addition to HTTP middleware.
pub const Visible = *const fn (?*anyopaque, security.Identity, []const u8) bool;
/// Approval must be bound to the authenticated caller, tool and operation.
pub const Confirm = *const fn (?*anyopaque, security.Identity, *const Request, []const u8, []const u8) bool;
pub const AuditCallback = *const fn (?*anyopaque, invocation.Audit) void;

/// All borrowed declarations and callback contexts must outlive the worker.
pub const Config = struct {
    path: []const u8 = "/mcp",
    auth: security.Policy = .{},
    limits: transport.Limits = .{},
    rates: sessions.RateLimits = .{},
    ttl_ms: u64 = 30 * 60 * 1000,
    timeout_ms: u64 = 30 * 1000,
    allowlist: ?[]const []const u8 = null,
    context: ?*anyopaque = null,
    visible: ?Visible = null,
    confirm: ?Confirm = null,
    audit: ?AuditCallback = null,

    fn valid(self: *const Config) bool {
        if (self.ttl_ms == 0 or self.timeout_ms == 0 or !self.limits.valid()) return false;
        if (!security.valid_policy(self.auth) or !sessions.valid_rates(self.rates)) return false;
        if (self.path.len == 0 or self.path[0] != '/') return false;
        for (self.path) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "/_.~-", byte) == null) return false;
        }
        return true;
    }

    fn permits(self: *const Config, identity: security.Identity, tool: *const registry.Tool) bool {
        if (tool.destructive() and self.confirm == null) return false;
        if (self.allowlist) |names| {
            for (names) |name| {
                if (std.mem.eql(u8, name, tool.name())) break;
            } else return false;
        }
        const visible = self.visible orelse return true;
        return visible(self.context, identity, tool.name());
    }
};

const Channel = struct {
    listener: ?sse.Session = null,
    worker: ?*const observer.Worker = null,
    pending: invocation.Call = .{},
};

pub const Server = struct {
    config: Config = .{},
    catalog: registry.Registry = .{},
    table: sessions.Table = .{},
    channels: [sessions.capacity]Channel = @splat(.{}),
    router: ?*const radix.Router = null,
    scheduler: ?*timer.Scheduler = null,
    alarm: TimerNode = .{},
    watchdog: timer.FailureWaiter = .{},
    random: std.Random.DefaultCsprng = undefined,
    serial: u64 = 0,
    running: bool = false,

    /// Reserve the three methods together so a failed mount cannot leave a
    /// privileged partial endpoint or a hook referring to an abandoned owner.
    pub fn mount(self: *Server, router: *radix.Router, services: *service.Registry) !void {
        if (self.router != null or !self.config.valid()) return error.InvalidConfiguration;
        const path = self.config.path;
        if (path.len > router.max_route_path_size) return error.InvalidRoutePath;
        if (router.route_records.len - router.route_record_count < 3) return error.RouteCapacityReached;
        if (router.registry_storage.len - router.registry_storage_length < 3 * path.len) {
            return error.RouteStorageCapacityReached;
        }
        for (router.route_records[0..router.route_record_count]) |record| {
            if (std.mem.eql(u8, router.openapi_route(record).path, path)) return error.RouteAlreadyRegistered;
        }
        try self.catalog.build(router);
        if (self.config.allowlist) |names| {
            if (names.len > registry.max_tools) return error.InvalidConfiguration;
            for (names) |name| {
                if (self.catalog.get(name) == null) return error.InvalidConfiguration;
            }
        }
        try services.provide(.{
            .context = self,
            .name = "mcp",
            .start = start,
            .quiesce = quiesce,
            .stop = stop,
            .failed = failed,
        });
        errdefer services.count -= 1;
        // The second and third registrations reuse the same literal node.
        try router.route_context(.post, path, self, handle);
        try router.route_context(.get, path, self, handle);
        try router.route_context(.delete, path, self, handle);
        self.router = router;
    }

    fn start(ctx: *anyopaque, worker: *const service.WorkerContext) service.ServiceError!void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        if (self.config.auth.unauthenticated_loopback_development) {
            if (!worker.loopback_only) return error.InvalidConfiguration;
            log.warn("MCP unauthenticated loopback development mode enabled", .{});
        }
        const scheduler: *timer.Scheduler = @ptrCast(@alignCast(worker.scheduler orelse return error.InvalidConfiguration));
        var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        worker.io.randomSecure(&seed) catch return error.Unexpected;
        self.random = .init(seed);
        if (!scheduler.watch_failure(&self.watchdog, on_failure, self)) return error.Unexpected;
        self.scheduler = scheduler;
        self.running = true;
    }

    fn failed(ctx: *anyopaque) ?service.ServiceError {
        const self: *Server = @ptrCast(@alignCast(ctx));
        const scheduler = self.scheduler orelse return null;
        return if (scheduler.failed) error.Unexpected else null;
    }

    fn on_failure(ctx: *anyopaque) void {
        quiesce(ctx, 0);
    }

    fn quiesce(ctx: *anyopaque, _: u64) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        self.running = false;
        const scheduler = self.scheduler orelse return;
        _ = scheduler.cancel(&self.alarm);
        for (&self.table.slots, 0..) |*slot, index| {
            if (!slot.active or slot.retiring) continue;
            self.retire(.{ .index = index, .generation = slot.generation }, .shutdown, null);
        }
    }

    fn stop(ctx: *anyopaque, _: *const service.WorkerContext) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        quiesce(ctx, 0);
        if (self.scheduler) |scheduler| _ = scheduler.unwatch_failure(&self.watchdog);
        self.scheduler = null;
        std.crypto.secureZero(u8, std.mem.asBytes(&self.random));
    }

    fn retire(
        self: *Server,
        session: sessions.Handle,
        reason: @import("../http/abort.zig").AbortReason,
        exchange: ?*const observer.Exchange,
    ) void {
        const channel = &self.channels[session.index];
        // Cancelling or closing a stream can complete its HTTP exchange inline.
        const source = if (exchange) |active| active.* else observer.Exchange{ .worker = channel.worker };
        self.table.slots[session.index].retiring = true;
        const listener = channel.listener;
        channel.listener = null;
        channel.pending.cancel(reason);
        if (listener) |stream| stream.close();
        observation.record(&source, .session_closed);
        channel.worker = null;
        const removed = sessions.remove(&self.table, session);
        std.debug.assert(removed);
    }

    fn reap(self: *Server, now: u64) void {
        while (sessions.expired(&self.table, now)) |session| self.retire(session, .timeout, null);
    }

    fn tick(ctx: *anyopaque) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        if (!self.running) return;
        const now = self.scheduler.?.current_time_ms();
        self.reap(now);
        for (&self.channels) |*channel| channel.pending.poll(now);
        self.arm();
    }

    fn arm(self: *Server) void {
        if (!self.running) return;
        const scheduler = self.scheduler.?;
        var next: u64 = std.math.maxInt(u64);
        for (&self.table.slots, &self.channels) |*slot, *channel| {
            if (!slot.active or slot.retiring) continue;
            next = @min(next, slot.expires_ms);
            if (channel.pending.phase == .running) next = @min(next, channel.pending.next_deadline());
        }
        if (next == std.math.maxInt(u64)) {
            _ = scheduler.cancel(&self.alarm);
            return;
        }
        self.schedule_wake(next);
    }

    /// A deferred token can request an earlier wake outside MCP dispatch.
    pub fn schedule_wake(self: *Server, deadline_ms: u64) void {
        if (!self.running) return;
        if (self.alarm.state != .idle and self.alarm.deadline_ms <= deadline_ms) return;
        self.scheduler.?.schedule(&self.alarm, deadline_ms, tick, self);
    }

    /// Notify current GET subscribers when application visibility changes.
    /// The caller stays on the owning worker. Lagging clients must reconnect.
    pub fn notify_tools_changed(self: *Server) void {
        if (!self.running) return;
        defer self.arm();
        self.reap(self.scheduler.?.current_time_ms());
        for (&self.channels) |*channel| {
            const listener = channel.listener orelse continue;
            if (reply.send(listener, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}")) continue;
            observation.record(&.{ .worker = channel.worker }, .dropped);
            channel.listener = null;
            listener.close();
        }
    }

    fn handle(ctx: *anyopaque, req: *Request, res: *Response) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        if (!self.running or req.mcp != null) return reply.empty(res, "503 Service Unavailable");
        transport.check(req, self.config.limits) catch |err| return reply.empty(res, switch (err) {
            error.NotAcceptable => "406 Not Acceptable",
            error.MethodNotAllowed => "405 Method Not Allowed",
            error.HeadersTooLarge => "431 Request Header Fields Too Large",
            error.PayloadTooLarge => "413 Content Too Large",
            error.UnsupportedMediaType => "415 Unsupported Media Type",
        });
        const identity = security.authorize(self.config.auth, req) catch |err| return reply.empty(res, switch (err) {
            error.InvalidHeader => "400 Bad Request",
            error.Unauthorized => "401 Unauthorized",
            error.Forbidden => "403 Forbidden",
        });
        if (!self.running) return reply.empty(res, "503 Service Unavailable");
        const now = self.scheduler.?.current_time_ms();
        defer self.arm();
        self.reap(now);
        if (!self.running) return reply.empty(res, "503 Service Unavailable");
        const rates = self.config.rates;
        if (!sessions.consume_principal(&self.table, rates, identity.principal, now)) return limited(req, res);
        const sid = security.unique_header(req, "mcp-session-id", sessions.id_length) catch return bad_request(res);
        if (sid) |id| {
            if (id.len != sessions.id_length) return bad_request(res);
            for (id) |byte| if (!std.ascii.isHex(byte)) return bad_request(res);
        }
        const version = security.unique_header(req, "mcp-protocol-version", 64) catch return bad_request(res);
        if (version) |value| if (wire.negotiated_version(value) == null) return bad_request(res);
        const session = if (sid) |id|
            sessions.lookup(&self.table, id, identity.principal, now) orelse return reply.empty(res, "404 Not Found")
        else
            null;
        if (session) |key| {
            if (version) |value| {
                if (!std.mem.eql(u8, value, self.table.slots[key.index].version)) return bad_request(res);
            }
            if (!sessions.consume_session(&self.table, rates, key, now)) return limited(req, res);
        }
        if (std.mem.eql(u8, req.method, "DELETE")) {
            self.retire(session orelse return bad_request(res), .caller, &req.observation);
            return reply.empty(res, "204 No Content");
        }
        if (std.mem.eql(u8, req.method, "GET")) return self.listen(req, res, session orelse return bad_request(res));
        var scratch: wire.Scratch = .{};
        const msg = wire.parse(req.body, &scratch) catch |err| return parse_failure(res, err, scratch.id);
        if (msg.method == .initialize) {
            if (session != null) return bad_request(res);
            return self.initialize(req, res, identity, msg, now);
        }
        self.dispatch(req, res, identity, session orelse return bad_request(res), msg, now);
    }

    fn initialize(self: *Server, req: *Request, res: *Response, identity: security.Identity, msg: wire.Message, now: u64) void {
        const version = wire.negotiated_version(msg.version) orelse
            return reply.failure(res, msg.id, -32602, "Unsupported protocol version");
        var bytes: [512]u8 = undefined;
        const body = results.initialize(&bytes, msg.id.?, version, "uWebZockets", release.string, reply.supports_events(res)) catch
            return reply.failure(res, msg.id, -32603, "Internal error");
        var entropy: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &entropy);
        self.random.fill(&entropy);
        const key = sessions.create(&self.table, entropy, identity.principal, version, now, self.config.ttl_ms) catch
            return reply.empty(res, "503 Service Unavailable");
        const exchange = req.observation;
        self.channels[key.index].worker = exchange.worker;
        observation.record(&exchange, .session_opened);
        reply.initialized(res, &self.table.slots[key.index].id, body) catch {
            self.retire(key, .connection_closed, &exchange);
            if (!res.is_started()) reply.empty(res, "503 Service Unavailable");
        };
    }

    fn listen(self: *Server, req: *Request, res: *Response, key: sessions.Handle) void {
        if (!self.table.slots[key.index].initialized) return bad_request(res);
        if (!reply.supports_events(res)) {
            return res.end_with_headers_best_effort("405 Method Not Allowed", "Allow: POST, DELETE\r\nCache-Control: no-store\r\n", "");
        }
        const channel = &self.channels[key.index];
        if (channel.listener) |listener| {
            if (listener.is_active()) return reply.empty(res, "409 Conflict");
        }
        const exchange = req.observation;
        const listener = reply.stream(req, res, self.config.limits) orelse return;
        const status = listener.send_comment("connected") catch .disconnected;
        if (status != .queued) {
            observation.record(&exchange, .dropped);
            return listener.close();
        }
        channel.listener = listener;
    }

    fn dispatch(
        self: *Server,
        req: *Request,
        res: *Response,
        identity: security.Identity,
        key: sessions.Handle,
        msg: wire.Message,
        now: u64,
    ) void {
        const slot = &self.table.slots[key.index];
        const pending = &self.channels[key.index].pending;
        if (msg.method == .initialized) slot.initialized = true;
        if (msg.id == null) {
            if (msg.cancel_id) |id| {
                if (pending.matches(id)) pending.cancel(.caller);
            }
            return reply.empty(res, "202 Accepted");
        }
        if (msg.method == .ping) {
            var data: [512]u8 = undefined;
            return reply.json(res, results.ping(&data, msg.id.?) catch return bad_request(res));
        }
        if (!slot.initialized) return reply.failure(res, msg.id, -32002, "Session not initialized");
        if (msg.method == .tools_list) {
            var data: [transport.max_response_bytes]u8 = undefined;
            const body = self.discover(data[0..self.config.limits.response_bytes], identity, key, msg.id.?) catch {
                if (self.session_failure(key)) |status| return reply.empty(res, status);
                return reply.failure(res, msg.id, -32603, "Tool list too large");
            };
            return reply.json(res, body);
        }
        if (msg.method != .tools_call) return reply.failure(res, msg.id, -32601, "Method not found");
        if (pending.phase != .idle) {
            // Closing the old stream may dispatch a buffered DELETE and reuse the slot.
            pending.reap(now);
            if (self.session_failure(key)) |status| return reply.empty(res, status);
            if (pending.phase != .idle) return reply.failure(res, msg.id, -32000, "Tool call already in progress");
        }
        for (self.catalog.items(), 0..) |*tool, index| {
            if (!std.mem.eql(u8, msg.name, tool.name())) continue;
            const permitted = self.config.permits(identity, tool);
            if (self.session_failure(key)) |status| return reply.empty(res, status);
            if (pending.phase != .idle) return reply.failure(res, msg.id, -32000, "Tool call already in progress");
            if (!permitted) break;
            const rates = self.config.rates;
            if (!sessions.consume_tool(&self.table, rates, index, tool.destructive(), now)) return limited(req, res);
            self.serial +%= 1;
            return pending.run(self, key, req, res, identity, tool, msg, now);
        }
        reply.failure(res, msg.id, -32602, "Unknown tool");
    }

    // A policy callback can refresh visibility, reap sessions or quiesce the worker.
    fn session_failure(self: *const Server, key: sessions.Handle) ?[]const u8 {
        if (!self.running) return "503 Service Unavailable";
        if (!sessions.current(&self.table, key) or self.table.slots[key.index].retiring) return "404 Not Found";
        return null;
    }

    fn discover(
        self: *const Server,
        output: []u8,
        identity: security.Identity,
        key: sessions.Handle,
        id: []const u8,
    ) ![]const u8 {
        var writer = std.Io.Writer.fixed(output);
        try writer.writeAll("{\"jsonrpc\":\"2.0\",\"result\":{\"tools\":[");
        var first = true;
        for (self.catalog.items()) |*tool| {
            const permitted = self.config.permits(identity, tool);
            if (self.session_failure(key) != null) return error.SessionUnavailable;
            if (!permitted) continue;
            if (!first) try writer.writeByte(',');
            first = false;
            try tool.write(&writer);
        }
        try writer.writeAll("]},\"id\":");
        try writer.writeAll(id);
        try writer.writeByte('}');
        return writer.buffered();
    }
};

fn limited(req: *const Request, res: *Response) void {
    observation.record(&req.observation, .rate_limited);
    reply.empty(res, "429 Too Many Requests");
}

fn bad_request(res: *Response) void {
    reply.empty(res, "400 Bad Request");
}

fn parse_failure(res: *Response, err: wire.ParseError, id: ?[]const u8) void {
    switch (err) {
        error.ParseError => reply.failure(res, null, -32700, "Parse error"),
        error.InvalidParams => if (id != null)
            reply.failure(res, id, -32602, "Invalid params")
        else
            reply.empty(res, "202 Accepted"),
        error.InvalidRequest => reply.failure(res, null, -32600, "Invalid request"),
        error.BatchNotAllowed => reply.failure(res, null, -32600, "Batch requests disabled"),
    }
}

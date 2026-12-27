//! One in-flight invocation per session. The transport owns the event stream.
//! Deferred routes borrow a stable synthetic request until their token retires.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const deferred = @import("../http/async_response.zig");
const abort = @import("../http/abort.zig");
const sse = @import("../http/sse.zig");
const radix = @import("../router/radix.zig");
const observer = @import("../observability/http.zig");
const Server = @import("server.zig").Server;
const security = @import("security.zig");
const sessions = @import("sessions.zig");
const Tool = @import("registry.zig").Tool;
const context = @import("context.zig");
const capture = @import("capture.zig");
const reply = @import("reply.zig");
const results = @import("results.zig");
const wire = @import("wire.zig");
const transport = @import("transport.zig");
const observation = @import("observation.zig");
const log = std.log.scoped(.mcp);

pub const Outcome = enum { ok, rejected, internal_error, cancelled, timeout, dropped };

/// The numeric request ID is worker-assigned. Client-selected IDs can be secrets.
pub const Audit = struct {
    tool: []const u8,
    principal: []const u8,
    request_id: u64,
    duration_ms: u64,
    status: Outcome,
    failure: ?capture.Failure = null,
};

const Id = struct {
    bytes: [wire.max_id_bytes]u8 = undefined,
    len: usize = 0,

    fn set(self: *Id, value: []const u8) void {
        std.debug.assert(value.len <= self.bytes.len);
        @memcpy(self.bytes[0..value.len], value);
        self.len = value.len;
    }

    fn get(self: *const Id) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Resume = *const fn (*anyopaque) void;
const Callback = struct { context: *anyopaque, resume_fn: Resume };
const Payload = struct {
    token: deferred.AsyncResponse,
    status: []const u8,
    headers: []const u8,
    body: []const u8,
};
const Wake = union(enum) { callback: Callback, payload: Payload };
// A terminal result still owns the slot through audit and token completion.
const Phase = enum { idle, running, finishing };

pub const Call = struct {
    owner: *Server = undefined,
    key: sessions.Handle = undefined,
    tool: *const Tool = undefined,
    worker: ?*const observer.Worker = null,
    child: observation.Child = .{},
    controller: abort.AbortController = .{},
    token: deferred.AsyncResponseState = .{},
    stream: ?sse.Session = null,
    synthetic: transport.Synthetic = undefined,
    retained: transport.Retained = .{},
    meta: context.McpContext = undefined,
    id: Id = .{},
    canonical: Id = .{},
    progress_token: Id = .{},
    last_progress: ?u32 = null,
    total: ?u32 = null,
    serial: u64 = 0,
    start_ms: u64 = 0,
    deadline_ms: u64 = 0,
    wake_ms: u64 = 0,
    wake: ?Wake = null,
    phase: Phase = .idle,

    pub fn run(
        self: *Call,
        server: *Server,
        key: sessions.Handle,
        outer: *const Request,
        res: *Response,
        user: security.Identity,
        tool: *const Tool,
        msg: wire.Message,
        now: u64,
    ) void {
        std.debug.assert(self.phase == .idle);
        self.controller.reset();
        self.owner = server;
        self.key = key;
        self.tool = tool;
        self.worker = outer.observation.worker;
        self.child = observation.begin(outer, tool.name());
        observation.record(&outer.observation, .call);
        self.id.set(msg.id.?);
        self.canonical.set(msg.request_id.?);
        self.progress_token.set(msg.progress_token orelse "");
        self.serial = server.serial;
        self.start_ms = now;
        const slot = &server.table.slots[key.index];
        self.deadline_ms = @min(now +| server.config.timeout_ms, slot.expires_ms);
        self.phase = .running;
        const serial = self.serial;
        if (msg.arguments.len > server.config.limits.argument_bytes) return self.invalid(res);
        const body = tool.arguments(msg.arguments) catch return self.invalid(res);
        var envelope: [transport.max_request_bytes]u8 = undefined;
        const procedure = tool.metadata.mcp.?.procedure;
        // JSON-RPC accepts positional arrays and named objects. Only scalars
        // need to retain MCP's named input wrapper for RPC dispatch.
        const params = if (body.len > 0 and body[0] == '[') body else msg.arguments;
        const payload = if (procedure) |method|
            wire.rpc_request(&envelope, method, params) catch return self.invalid(res)
        else
            body;
        const req = self.synthetic.prepare(outer, tool.method, tool.path, msg.arguments, payload) catch return self.invalid(res);
        const router = server.router.?;
        const route = router.match_explicit_request(req, tool.method) orelse return self.invalid(res);
        if (!std.mem.eql(u8, tool.path, route.template)) return self.invalid(res);
        const handler = route.handler orelse return self.invalid(res);
        if (tool.destructive()) {
            const confirm = server.config.confirm orelse return self.denied(res);
            const approved = confirm(server.config.context, user, outer, tool.name(), msg.arguments);
            if (!self.current(serial)) return reply.empty(res, "503 Service Unavailable");
            if (!approved) return self.denied(res);
        }
        const asynchronous = handler == .asynchronous or handler == .contextual_async;
        if (asynchronous) self.retained.retain(req) catch return self.invalid(res);
        self.meta = .{
            .principal = slot.principal.bytes[0..slot.principal.len],
            .session_id = &slot.id,
            .request_id = self.id.get(),
            .audit_id = self.serial,
            .deadline_ms = self.deadline_ms,
            .tool_name = tool.name(),
            .signal = self.controller.signal(),
            .span = self.child.span,
        };
        req.mcp = &self.meta;
        req.observation.worker = self.worker;
        req.observation.protocol = outer.observation.protocol;
        req.observation.span = self.child.span;
        var sink = capture.Capture{ .limit = server.config.limits.result_bytes, .progress = null };
        var response = sink.response();
        const result = router.run_middleware(req, &response);
        if (!self.current(serial)) return reply.empty(res, "503 Service Unavailable");
        if (result == .stop) {
            return self.respond(res, if (sink.code >= 400) sink.result(tool) else .{ .defined_error = "Access denied" });
        }
        if (asynchronous or msg.progress_token != null) {
            self.stream = reply.stream(outer, res, server.config.limits) orelse return self.finish(.dropped, null);
            if (msg.progress_token != null) {
                self.meta.progress = .{ .owner = self, .generation = self.serial, .publish = publish };
                sink.progress = self.meta.progress;
            }
        }
        switch (handler) {
            .synchronous => |callback| callback(req, &response),
            .contextual => |entry| entry.callback(entry.context, req, &response),
            .asynchronous => |callback| return callback(req, self.arm()),
            .contextual_async => |entry| return entry.callback(entry.context, req, self.arm()),
            .streaming => return self.invalid(res),
        }
        if (self.current(serial)) return self.respond(res, sink.result(tool));
        if (!res.is_started()) reply.empty(res, "503 Service Unavailable");
    }

    fn current(self: *const Call, serial: u64) bool {
        return self.phase == .running and self.serial == serial;
    }

    fn arm(self: *Call) deferred.AsyncResponse {
        return self.token.arm(.{
            .context = self,
            .complete_fn = complete,
            .wake_fn = after_completion,
            .sleep_fn = sleep,
            .sleep_complete_fn = sleep_complete,
        });
    }

    fn park(self: *Call, ms: u64, wake: Wake) void {
        self.wake_ms = self.owner.scheduler.?.current_time_ms() +| @max(ms, 1);
        self.wake = wake;
        self.owner.schedule_wake(@min(self.deadline_ms, self.wake_ms));
    }

    fn sleep(ctx: *anyopaque, ms: u64, user: *anyopaque, resume_fn: Resume) void {
        const self: *Call = @ptrCast(@alignCast(ctx));
        self.park(ms, .{ .callback = .{ .context = user, .resume_fn = resume_fn } });
    }

    fn sleep_complete(
        ctx: *anyopaque,
        ms: u64,
        token: deferred.AsyncResponse,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) void {
        const self: *Call = @ptrCast(@alignCast(ctx));
        // The ordinary AsyncResponse contract requires these slices to outlive the delay.
        self.park(ms, .{ .payload = .{ .token = token, .status = status, .headers = headers, .body = body } });
    }

    fn complete(ctx: *anyopaque, status: []const u8, headers: []const u8, body: []const u8) !void {
        const self: *Call = @ptrCast(@alignCast(ctx));
        if (self.phase != .running) return error.AsyncResponseExpired;
        if (self.owner.scheduler.?.current_time_ms() >= self.deadline_ms) {
            self.cancel(.timeout);
            return error.AsyncResponseExpired;
        }
        self.respond(null, capture.deferred(self.tool, self.owner.config.limits.result_bytes, status, headers, body));
    }

    fn after_completion(ctx: *anyopaque) void {
        const self: *Call = @ptrCast(@alignCast(ctx));
        // The one-shot token has finished writing its own state. A close
        // may now dispatch another request and safely arm a new generation.
        self.release();
    }

    pub fn matches(self: *const Call, id: []const u8) bool {
        return self.phase == .running and std.mem.eql(u8, id, self.canonical.get());
    }

    pub fn next_deadline(self: *const Call) u64 {
        // Check transport liveness even for external producers with no timer.
        const check = self.owner.scheduler.?.current_time_ms() +| 25;
        return @min(self.deadline_ms, check, if (self.wake != null) self.wake_ms else check);
    }

    /// Recheck on admission too. A disconnect can precede the next wheel tick.
    pub fn reap(self: *Call, now: u64) void {
        if (self.phase != .running) return;
        if (now >= self.deadline_ms) return self.cancel(.timeout);
        if (self.stream) |stream| {
            if (!stream.is_active()) return self.cancel(.connection_closed);
        }
    }

    pub fn poll(self: *Call, now: u64) void {
        self.reap(now);
        if (self.phase != .running) return;
        const wake = self.wake orelse return;
        if (now < self.wake_ms) return;
        self.wake = null;
        switch (wake) {
            .callback => |call| call.resume_fn(call.context),
            .payload => |payload| payload.token.complete_with_headers(
                payload.status,
                payload.headers,
                payload.body,
            ) catch {
                if (payload.token.is_pending()) self.cancel(.connection_closed);
            },
        }
    }

    fn publish(ctx: *anyopaque, generation: u64, amount: u32, total: ?u32) context.ProgressError!void {
        const self: *Call = @ptrCast(@alignCast(ctx));
        if (!self.current(generation)) return error.Closed;
        const stream = self.stream orelse return error.Closed;
        if (self.last_progress) |last| {
            if (amount <= last or self.total != total) return error.InvalidProgress;
        }
        var bytes: [512]u8 = undefined;
        const data = results.progress(
            &bytes,
            self.progress_token.get(),
            @floatFromInt(amount),
            if (total) |limit| @floatFromInt(limit) else null,
            null,
        ) catch return error.InvalidProgress;
        if (!reply.send(stream, data)) {
            self.cancel(.connection_closed);
            return error.Backpressure;
        }
        self.total = total;
        self.last_progress = amount;
    }

    fn invalid(self: *Call, res: *Response) void {
        self.respond(res, .{ .defined_error = "Invalid arguments" });
    }

    fn denied(self: *Call, res: *Response) void {
        self.respond(res, .{ .defined_error = "Confirmation required" });
    }

    fn encode(self: *const Call, out: []u8, value: results.Value) results.WriteError![]const u8 {
        const id = self.id.get();
        if (self.tool.metadata.output_schema != null) {
            if (value == .internal_error) return results.schema_error(out, id, "Internal error");
            if (value == .defined_error) return results.schema_error(out, id, value.defined_error);
        }
        return results.call(out, id, value);
    }

    fn respond(self: *Call, response: ?*Response, captured: capture.Failure!results.Value) void {
        self.phase = .finishing;
        var failure: ?capture.Failure = null;
        const value: results.Value = captured catch |err| blk: {
            failure = err;
            break :blk .internal_error;
        };
        var status: Outcome = switch (value) {
            .defined_error => .rejected,
            .internal_error => .internal_error,
            else => .ok,
        };
        var storage: [transport.max_response_bytes]u8 = undefined;
        const limits = self.owner.config.limits;
        // Account for the SSE prefix and terminal blank line in the event budget.
        const cap = if (self.stream) |stream|
            @min(limits.response_bytes, stream.record_capacity() -| "data: \n\n".len)
        else
            limits.response_bytes;
        // Only a closed or retired stream can lose its minimum event budget.
        if (cap == 0) return self.finish(.dropped, failure);
        const out = storage[0..cap];
        const data = self.encode(out, value) catch |err| blk: {
            status = .internal_error;
            failure = switch (err) {
                error.InvalidResult => error.InvalidPayload,
                error.WriteFailed => error.ResponseTooLarge,
            };
            break :blk self.encode(out, .internal_error) catch return self.finish(.dropped, failure);
        };
        if (self.stream) |stream| {
            if (!reply.send(stream, data)) status = .dropped;
            return self.finish(status, failure);
        }
        // Ending a response can synchronously export its parent HTTP span.
        observation.finish(self.child, status != .ok);
        reply.json(response.?, data);
        self.retire(if (response.?.is_complete()) status else .dropped, failure);
    }

    pub fn cancel(self: *Call, reason: abort.AbortReason) void {
        if (self.phase != .running) return;
        self.phase = .finishing;
        _ = self.controller.abort(reason);
        if (self.token.state != .completing) self.token.cancel();
        var status: Outcome = if (reason == .timeout) .timeout else .cancelled;
        if (reason == .connection_closed) status = .dropped;
        if (self.stream) |stream| {
            var bytes: [512]u8 = undefined;
            const data = results.failure(&bytes, self.id.get(), -32800, "Request cancelled") catch return self.finish(.dropped, null);
            if (!reply.send(stream, data)) status = .dropped;
        }
        self.finish(status, null);
    }

    fn release(self: *Call) void {
        const stream = self.stream;
        self.stream = null;
        self.retained.clear();
        self.phase = .idle;
        // A pipelined HTTP/1 request may reuse this entire slot inside close.
        if (stream) |session| session.close();
    }

    fn finish(self: *Call, status: Outcome, failure: ?capture.Failure) void {
        self.phase = .finishing;
        observation.finish(self.child, status != .ok);
        self.retire(status, failure);
    }

    fn retire(self: *Call, status: Outcome, failure: ?capture.Failure) void {
        defer if (self.token.state != .completing) self.release();
        self.wake = null;
        self.last_progress = null;
        self.total = null;
        const exchange = observer.Exchange{ .worker = self.worker, .span = self.child.span };
        if (status != .ok) observation.record(&exchange, .failed);
        if (status == .cancelled or status == .timeout) observation.record(&exchange, .cancelled);
        if (status == .dropped) observation.record(&exchange, .dropped);
        // The audit callback can synchronously clear the session during shutdown.
        const principal = self.owner.table.slots[self.key.index].principal;
        const audit = Audit{
            .tool = self.tool.name(),
            .principal = principal.bytes[0..principal.len],
            .request_id = self.serial,
            .duration_ms = self.owner.scheduler.?.current_time_ms() -| self.start_ms,
            .status = status,
            .failure = failure,
        };
        if (self.owner.config.audit) |callback| return callback(self.owner.config.context, audit);
        log.info("tool={s} principal={s} status={s} duration_ms={d} request_id={d} failure={s}", .{
            audit.tool,
            audit.principal,
            @tagName(status),
            audit.duration_ms,
            audit.request_id,
            if (failure) |err| @errorName(err) else "none",
        });
    }
};

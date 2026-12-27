//! MCP borrows the HTTP worker without counting another HTTP exchange.
const options = @import("module_options");
const Request = @import("../http/request.zig").Request;
const clock = @import("../observability/clock.zig");
const http = @import("../observability/http.zig");
const metrics = @import("../observability/metrics.zig");
const trace = @import("../observability/trace.zig");

pub const Event = metrics.McpEvent;

/// Expiry and slow subscribers use the worker after their request has ended.
pub fn record(exchange: *const http.Exchange, event: Event) void {
    const owner = exchange.worker orelse return;
    if (options.metrics) {
        if (owner.registry) |registry| metrics.add_mcp(registry, event, 1);
    }
    if (!options.trace) return;
    const tracer = owner.tracer orelse return;
    const name: []const u8 = switch (event) {
        .session_opened => "mcp.session.open",
        .session_closed => "mcp.session.close",
        .rate_limited => "mcp.rate_limit",
        .dropped => "mcp.drop",
        // The invocation span already records its duration and outcome.
        .call, .failed, .cancelled => return,
    };
    const parent = if (exchange.span) |span| blk: {
        if (tracer != span.worker) return;
        break :blk trace.parent(span);
    } else null;
    const now = clock.unix_ns(owner.io);
    const span = trace.start(tracer, .{ .name = name, .start_ns = now, .parent = parent }) catch return;
    const failed = event == .dropped or event == .rate_limited;
    trace.set_status(span, if (failed) .failed else .ok);
    trace.end(span, now);
}

/// Retain only until completion on the same worker. The HTTP span stays transport-owned.
pub const Child = struct {
    span: if (options.trace) ?trace.Handle else void = if (options.trace) null else {},
    worker: if (options.trace) ?*const http.Worker else void = if (options.trace) null else {},
};

/// Pass the registered public name only. Never use a client-supplied lookup key.
pub fn begin(req: *const Request, tool_name: []const u8) Child {
    if (!options.trace) return .{};
    const worker = req.observation.worker orelse return .{};
    const parent = req.trace_span() orelse return .{};
    if (worker.tracer != parent.worker) return .{};
    // A failed entropy source must not change the tool outcome.
    const span = trace.start(parent.worker, .{
        .name = "mcp.tools.call",
        .parent = trace.parent(parent),
        .start_ns = clock.unix_ns(worker.io),
    }) catch return .{};
    _ = trace.attribute(span, "mcp.tool.name", tool_name);
    return .{ .span = span, .worker = worker };
}

/// End even unsampled spans so any borrowed propagation state can be released.
pub fn finish(child: Child, failed: bool) void {
    if (!options.trace) return;
    const span = child.span orelse return;
    const worker = child.worker orelse return;
    trace.set_status(span, if (failed) .failed else .ok);
    trace.end(span, clock.unix_ns(worker.io));
}

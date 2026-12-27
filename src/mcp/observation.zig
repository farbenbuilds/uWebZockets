//! MCP borrows the HTTP worker without counting another HTTP exchange.
const options = @import("module_options");
const Request = @import("../http/request.zig").Request;
const clock = @import("../observability/clock.zig");
const http = @import("../observability/http.zig");
const metrics = @import("../observability/metrics.zig");
const trace = @import("../observability/trace.zig");

pub const Event = metrics.McpEvent;

/// The worker owns both the registry and the active trace slots.
pub inline fn record(worker: ?*const http.Worker, event: Event) void {
    if (!options.metrics) return;
    const owner = worker orelse return;
    const registry = owner.registry orelse return;
    metrics.add_mcp(registry, event, 1);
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

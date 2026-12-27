//! Exercise the same worker bindings, completed spans and scrape buffers a server uses.
const std = @import("std");
const testing = std.testing;
const options = @import("module_options");
const support = @import("test_support");
const metrics = support.metrics;
const http = support.observe_http;
const trace = support.public_api.trace;
const observation = support.public_api.mcp.observation;

fn expect_line(text: []const u8, comptime line: []const u8) !void {
    try testing.expectEqual(1, std.mem.count(u8, text, "\n" ++ line ++ "\n"));
}

test "MCP observation exposes only the fixed event series when enabled" {
    const enabled = options.metrics and options.mcp;
    try testing.expectEqual(enabled, @FieldType(metrics.Registry, "mcp") != void);
    const registry: metrics.Registry = .{};
    var storage: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&registry, .prometheus, null, &storage);
    if (!enabled) {
        try testing.expect(std.mem.find(u8, text, "uwz_mcp_") == null);
        return;
    }
    try expect_line(text, "# TYPE uwz_mcp_events_total counter");
    try testing.expectEqual(7, std.mem.count(u8, text, "uwz_mcp_events_total{event="));
    try expect_line(text, "uwz_mcp_events_total{event=\"call\"} 0");
}

test "MCP observation merges worker totals without changing HTTP accounting" {
    if (!options.mcp) return;
    var first: metrics.Registry = .{};
    var second: metrics.Registry = .{};
    const a: http.Worker = .{ .io = testing.io, .registry = &first };
    const b: http.Worker = .{ .io = testing.io, .registry = &second };
    const left: http.Exchange = .{ .worker = &a };
    const right: http.Exchange = .{ .worker = &b };
    observation.record(&.{}, .call);
    observation.record(&.{ .worker = &.{ .io = testing.io } }, .call);
    observation.record(&left, .session_opened);
    observation.record(&left, .session_closed);
    observation.record(&left, .call);
    observation.record(&left, .failed);
    observation.record(&right, .call);
    observation.record(&right, .cancelled);
    observation.record(&right, .dropped);
    observation.record(&right, .rate_limited);
    var snapshot: metrics.Registry = .{};
    metrics.merge(&snapshot, &first);
    metrics.merge(&snapshot, &second);
    var storage: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&snapshot, .openmetrics, null, &storage);
    try expect_line(text, "uwz_http_requests_total 0");
    if (!options.metrics) {
        try testing.expect(std.mem.find(u8, text, "uwz_mcp_") == null);
        return;
    }
    try expect_line(text, "# TYPE uwz_mcp_events counter");
    try expect_line(text, "uwz_mcp_events_total{event=\"session_opened\"} 1");
    try expect_line(text, "uwz_mcp_events_total{event=\"session_closed\"} 1");
    try expect_line(text, "uwz_mcp_events_total{event=\"call\"} 2");
    try expect_line(text, "uwz_mcp_events_total{event=\"failed\"} 1");
    try expect_line(text, "uwz_mcp_events_total{event=\"cancelled\"} 1");
    try expect_line(text, "uwz_mcp_events_total{event=\"dropped\"} 1");
    try expect_line(text, "uwz_mcp_events_total{event=\"rate_limited\"} 1");
    try testing.expect(std.mem.endsWith(u8, text, "# EOF\n"));
}

test "MCP observation without a parent never creates a trace root" {
    if (!options.mcp) return;
    const request: support.Request = .{};
    const child = observation.begin(&request, "planet_lookup");
    observation.finish(child, false);
    if (!options.trace) {
        try testing.expectEqual(0, @sizeOf(observation.Child));
        return;
    }
    try testing.expect(child.span == null);
}

fn entropy(context: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const next: *u8 = @ptrCast(context orelse return error.EntropyFailed);
    @memset(bytes, next.*);
    next.* += 1;
}

test "MCP observation traces session and pressure events without a metrics registry" {
    if (!options.mcp or !options.trace) return;
    var slots: [2]trace.Slot = @splat(.{});
    var completed: [1]trace.Span = undefined;
    var next: u8 = 1;
    var tracer: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &completed },
        .entropy = .{ .context = &next, .fill = entropy },
    };
    const worker: http.Worker = .{ .io = testing.io, .tracer = &tracer };
    var request: support.Request = .{ .method = "POST", .path = "/mcp", .body = "secret-value" };
    try request.add_header("Mcp-Session-Id", "secret-session");
    http.begin(&worker, &request, .http1);
    const parent = request.trace_span().?;
    var span: trace.Span = undefined;
    const events = [_]observation.Event{ .session_opened, .session_closed, .rate_limited, .dropped };
    const names = [_][]const u8{ "mcp.session.open", "mcp.session.close", "mcp.rate_limit", "mcp.drop" };
    for (events, names) |event, name| {
        observation.record(&request.observation, event);
        try testing.expect(trace.pop(&tracer.queue, &span));
        try testing.expectEqualStrings(name, span.name[0..span.name_len]);
        try testing.expectEqual(parent.context.trace_id, span.context.trace_id);
        try testing.expectEqual(parent.context.span_id, span.parent_span_id.?);
        const failed = event == .rate_limited or event == .dropped;
        try testing.expectEqual(if (failed) trace.Status.failed else .ok, span.status);
        try testing.expectEqual(0, span.attribute_count);
        try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "secret-") == null);
    }
    http.finish(&request, 200, "");
    try testing.expect(trace.pop(&tracer.queue, &span));
    // Expiry and subscriber overflow can happen without a live HTTP parent.
    for ([_]observation.Event{ .session_closed, .dropped }) |event| {
        observation.record(&.{ .worker = &worker }, event);
        try testing.expect(trace.pop(&tracer.queue, &span));
        try testing.expect(span.parent_span_id == null);
        try testing.expectEqual(0, span.attribute_count);
    }
    try testing.expectEqual(0, trace.dropped(&tracer));
}

test "MCP observation inherits HTTP context and copies only a registered tool name" {
    if (!options.mcp or !options.trace) return;
    var slots: [2]trace.Slot = @splat(.{});
    var completed: [1]trace.Span = undefined;
    var next: u8 = 1;
    var tracer: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &completed },
        .entropy = .{ .context = &next, .fill = entropy },
    };
    const worker: http.Worker = .{ .io = testing.io, .tracer = &tracer };
    var request: support.Request = .{
        .method = "POST",
        .path = "/mcp",
        .body = "{\"arguments\":{\"password\":\"secret-value\"}}",
    };
    try request.add_header("Authorization", "Bearer secret-token");
    try request.add_header("Mcp-Session-Id", "secret-session");
    const incoming = "00-11111111111111111111111111111111-2222222222222222-01";
    try request.add_header("traceparent", incoming);
    try request.add_header("tracestate", "demo=blue");
    http.begin(&worker, &request, .http1);
    const parent = request.trace_span().?;
    var span: trace.Span = undefined;
    for ([_]bool{ false, true }) |failed| {
        const child = observation.begin(&request, "planet_lookup");
        try testing.expect(child.span != null);
        observation.finish(child, failed);
        try testing.expect(trace.pop(&tracer.queue, &span));
        try testing.expectEqualStrings("mcp.tools.call", span.name[0..span.name_len]);
        try testing.expectEqual(trace.Kind.internal, span.kind);
        try testing.expectEqual(parent.context.trace_id, span.context.trace_id);
        try testing.expectEqual(parent.context.span_id, span.parent_span_id.?);
        try testing.expectEqual(child.span.?.context.span_id, span.context.span_id);
        try testing.expectEqualStrings("demo=blue", span.tracestate[0..span.tracestate_len]);
        try testing.expectEqual(if (failed) trace.Status.failed else .ok, span.status);
        try testing.expect(span.start_ns > 0);
        try testing.expect(span.end_ns >= span.start_ns);
        try testing.expectEqual(1, span.attribute_count);
        const tool = &span.attributes[0];
        try testing.expectEqualStrings("mcp.tool.name", tool.key[0..tool.key_len]);
        try testing.expectEqualStrings("planet_lookup", tool.value[0..tool.value_len]);
        try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "secret-") == null);
    }
    http.finish(&request, 200, "");
    try testing.expect(trace.pop(&tracer.queue, &span));
    try testing.expectEqual(parent.context.span_id, span.context.span_id);
    try testing.expectEqual(trace.Status.ok, span.status);
    try testing.expectEqual(0, trace.dropped(&tracer));
}

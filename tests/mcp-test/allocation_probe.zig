//! These symbols isolate MCP data paths from startup, tracing sinks and user code.
const std = @import("std");
const mcp = @import("support").mcp;
const sessions = mcp.sessions;

export fn probe_mcp_parse(input: [*]const u8, len: usize, tool: *const mcp.registry.Tool) bool {
    var scratch: mcp.wire.Scratch = .{};
    const msg = mcp.wire.parse(input[0..len], &scratch) catch return false;
    if (msg.method != .tools_call) return false;
    const body = tool.arguments(msg.arguments) catch return false;
    var synthetic: mcp.transport.Synthetic = undefined;
    const request = synthetic.prepare(&.{}, tool.method, tool.path, msg.arguments, body) catch return false;
    return request.path.len > 0;
}

export fn probe_mcp_list(tool: *const mcp.registry.Tool, output: [*]u8, len: usize) usize {
    var writer = std.Io.Writer.fixed(output[0..len]);
    tool.write(&writer) catch return 0;
    return writer.buffered().len;
}

export fn probe_mcp_result(data: [*]const u8, size: usize, output: [*]u8, len: usize) usize {
    const encoded = mcp.results.call(output[0..len], "1", .{ .json = data[0..size] }) catch return 0;
    return encoded.len;
}

export fn probe_mcp_session(table: *sessions.Table, id: *const [sessions.id_length]u8, now: u64) bool {
    const key = sessions.lookup(table, id, "reader", now) orelse return false;
    return sessions.consume_session(table, .{}, key, now);
}

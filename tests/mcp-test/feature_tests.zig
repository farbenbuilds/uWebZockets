const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;

test "MCP feature: only enabled builds expose the tools transport" {
    try std.testing.expectEqual(options.mcp, @hasDecl(uz.mcp, "protocol_version"));
    if (options.mcp) try std.testing.expectEqualStrings("2025-11-25", uz.mcp.protocol_version);
}

test "MCP feature: the worker reserves at most 640 KiB for sixteen session slots" {
    if (!options.mcp) return;
    try std.testing.expectEqual(16, uz.mcp.sessions.capacity);
    try std.testing.expect(@sizeOf(uz.mcp.Server) <= 640 * 1024);
}

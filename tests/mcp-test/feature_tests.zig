const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;

test "MCP feature: only enabled builds expose the tools transport" {
    try std.testing.expectEqual(options.mcp, @hasDecl(uz.mcp, "protocol_version"));
    if (options.mcp) try std.testing.expectEqualStrings("2025-11-25", uz.mcp.protocol_version);
}

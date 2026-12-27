//! Opt-in, worker-local tools for the session-based MCP transport.
pub const protocol_version = "2025-11-25";
pub const transport = @import("transport.zig");
pub const McpContext = @import("context.zig").McpContext;

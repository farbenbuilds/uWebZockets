//! Lifetime-bound tool metadata and copyable, generation-checked signals.
const abort = @import("../http/abort.zig");
const trace = @import("../observability/trace.zig");
const options = @import("module_options");

pub const ProgressError = error{ Closed, InvalidProgress, Backpressure };
pub const Publish = *const fn (*anyopaque, u64, u32, ?u32) ProgressError!void;

/// Retain this handle only on the owning worker. Stale calls cannot publish.
pub const Progress = struct {
    owner: *anyopaque,
    generation: u64,
    publish: Publish,

    pub fn report(self: Progress, value: u32, total: ?u32) ProgressError!void {
        if (total) |limit| {
            if (limit == 0 or value > limit) return error.InvalidProgress;
        }
        try self.publish(self.owner, self.generation, value, total);
    }
};

/// Borrowed through synchronous dispatch or until async completion or cancellation.
/// The raw session ID is private.
pub const McpContext = struct {
    principal: []const u8,
    session_id: []const u8,
    request_id: []const u8,
    /// Worker-generated correlation for logs, independent of the JSON-RPC ID.
    audit_id: u64,
    tool_name: []const u8,
    deadline_ms: u64,
    signal: abort.AbortSignal,
    progress: ?Progress = null,
    span: if (options.trace) ?trace.Handle else void = if (options.trace) null else {},
};

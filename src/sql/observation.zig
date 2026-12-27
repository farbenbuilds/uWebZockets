//! Each driver admits and releases its own query. Both publish the same
//! counters and span schema without borrowing SQL or parameter storage.
const std = @import("std");
const options = @import("module_options");
const metrics = @import("../observability/metrics.zig");
const trace = @import("../observability/trace.zig");
const clock = @import("../observability/clock.zig");

/// The caller owns the parent. It is only read during admission.
pub const TraceContext = struct {
    io: std.Io,
    parent: ?trace.Handle,
};

/// SQLite stores this on its single connection lease. PostgreSQL already
/// retains the clock on Db and the handle on each asynchronous request.
pub const Child = struct {
    io: std.Io,
    span: trace.Handle,
};

pub fn begin(registry: ?*metrics.Registry, context: ?TraceContext, name: []const u8) ?Child {
    if (options.metrics) {
        if (registry) |bound| metrics.add(bound, .sql_queries, 1);
    }
    if (!options.trace) return null;
    const binding = context orelse return null;
    const parent = binding.parent orelse return null;
    const span = trace.start(parent.worker, .{
        .name = "sql.query",
        .kind = .client,
        .start_ns = clock.unix_ns(binding.io),
        .parent = trace.parent(parent),
    }) catch return null; // Entropy failures are counted without rejecting the query.
    if (name.len != 0) _ = trace.attribute(span, "db.statement.name", name);
    return .{ .io = binding.io, .span = span };
}

pub fn finish(registry: ?*metrics.Registry, child: ?Child, failed: bool) void {
    if (options.metrics and failed) {
        if (registry) |bound| metrics.add(bound, .sql_query_errors, 1);
    }
    if (!options.trace) return;
    const active = child orelse return;
    trace.set_status(active.span, if (failed) .failed else .ok);
    trace.end(active.span, clock.unix_ns(active.io));
}

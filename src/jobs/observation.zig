//! Record only static operation names and numeric counts. No user data enters a span.
const std = @import("std");
const features = @import("module_options");
const ops = @import("../observability/operations.zig");
const clock = @import("../observability/clock.zig");
const trace = @import("../observability/trace.zig");
const metrics = @import("../observability/metrics.zig");
const types = @import("types.zig");

pub const Activity = struct {
    current: ops.Activity = .{ .operation = null },

    pub fn begin(self: *Activity, io: std.Io, binding: ops.Binding, operation: ops.Operation) void {
        if (!features.metrics and !features.trace) return;
        self.current = ops.begin(binding, operation, if (features.trace) clock.unix_ns(io) else 0);
    }

    pub fn finish(self: *Activity, io: std.Io, outcome: ops.Outcome) void {
        if (self.current.operation == null) return;
        ops.finish(&self.current, outcome, if (features.trace) clock.unix_ns(io) else 0);
    }

    /// A duplicate is a successful call but inserted no queue row.
    pub fn enqueued(self: *Activity, io: std.Io, result: types.Error!bool) void {
        const inserted = result catch return self.finish(io, .failed);
        if (features.metrics and !inserted) self.current.metrics = null;
        self.finish(io, .ok);
    }

    pub fn span(self: *const Activity) if (features.trace) ?trace.Handle else void {
        return self.current.span;
    }
};

pub fn observe(binding: ops.Binding, outcome: types.Outcome) void {
    if (!features.metrics) return;
    const registry = binding.metrics orelse return;
    switch (outcome) {
        .claimed => |claimed| if (claimed) metrics.add_jobs(registry, .claimed, 1),
        .quarantined => metrics.add_jobs(registry, .dead, 1),
        .finished => |result| switch (result) {
            .retry => metrics.add_jobs(registry, .retried, 1),
            .dead => metrics.add_jobs(registry, .dead, 1),
            .release, .completed => {},
        },
        .recovered => |batch| {
            metrics.add_jobs(registry, .lease_expired, batch.expired);
            metrics.add_jobs(registry, .dead, batch.dead);
        },
        .stats => |stats| metrics.set_jobs_queue(registry, .{ .depth = stats.depth, .oldest_age_ms = stats.oldest_age_ms }),
        .scheduled => |result| if (result == .enqueued) metrics.add(registry, .jobs_enqueued, 1),
        .ready, .enqueued, .renewed, .failure, .cursor => {},
    }
}

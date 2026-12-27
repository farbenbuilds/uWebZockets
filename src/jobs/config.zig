//! Registration and worker timing limits, checked once before starting the loop.
const std = @import("std");
const timer = @import("../core/timer.zig");
const diagnostics = @import("../observability/operations.zig");
const sql = @import("../sql/root.zig");
const types = @import("types.zig");
const policy = @import("policy.zig");
const execution = @import("execution.zig");

/// Registrations and their backing bytes must remain stable until worker deinit.
pub const Config = struct {
    owner: i64,
    handlers: []const execution.Handler,
    schedules: []const types.Schedule = &.{},
    concurrency: u8 = 1,
    retry: policy.RetryPolicy = .{},
    lease_ms: u32 = 30_000,
    heartbeat_ms: u32 = 10_000,
    timeout_ms: u32 = 60_000,
    poll_ms: u32 = 100,
    recovery_ms: u32 = 1_000,
    sample_ms: u32 = 1_000,
    startup_timeout_ms: u32 = 30_000,
    release_reserve_ms: u32 = 100,
    migrations: ?*sql.MigrationService = null,
    diagnostics: diagnostics.Binding = .{},

    pub fn validate(self: *const Config) types.Error!void {
        if (self.owner <= 0 or self.concurrency == 0 or self.concurrency > types.max_concurrency) return error.InvalidConfiguration;
        if (self.handlers.len == 0 or self.handlers.len > types.max_handlers) return error.InvalidConfiguration;
        if (self.schedules.len > types.max_schedules) return error.InvalidConfiguration;
        if (self.heartbeat_ms < timer.tick_ms or self.heartbeat_ms > self.lease_ms / 2) return error.InvalidConfiguration;
        if (self.poll_ms == 0 or self.recovery_ms == 0 or self.sample_ms == 0) return error.InvalidConfiguration;
        if (self.timeout_ms == 0 or self.startup_timeout_ms == 0 or self.release_reserve_ms == 0) return error.InvalidConfiguration;
        try self.retry.validate();
        for (self.handlers, 0..) |handler, index| {
            if (!types.valid_text(handler.kind, types.max_kind_bytes)) return error.InvalidKind;
            for (self.handlers[0..index]) |other| {
                if (std.mem.eql(u8, handler.kind, other.kind)) return error.InvalidConfiguration;
            }
        }
        for (self.schedules, 0..) |schedule, index| {
            try schedule.validate();
            if (self.lookup(schedule.job.kind) == null) return error.InvalidConfiguration;
            for (self.schedules[0..index]) |other| {
                if (std.mem.eql(u8, schedule.name, other.name)) return error.InvalidConfiguration;
            }
        }
    }

    pub fn lookup(self: *const Config, kind: []const u8) ?execution.Handler {
        for (self.handlers) |handler| {
            if (std.mem.eql(u8, handler.kind, kind)) return handler;
        }
        return null;
    }
};

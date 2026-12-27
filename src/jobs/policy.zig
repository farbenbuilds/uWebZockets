//! Pure time and attempt transitions. All durable time comes from the database.
const std = @import("std");
const types = @import("types.zig");

/// Attempt one waits initial_ms before retry. Growth saturates at max_ms.
pub const RetryPolicy = struct {
    initial_ms: u32 = 1_000,
    max_ms: u32 = 60_000,

    pub fn validate(self: RetryPolicy) types.Error!void {
        if (self.initial_ms == 0 or self.initial_ms > self.max_ms) return error.InvalidConfiguration;
    }

    pub fn failure(self: RetryPolicy, lease: types.Lease, max_attempts: u8, reason: types.Reason) types.Error!types.Finish {
        try self.validate();
        if (lease.id <= 0 or lease.owner <= 0 or lease.attempt == 0) return error.InvalidConfiguration;
        if (lease.attempt > max_attempts or reason == .none) return error.InvalidConfiguration;
        if (lease.attempt == max_attempts) return .{ .lease = lease, .disposition = .dead, .reason = reason };

        // Any positive initial delay reaches the u32 cap by the 33rd attempt.
        const shift: u6 = @intCast(@min(lease.attempt - 1, 32));
        const delay = @as(u64, self.initial_ms) << shift;
        return .{
            .lease = lease,
            .disposition = .retry,
            .reason = reason,
            .delay_ms = @intCast(@min(delay, self.max_ms)),
        };
    }
};

/// Decide at most one occurrence per poll. The store advances the cursor and
/// applies the overlap policy atomically, even when this decision skips work.
pub fn due(schedule: types.Schedule, cursor: types.Cursor) types.Error!?types.Tick {
    try schedule.validate();
    const first = cursor.next_ms orelse schedule.first_run_at_ms;
    if (cursor.now_ms < 0 or first < 0) return error.InvalidRow;
    if (cursor.now_ms < first) return null;
    const interval: i64 = schedule.interval_ms;
    const latest = cursor.now_ms - @mod(cursor.now_ms - first, interval);
    const tick = if (schedule.missed == .catch_up) first else latest;
    return .{
        .schedule = schedule,
        .expected_next_ms = cursor.next_ms,
        .tick_ms = if (schedule.missed == .skip and latest != first) null else tick,
        .next_ms = std.math.add(i64, tick, interval) catch return error.InvalidConfiguration,
    };
}

//! One maintenance query per turn, independent of handler and heartbeat capacity.
const types = @import("types.zig");
const Config = @import("config.zig").Config;
const policy = @import("policy.zig");

const recovery = 0;
const sample = 1;
const first_schedule = 2;

pub const Control = struct {
    deadlines: [first_schedule + types.max_schedules]u64 = @splat(0),
    next: usize = 0,
    schedule_index: usize = 0,
    pending: ?types.Tick = null,

    /// Advance even on SQL failure so a failed query cannot starve another task.
    pub fn take(self: *Control, config: *const Config, now: u64, metrics: bool) ?types.Action {
        if (self.pending) |tick| {
            self.pending = null;
            return .{ .schedule = tick };
        }
        const count = first_schedule + config.schedules.len;
        for (0..count) |_| {
            const index = self.next;
            self.next = (index + 1) % count;
            if (self.deadlines[index] > now) continue;
            if (index == recovery) {
                self.deadlines[index] = now +| config.recovery_ms;
                return .{ .recover = types.max_concurrency };
            }
            if (index == sample) {
                if (!metrics) continue;
                self.deadlines[index] = now +| config.sample_ms;
                return .stats;
            }
            self.schedule_index = index - first_schedule;
            self.deadlines[index] = now +| config.poll_ms;
            return .{ .cursor = config.schedules[self.schedule_index].name };
        }
        return null;
    }

    /// Only the companion cursor response may provide durable schedule time.
    pub fn on_cursor(self: *Control, config: *const Config, cursor: types.Cursor) types.Error!void {
        self.pending = try policy.due(config.schedules[self.schedule_index], cursor);
    }
};

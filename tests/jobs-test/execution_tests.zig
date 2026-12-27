const std = @import("std");
const support = @import("test_support");
const jobs = support.public_api.jobs;
const execution = support.jobs_execution;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;

const Handler = struct {
    starts: usize = 0,
    cancels: usize = 0,
    fail: bool = false,
    complete_inline: bool = false,
    token: ?jobs.Completion = null,

    fn start(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
        const self: *Handler = @ptrCast(@alignCast(context));
        self.starts += 1;
        if (self.fail) return error.Failed;
        self.token = job.completion;
        if (self.complete_inline) {
            job.completion.finish(.completed) catch return error.Failed;
            return .retry;
        }
        return .{ .pending = .{ .context = self, .cancel = cancel } };
    }

    fn cancel(context: *anyopaque) void {
        const self: *Handler = @ptrCast(@alignCast(context));
        self.cancels += 1;
        std.debug.assert(self.token.?.is_canceled());
    }

    fn binding(self: *Handler) jobs.Handler {
        return .{ .kind = "test", .context = self, .run = start };
    }
};

fn claim(slot: *execution.Slot, attempt: u8) !void {
    try slot.job.copy(.{
        .id = 3,
        .attempt = attempt,
        .owner = 42,
        .max_attempts = 3,
        .kind = "test",
        .payload = "a\x00b",
        .idempotency_key = null,
    });
    slot.acquired(.{ .sent_ms = execution.now_ms(std.testing.io), .lease_ms = 30_000, .heartbeat_ms = 10_000 });
}

fn dispatch(slot: *execution.Slot, handler: *Handler) void {
    slot.dispatch(.{ .io = std.testing.io, .index = 0, .timeout_ms = 20_000 }, handler.binding());
}

test "jobs: pending work accepts exactly one completion before lease expiry and ignores stale tokens" {
    var slot: execution.Slot = .{};
    var owner: Handler = .{};
    try claim(&slot, 1);
    dispatch(&slot, &owner);
    try expect_equal(.running, slot.phase);
    const old = owner.token.?;
    try expect(!old.is_canceled());
    try old.finish(.completed);
    try expect_error(error.StaleCompletion, old.finish(.retry));
    try expect_equal(.completed, (try slot.settlement(.{})).disposition);
    slot.retire();
    try expect_equal(0, owner.cancels);
    try claim(&slot, 2);
    dispatch(&slot, &owner);
    try expect_error(error.StaleCompletion, old.finish(.completed));
    try expect(old.is_canceled());
    try expect(!owner.token.?.is_canceled());
    slot.retire();
    slot.retire();
    try expect_equal(1, owner.cancels);
    try expect_error(error.StaleCompletion, owner.token.?.finish(.completed));
}

test "jobs: renewal preserves handler deadline and expired leases reject completion without dispatching twice" {
    var slot: execution.Slot = .{};
    var owner: Handler = .{};
    try claim(&slot, 1);
    dispatch(&slot, &owner);
    const original_deadline = slot.deadline_ms;
    const old_expiry = slot.expires_ms;
    slot.renewed(.{ .sent_ms = slot.renew_at_ms, .lease_ms = 30_000, .heartbeat_ms = 10_000 });
    try expect_equal(old_expiry + 10_000, slot.expires_ms);
    try expect_equal(original_deadline, slot.deadline_ms);
    slot.expires_ms = execution.now_ms(std.testing.io);
    try expect_error(error.StaleCompletion, owner.token.?.finish(.completed));
    slot.advance(slot.expires_ms);
    try expect_equal(.free, slot.phase);
    try expect_equal(1, owner.cancels);
    try claim(&slot, 2);
    slot.expires_ms = 0;
    dispatch(&slot, &owner);
    try expect_equal(.free, slot.phase);
    try expect_equal(1, owner.starts);
}

test "jobs: shutdown releases an undispatched claim and cancels pending handlers only at the cutoff" {
    var slot: execution.Slot = .{};
    var owner: Handler = .{};
    try claim(&slot, 1);
    const cutoff = execution.now_ms(std.testing.io) + 1_000;
    slot.quiesce(cutoff);
    dispatch(&slot, &owner);
    try expect_equal(0, owner.starts);
    try expect_equal(.release, (try slot.settlement(.{})).disposition);
    slot.retire();
    try claim(&slot, 2);
    dispatch(&slot, &owner);
    slot.quiesce(cutoff);
    slot.advance(cutoff - 1);
    try expect_equal(.running, slot.phase);
    slot.advance(cutoff);
    try expect_equal(1, owner.cancels);
    const settlement = try slot.settlement(.{});
    try expect_equal(.release, settlement.disposition);
    try expect_equal(.shutdown, settlement.reason);
    try expect_error(error.StaleCompletion, owner.token.?.finish(.completed));
}

test "jobs: handler failures and timeouts retry safely and unregistered kinds are dead letters" {
    var slot: execution.Slot = .{};
    var owner: Handler = .{ .fail = true };
    try claim(&slot, 1);
    dispatch(&slot, &owner);
    const failed = try slot.settlement(.{});
    try expect_equal(.retry, failed.disposition);
    try expect_equal(.handler, failed.reason);
    slot.retire();
    try claim(&slot, 2);
    owner.fail = false;
    dispatch(&slot, &owner);
    slot.advance(slot.deadline_ms);
    const timed_out = try slot.settlement(.{});
    try expect_equal(.timeout, timed_out.reason);
    try expect_equal(1, owner.cancels);
    slot.retire();
    try claim(&slot, 3);
    slot.dispatch(.{ .io = std.testing.io, .index = 0, .timeout_ms = 5_000 }, null);
    const unknown = try slot.settlement(.{});
    try expect_equal(.dead, unknown.disposition);
    try expect_equal(.unknown_kind, unknown.reason);
    try expect_equal(2, owner.starts);
}

test "jobs: an inline completion wins over a conflicting handler return" {
    var slot: execution.Slot = .{};
    var owner: Handler = .{ .complete_inline = true };
    try claim(&slot, 1);
    dispatch(&slot, &owner);
    try expect_equal(.completed, (try slot.settlement(.{})).disposition);
    try expect_equal(0, owner.cancels);
}

const LateHandler = struct {
    fn run(_: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
        // Emulate the handler returning after a synchronous shutdown request.
        job.completion.slot.quiesce(0);
        return .completed;
    }
};

test "jobs: a synchronous handler return after the drain cutoff cannot settle successfully" {
    var slot: execution.Slot = .{};
    try claim(&slot, 1);
    slot.dispatch(.{ .io = std.testing.io, .index = 0, .timeout_ms = 5_000 }, .{
        .kind = "test",
        .context = &slot,
        .run = LateHandler.run,
    });
    try expect_equal(.release, (try slot.settlement(.{})).disposition);
}

//! One worker-confined execution slot. It owns row bytes and never holds a SQL row lease.
const std = @import("std");
const options = @import("module_options");
const trace = @import("../observability/trace.zig");
const types = @import("types.zig");
const policy = @import("policy.zig");

/// Map application errors to this fixed category before returning from a handler.
pub const HandlerError = error{Failed};
pub const Resolution = enum { completed, retry, dead };
/// Stop using all borrowed job data before returning from cancellation.
pub const CancelCallback = *const fn (context: *anyopaque) void;
/// Keep context alive until finish succeeds or cancel returns. A stale
/// completion can precede the timer tick that invokes cancel.
pub const Pending = struct { context: *anyopaque, cancel: CancelCallback };
pub const Result = union(enum) { completed, retry, dead, pending: Pending };
/// The context pointer is valid for this call. Copy its completion for async work.
pub const JobHandler = *const fn (context: *anyopaque, job: *const JobContext) HandlerError!Result;
pub const Handler = struct { kind: []const u8, context: *anyopaque, run: JobHandler };

/// Bytes remain borrowed until completion or cancellation. The deadline uses
/// the worker's monotonic .awake clock, independent of SQL wall-clock changes.
pub const JobContext = struct {
    io: std.Io,
    index: u8,
    id: i64,
    kind: []const u8,
    payload: []const u8,
    idempotency_key: ?[]const u8,
    attempt: u8,
    max_attempts: u8,
    deadline_ms: u64,
    completion: Completion,
    span: if (options.trace) ?trace.Handle else void,
};

/// Only valid on the owning event loop while the service's storage is alive.
pub const Completion = struct {
    slot: *Slot,
    generation: u64,
    io: std.Io,

    pub fn is_canceled(self: Completion) bool {
        if (self.slot.generation != self.generation or self.slot.phase != .running) return true;
        return now_ms(self.io) >= self.slot.cutoff();
    }

    /// Reject a duplicate, late or recycled completion before touching its successor.
    pub fn finish(self: Completion, resolution: Resolution) types.Error!void {
        if (self.is_canceled()) return error.StaleCompletion;
        self.slot.pending = null;
        self.slot.resolve(resolution);
    }
};

pub fn now_ms(io: std.Io) u64 {
    const ns = std.Io.Clock.now(.awake, io).nanoseconds;
    return @intCast(@max(@divTrunc(ns, std.time.ns_per_ms), 0));
}

/// Use the request send time as a conservative lower bound on lease start.
pub const Timing = struct { sent_ms: u64, lease_ms: u32, heartbeat_ms: u32 };
pub const Dispatch = struct {
    io: std.Io,
    index: u8,
    timeout_ms: u32,
    span: if (options.trace) ?trace.Handle else void = if (options.trace) null else {},
};

pub const Phase = enum { free, claimed, running, settling };

pub const Slot = struct {
    job: types.Job = undefined,
    generation: u64 = 0,
    phase: Phase = .free,
    pending: ?Pending = null,
    expires_ms: u64 = 0,
    renew_at_ms: u64 = 0,
    deadline_ms: u64 = 0,
    release_at_ms: u64 = std.math.maxInt(u64),
    disposition: types.Disposition = .completed,
    reason: types.Reason = .none,

    pub fn acquired(self: *Slot, timing: Timing) void {
        std.debug.assert(self.phase == .free);
        self.generation +%= 1;
        self.phase = .claimed;
        self.release_at_ms = std.math.maxInt(u64);
        self.renewed(timing);
    }

    pub fn renewed(self: *Slot, timing: Timing) void {
        self.expires_ms = timing.sent_ms +| timing.lease_ms;
        self.renew_at_ms = timing.sent_ms +| timing.heartbeat_ms;
    }

    pub fn dispatch(self: *Slot, args: Dispatch, binding: ?Handler) void {
        if (self.phase != .claimed) return;
        const start = now_ms(args.io);
        if (start >= self.expires_ms) return self.retire();
        const handler = binding orelse return self.stage(.dead, .unknown_kind);
        self.deadline_ms = start +| args.timeout_ms;
        self.phase = .running;
        const ctx = JobContext{
            .io = args.io,
            .index = args.index,
            .id = self.job.lease.id,
            .kind = self.job.kind(),
            .payload = self.job.payload(),
            .idempotency_key = self.job.idempotency_key(),
            .attempt = self.job.lease.attempt,
            .max_attempts = self.job.max_attempts,
            .deadline_ms = self.deadline_ms,
            .completion = .{ .slot = self, .generation = self.generation, .io = args.io },
            .span = args.span,
        };
        const result = handler.run(handler.context, &ctx) catch Result.retry;
        if (self.phase != .running) return;
        if (result == .pending) self.pending = result.pending;
        // A handler may request shutdown or use up its budget before returning.
        self.advance(now_ms(args.io));
        if (self.phase != .running) return;
        switch (result) {
            .pending => {},
            .completed => self.resolve(.completed),
            .retry => self.resolve(.retry),
            .dead => self.resolve(.dead),
        }
    }

    fn cutoff(self: *const Slot) u64 {
        return @min(self.expires_ms, self.deadline_ms, self.release_at_ms);
    }

    fn resolve(self: *Slot, resolution: Resolution) void {
        switch (resolution) {
            .completed => self.stage(.completed, .none),
            .retry => self.stage(.retry, .handler),
            .dead => self.stage(.dead, .handler),
        }
    }

    fn stage(self: *Slot, disposition: types.Disposition, reason: types.Reason) void {
        self.phase = .settling;
        self.disposition = disposition;
        self.reason = reason;
        self.cancel_pending();
    }

    fn cancel_pending(self: *Slot) void {
        const pending = self.pending orelse return;
        self.pending = null;
        pending.cancel(pending.context);
    }

    /// Do not start any handler for a claim returned after admission closed.
    pub fn quiesce(self: *Slot, release_at_ms: u64) void {
        self.release_at_ms = @min(self.release_at_ms, release_at_ms);
        if (self.phase == .claimed) self.stage(.release, .shutdown);
    }

    pub fn advance(self: *Slot, now: u64) void {
        if (self.phase == .free) return;
        if (now >= self.expires_ms) return self.retire();
        if (self.phase != .running) return;
        if (now >= self.release_at_ms) return self.stage(.release, .shutdown);
        if (now >= self.deadline_ms) self.stage(.retry, .timeout);
    }

    pub fn settlement(self: *const Slot, retry: policy.RetryPolicy) types.Error!types.Finish {
        if (self.phase != .settling) return error.StaleCompletion;
        if (self.disposition == .retry) return retry.failure(self.job.lease, self.job.max_attempts, self.reason);
        return .{ .lease = self.job.lease, .disposition = self.disposition, .reason = self.reason };
    }

    pub fn retire(self: *Slot) void {
        self.phase = .free;
        self.cancel_pending();
    }
};

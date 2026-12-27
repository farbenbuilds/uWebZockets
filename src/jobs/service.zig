//! One timer drives bounded maintenance and a fixed set of independent job slots.
const std = @import("std");
const features = @import("module_options");
const modules = @import("../modules/service.zig");
const timers = @import("../core/timer.zig");
const TimerNode = @import("../core/timer_wheel.zig").TimerNode;
const metrics = @import("../observability/metrics.zig");
const execution = @import("execution.zig");
const observation = @import("observation.zig");
const storage = @import("backend.zig");
const types = @import("types.zig");
const Config = @import("config.zig").Config;
const Control = @import("control.zig").Control;

/// True means inserted. A transaction still needs to commit after this callback.
pub const EnqueueCallback = *const fn (context: *anyopaque, result: types.Error!bool) void;

/// Retain the operation and job slices until the callback starts. SQLite can
/// complete inline. Submission errors never invoke the callback.
pub const EnqueueOperation = struct {
    request: storage.Operation = .{},
    owner: ?*Jobs = null,
    context: *anyopaque = undefined,
    callback: EnqueueCallback = undefined,
    activity: observation.Activity = .{},

    fn complete(context: *anyopaque, outcome: types.Outcome) void {
        const op: *EnqueueOperation = @ptrCast(@alignCast(context));
        const result: types.Error!bool = switch (outcome) {
            .failure => |err| err,
            .enqueued => |inserted| inserted,
            else => error.InvalidRow,
        };
        const user = op.context;
        const callback = op.callback;
        op.release(result);
        callback(user, result);
    }

    fn release(self: *EnqueueOperation, result: types.Error!bool) void {
        const owner = self.owner.?;
        self.owner = null;
        owner.enqueues -= 1;
        self.activity.enqueued(owner.io, result);
    }
};

pub const State = enum { configured, waiting, running, draining, failed, stopped };
const Request = enum { claim, renew, finish };

/// Each lease has its own SQL request, so a slow claim cannot block another
/// slot's heartbeat. A slot cannot be recycled while its request is pending.
const Run = struct {
    owner: *Jobs = undefined,
    slot: execution.Slot = .{},
    request: storage.Operation = .{},
    active: ?Request = null,
    sent_ms: u64 = 0,
    finish_retry_ms: u64 = 0,
    activity: observation.Activity = .{},

    fn submit(self: *Run, action: types.Action) void {
        const queue = self.owner;
        std.debug.assert(self.active == null);
        self.sent_ms = queue.scheduler.?.current_time_ms();
        self.active = switch (action) {
            .claim => .claim,
            .renew => .renew,
            .finish => .finish,
            else => @panic("invalid job slot operation"),
        };
        queue.backend.submit(&self.request, action, self, complete) catch |err| {
            complete(self, .{ .failure = err });
        };
    }

    fn complete(context: *anyopaque, outcome: types.Outcome) void {
        const self: *Run = @ptrCast(@alignCast(context));
        const queue = self.owner;
        const request = self.active.?;
        self.active = null;
        if (queue.state != .running and queue.state != .draining) return;
        const now = queue.scheduler.?.current_time_ms();
        const timing = execution.Timing{
            .sent_ms = self.sent_ms,
            .lease_ms = queue.config.lease_ms,
            .heartbeat_ms = queue.config.heartbeat_ms,
        };
        observation.observe(queue.config.diagnostics, outcome);
        switch (outcome) {
            .claimed => |claimed| {
                if (!claimed) {
                    queue.next_claim_ms = now +| queue.config.poll_ms;
                    return;
                }
                self.slot.acquired(timing);
                if (queue.state == .draining) self.slot.quiesce(queue.release_at_ms);
            },
            .quarantined => queue.last_error = error.InvalidRow,
            .renewed => {
                if (self.slot.phase == .free) return;
                if (now >= self.slot.expires_ms) return self.lose(error.LeaseLost);
                self.slot.renewed(timing);
            },
            .finished => |result| {
                self.activity.finish(queue.io, if (result == .completed) .ok else .failed);
                self.slot.retire();
            },
            .failure => |err| {
                queue.last_error = err;
                if (request == .claim) {
                    queue.next_claim_ms = now +| queue.config.poll_ms;
                    return;
                }
                if (err == error.LeaseLost or err == error.InvalidRow) return self.lose(err);
                // Leave another attempt before lease expiry or forced shutdown.
                // A pending renewal must never hold back a new settlement.
                const end = @min(self.slot.expires_ms, queue.drain_deadline_ms);
                const delay = @min(queue.config.heartbeat_ms, queue.config.poll_ms, (end -| now) / 2);
                if (request == .renew) {
                    self.slot.renew_at_ms = now +| delay;
                } else {
                    self.finish_retry_ms = now +| delay;
                }
            },
            else => self.lose(error.InvalidRow),
        }
        queue.sample_pool();
    }

    fn lose(self: *Run, err: types.Error) void {
        self.owner.last_error = err;
        self.slot.retire();
        self.activity.finish(self.owner.io, .failed);
        self.owner.sample_pool();
    }

    fn advance(self: *Run, index: u8) void {
        const queue = self.owner;
        if (self.slot.phase == .free or self.active == .finish) return;
        const now = queue.scheduler.?.current_time_ms();
        self.slot.advance(now);
        if (self.slot.phase == .free) return self.lose(error.LeaseLost);
        if (self.active != null) return;
        if (self.slot.phase == .claimed) {
            self.activity.begin(queue.io, queue.config.diagnostics, .job_execute);
            self.slot.dispatch(.{
                .io = queue.io,
                .index = index,
                .timeout_ms = queue.config.timeout_ms,
                .span = self.activity.span(),
            }, queue.config.lookup(self.slot.job.kind()));
        }
        switch (self.slot.phase) {
            .free => self.lose(error.LeaseLost),
            .running => if (now >= self.slot.renew_at_ms) self.submit(.{
                .renew = .{ .lease = self.slot.job.lease, .lease_ms = queue.config.lease_ms },
            }),
            .settling => {
                if (now < self.finish_retry_ms) return;
                const finish = self.slot.settlement(queue.config.retry) catch |err| return self.lose(err);
                self.submit(.{ .finish = finish });
            },
            .claimed => @panic("claimed slot escaped dispatch"),
        }
    }
};

/// Register after SQL and its migration service. Keep this value stationary
/// from start through App deinit, including any late database completions.
pub const Jobs = struct {
    backend: storage.Backend,
    config: Config,
    state: State = .configured,
    last_error: ?types.Error = null,
    failure: ?modules.ServiceError = null,
    io: std.Io = undefined,
    scheduler: ?*timers.Scheduler = null,
    poll: TimerNode = .{},
    watcher: timers.FailureWaiter = .{},
    runs: [types.max_concurrency]Run = @splat(.{}),
    control: Control = .{},
    maintenance: storage.Operation = .{},
    maintenance_active: bool = false,
    enqueues: usize = 0,
    startup_deadline_ms: u64 = 0,
    next_claim_ms: u64 = 0,
    release_at_ms: u64 = 0,
    drain_deadline_ms: u64 = std.math.maxInt(u64),

    pub fn init(backend: storage.Backend, config: Config) types.Error!Jobs {
        try config.validate();
        try backend.validate(config.migrations);
        return .{ .backend = backend, .config = config };
    }

    pub fn hooks(self: *Jobs) modules.ServiceHooks {
        return .{
            .name = "jobs",
            .context = self,
            .start = on_start,
            .ready = on_ready,
            .failed = on_failed,
            .quiesce = on_quiesce,
            .drained = on_drained,
            .stop = on_stop,
            .deinit = on_deinit,
        };
    }

    /// Insert on the caller's active transaction only. The caller commits or rolls back.
    pub fn enqueue(
        self: *Jobs,
        op: *EnqueueOperation,
        tx: storage.Transaction,
        job: types.Enqueue,
        context: *anyopaque,
        callback: EnqueueCallback,
    ) types.Error!void {
        try self.admit(op, context, callback);
        self.backend.enqueue(&op.request, tx, job, op, EnqueueOperation.complete) catch |err| {
            op.release(err);
            return err;
        };
    }

    /// Insert independently of a caller transaction. SQLite requires autocommit.
    pub fn enqueue_detached(
        self: *Jobs,
        op: *EnqueueOperation,
        job: types.Enqueue,
        context: *anyopaque,
        callback: EnqueueCallback,
    ) types.Error!void {
        try self.admit(op, context, callback);
        self.backend.submit(&op.request, .{ .enqueue_detached = job }, op, EnqueueOperation.complete) catch |err| {
            op.release(err);
            return err;
        };
    }

    fn admit(self: *Jobs, op: *EnqueueOperation, context: *anyopaque, callback: EnqueueCallback) types.Error!void {
        if (self.state == .draining or self.state == .stopped) return error.Stopping;
        if (self.state != .running) return error.NotReady;
        if (op.owner != null) return error.Busy;
        op.owner = self;
        op.context = context;
        op.callback = callback;
        self.enqueues += 1;
        op.activity.begin(self.io, self.config.diagnostics, .job_enqueue);
    }

    fn on_start(context: *anyopaque, worker: *const modules.WorkerContext) modules.ServiceError!void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        if (self.state != .configured) return error.ServiceAlreadyStarted;
        // Borrowed registrations and storage can change between init and start.
        self.config.validate() catch return error.InvalidConfiguration;
        self.backend.validate(self.config.migrations) catch return error.InvalidConfiguration;
        const scheduler: *timers.Scheduler = @ptrCast(@alignCast(worker.scheduler orelse return error.InvalidConfiguration));
        if (scheduler.stopping or scheduler.failed) return error.InvalidConfiguration;
        try self.backend.check_worker(worker, scheduler);
        if (self.config.migrations) |migrations| {
            if (migrations.scheduler != scheduler) return error.InvalidConfiguration;
        }
        if (!scheduler.watch_failure(&self.watcher, driver_failed, self)) return error.InvalidConfiguration;
        self.scheduler = scheduler;
        self.io = worker.io;
        self.state = .waiting;
        self.startup_deadline_ms = scheduler.current_time_ms() +| self.config.startup_timeout_ms;
        for (self.runs[0..self.config.concurrency]) |*run| run.owner = self;
        self.sample_pool();
        scheduler.schedule_after(&self.poll, 1, on_poll, self);
    }

    fn on_ready(context: *anyopaque) ?[]const u8 {
        const self: *Jobs = @ptrCast(@alignCast(context));
        return if (self.state == .running) null else "Job storage is not ready";
    }

    fn on_failed(context: *anyopaque) ?modules.ServiceError {
        const self: *Jobs = @ptrCast(@alignCast(context));
        return self.failure;
    }

    fn driver_failed(context: *anyopaque) void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        self.fail(error.Unexpected);
        _ = self.scheduler.?.cancel(&self.poll);
        self.cancel_work();
    }

    fn fail(self: *Jobs, err: modules.ServiceError) void {
        self.failure = err;
        self.state = .failed;
    }

    fn on_poll(context: *anyopaque) void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        const scheduler = self.scheduler.?;
        const now = scheduler.current_time_ms();
        if (self.state == .waiting) self.check_storage(now);
        if (self.state == .running or self.state == .draining) {
            for (self.runs[0..self.config.concurrency], 0..) |*run, index| run.advance(@intCast(index));
        }
        if (self.state == .running) {
            if (!self.maintenance_active) {
                const sampled = features.metrics and self.config.diagnostics.metrics != null;
                if (self.control.take(&self.config, now, sampled)) |action| self.maintain(action);
            }
            self.claim(now);
        }
        if (self.state == .draining and on_drained(self)) return;
        if (self.state == .failed or self.state == .stopped) return;
        scheduler.schedule_after(&self.poll, timers.tick_ms, on_poll, self);
    }

    fn check_storage(self: *Jobs, now: u64) void {
        if (now >= self.startup_deadline_ms) return self.fail(error.DeadlineExceeded);
        if (self.maintenance_active or !self.backend.ready()) return;
        if (self.config.migrations) |migrations| {
            if (migrations.state != .ready) return;
        }
        self.maintain(.probe);
    }

    fn maintain(self: *Jobs, action: types.Action) void {
        self.maintenance_active = true;
        self.backend.submit(&self.maintenance, action, self, on_maintenance) catch |err| {
            on_maintenance(self, .{ .failure = err });
        };
    }

    fn on_maintenance(context: *anyopaque, outcome: types.Outcome) void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        self.maintenance_active = false;
        if (self.state == .failed or self.state == .stopped) return;
        // A probe can finish between its deadline and the next wheel tick.
        if (self.state == .waiting and self.scheduler.?.current_time_ms() >= self.startup_deadline_ms)
            return self.fail(error.DeadlineExceeded);
        observation.observe(self.config.diagnostics, outcome);
        switch (outcome) {
            .failure => |err| {
                self.last_error = err;
                if (self.state != .waiting or err == error.Busy or err == error.NotReady) return;
                self.fail(error.ConnectionFailed);
            },
            .ready => if (self.state == .waiting) {
                self.state = .running;
            },
            .cursor => |cursor| self.control.on_cursor(&self.config, cursor) catch |err| {
                self.last_error = err;
            },
            .stats, .recovered, .scheduled => {},
            else => self.last_error = error.InvalidRow,
        }
    }

    fn claim(self: *Jobs, now: u64) void {
        for (self.runs[0..self.config.concurrency]) |*run| {
            if (self.state != .running or now < self.next_claim_ms) break;
            if (run.slot.phase != .free or run.active != null) continue;
            run.finish_retry_ms = 0;
            run.submit(.{ .claim = .{
                .owner = self.config.owner,
                .lease_ms = self.config.lease_ms,
                .dest = &run.slot.job,
            } });
        }
    }

    fn sample_pool(self: *const Jobs) void {
        if (!features.metrics) return;
        const registry = self.config.diagnostics.metrics orelse return;
        var active: u64 = 0;
        for (self.runs[0..self.config.concurrency]) |*run| {
            if (run.slot.phase != .free) active += 1;
        }
        metrics.set_pool(registry, .jobs, active, self.config.concurrency);
    }

    fn on_quiesce(context: *anyopaque, deadline_ms: u64) void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        if (self.state != .running and self.state != .waiting) return;
        self.state = .draining;
        const scheduler = self.scheduler.?;
        const now = scheduler.current_time_ms();
        // Keep part of the shared grace window for asynchronous lease releases.
        const reserve = @min((deadline_ms -| now) / 2, self.config.release_reserve_ms);
        self.release_at_ms = deadline_ms - reserve;
        self.drain_deadline_ms = deadline_ms;
        for (self.runs[0..self.config.concurrency]) |*run| {
            run.finish_retry_ms = @min(run.finish_retry_ms, self.release_at_ms);
            run.slot.quiesce(self.release_at_ms);
        }
        scheduler.schedule_after(&self.poll, 1, on_poll, self);
    }

    fn on_drained(context: *anyopaque) bool {
        const self: *Jobs = @ptrCast(@alignCast(context));
        if (self.scheduler == null) return true;
        if (self.maintenance_active or self.enqueues != 0) return false;
        for (self.runs[0..self.config.concurrency]) |*run| {
            if (run.active != null or run.slot.phase != .free) return false;
        }
        return true;
    }

    fn on_stop(context: *anyopaque, _: *const modules.WorkerContext) void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        self.state = .stopped;
        const scheduler = self.scheduler orelse return;
        _ = scheduler.cancel(&self.poll);
        _ = scheduler.unwatch_failure(&self.watcher);
        self.cancel_work();
    }

    fn cancel_work(self: *Jobs) void {
        for (self.runs[0..self.config.concurrency]) |*run| {
            if (run.slot.phase != .free) self.last_error = error.Stopping;
            run.slot.retire();
            run.activity.finish(self.io, .failed);
            if (run.active != null) self.cancel_query(&run.request);
        }
        if (self.maintenance_active) self.cancel_query(&self.maintenance);
        self.sample_pool();
    }

    fn cancel_query(self: *Jobs, request: *storage.Operation) void {
        // SQLite has no asynchronous completions. SQL.stop also closes the
        // PostgreSQL pool if a request is already finishing or cancellation fails.
        if (self.backend != .postgres) return;
        self.backend.postgres.cancel(&request.postgres) catch |err| {
            self.last_error = err;
        };
    }

    fn on_deinit(context: *anyopaque) void {
        const self: *Jobs = @ptrCast(@alignCast(context));
        std.debug.assert(on_drained(self));
        std.debug.assert(self.poll.owner == null);
        self.scheduler = null;
    }
};

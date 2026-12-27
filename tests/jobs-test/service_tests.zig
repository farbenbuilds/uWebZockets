const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const uz = support.public_api;
const jobs = uz.jobs;
const worker = @import("worker.zig");
const Worker = worker.Worker;
const Capture = worker.Capture;

const Mode = enum { complete, pending, fail_once, fail };
const Recorder = struct {
    mode: Mode = .complete,
    calls: usize = 0,
    cancellations: usize = 0,
    last_attempt: u8 = 0,
    valid_context: bool = false,
    tokens: [jobs.max_concurrency]?jobs.Completion = @splat(null),

    fn run(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.last_attempt = job.attempt;
        self.valid_context = job.id > 0 and job.attempt <= job.max_attempts and
            job.deadline_ms > support.jobs_execution.now_ms(job.io) and !job.completion.is_canceled() and
            std.mem.eql(u8, job.kind, "report") and std.mem.eql(u8, job.payload, "private\x00payload");
        switch (self.mode) {
            .pending => {
                self.tokens[job.index] = job.completion;
                return .{ .pending = .{ .context = self, .cancel = cancel } };
            },
            .fail_once => if (job.attempt == 1) return error.Failed,
            .fail => return error.Failed,
            .complete => {},
        }
        return .completed;
    }

    fn cancel(context: *anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.cancellations += 1;
    }

    fn binding(self: *Recorder) jobs.Handler {
        return .{ .kind = "report", .context = self, .run = run };
    }
};

const report = jobs.Enqueue{ .kind = "report", .payload = "private\x00payload", .idempotency_key = "private-key" };

test "jobs: worker startup and dispatch avoid scanning the queued backlog" {
    var handler = Recorder{};
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{ .owner = 8, .handlers = &handlers });
    defer app.deinit();
    // Seed the queue before the event loop performs its first readiness check.
    for (0..512) |_| try app.db.exec(worker.backlog, &.{});
    app.db.max_vm_steps = 1000;
    try app.ready();
    while (handler.calls == 0) try app.step();
    try app.drain(500);
    try testing.expect(handler.calls > 0);
    try testing.expectEqual(null, app.queue.last_error);
}

test "jobs: worker transaction remains provisional until commit and detached enqueue is explicit" {
    var handler = Recorder{};
    var app = Worker{};
    const handlers = [_]jobs.Handler{handler.binding()};
    try app.start(.{ .owner = 8, .handlers = &handlers, .poll_ms = 5 });
    defer app.deinit();
    try testing.expectError(error.NotReady, worker.enqueue(&app.queue, report));
    try app.ready();
    var op = jobs.EnqueueOperation{};
    var capture = Capture{};
    const tx = jobs.Transaction{ .sqlite = &app.db };
    try testing.expectError(error.InvalidTransaction, app.queue.enqueue(&op, tx, report, &capture, Capture.receive));
    try app.db.exec(worker.begin, &.{});
    try testing.expectError(error.InvalidTransaction, worker.enqueue(&app.queue, report));
    try app.queue.enqueue(&op, tx, report, &capture, Capture.receive);
    try testing.expectEqual(1, capture.calls);
    try testing.expect(capture.inserted);
    try app.db.exec(worker.rollback, &.{});
    try testing.expectEqual(0, try app.count("queued"));
    try app.db.exec(worker.begin, &.{});
    try app.queue.enqueue(&op, tx, report, &capture, Capture.receive);
    try app.db.exec(worker.commit, &.{});
    try testing.expectEqual(2, capture.calls);
    try testing.expect(!try worker.enqueue(&app.queue, report));
    while (try app.count("completed") == 0) try app.step();
    try testing.expectEqual(1, handler.calls);
    try testing.expect(handler.valid_context);
    try app.drain(1_000);
    try testing.expectError(error.Stopping, worker.enqueue(&app.queue, report));
}

test "jobs: concurrency caps claims and graceful shutdown allows completion then releases the remaining lease" {
    var handler: Recorder = .{ .mode = .pending };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{
        .owner = 9,
        .handlers = &handlers,
        .concurrency = 2,
        .poll_ms = 5,
        .release_reserve_ms = 50,
    });
    defer app.deinit();
    try app.ready();
    for (0..3) |_| try testing.expect(try worker.enqueue(&app.queue, .{ .kind = "report" }));
    while (handler.calls < 2) try app.step();
    try testing.expectEqual(2, try app.count("leased"));
    try testing.expectEqual(1, try app.count("queued"));
    app.modules.quiesce(app.scheduler.current_time_ms() + 100);
    try testing.expect(!app.modules.drained());
    try handler.tokens[0].?.finish(.completed);
    while (!app.modules.drained()) try app.step();
    try testing.expectEqual(1, try app.count("completed"));
    try testing.expectEqual(2, try app.count("queued"));
    try testing.expectEqual(0, try app.count("leased"));
    try testing.expectEqual(2, handler.calls);
    try testing.expectEqual(1, handler.cancellations);
    try testing.expectError(error.StaleCompletion, handler.tokens[1].?.finish(.completed));
}

test "jobs: execution errors retry up to max attempts and unregistered jobs become dead letters" {
    var handler: Recorder = .{ .mode = .fail_once };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{ .owner = 12, .handlers = &handlers, .poll_ms = 5, .retry = .{ .initial_ms = 10, .max_ms = 20 } });
    defer app.deinit();
    try app.ready();
    try testing.expect(try worker.enqueue(&app.queue, report));
    while (try app.count("completed") == 0) try app.step();
    try testing.expectEqual(2, handler.last_attempt);
    handler.mode = .fail;
    try testing.expect(try worker.enqueue(&app.queue, .{ .kind = "report", .max_attempts = 2 }));
    try testing.expect(try worker.enqueue(&app.queue, .{ .kind = "unregistered" }));
    while (try app.count("dead") < 2) try app.step();
    try testing.expectEqual(4, handler.calls);
    try testing.expectEqual(2, handler.last_attempt);
}

test "jobs: heartbeat extends an active attempt and lease loss cancels it before redelivery" {
    var handler: Recorder = .{ .mode = .pending };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{
        .owner = 10,
        .handlers = &handlers,
        .poll_ms = 5,
        .lease_ms = 250,
        .heartbeat_ms = 50,
        .recovery_ms = 20,
    });
    defer app.deinit();
    try app.ready();
    try testing.expect(try worker.enqueue(&app.queue, report));
    while (handler.calls == 0) try app.step();
    const old = handler.tokens[0].?;
    const expiry = old.slot.expires_ms;
    while (app.scheduler.current_time_ms() < expiry + 40) try app.step();
    try testing.expectEqual(1, handler.calls);
    try testing.expect(old.slot.expires_ms > expiry);
    try app.db.exec(worker.expire, &.{});
    while (handler.calls < 2) try app.step();
    try testing.expectEqual(1, handler.cancellations);
    try testing.expectEqual(2, handler.last_attempt);
    try testing.expectError(error.StaleCompletion, old.finish(.completed));
    try handler.tokens[0].?.finish(.completed);
    try app.drain(500);
    try testing.expectEqual(1, try app.count("completed"));
}

fn block_until_busy(app: *Worker) !void {
    var cursor = try app.db.query(worker.inspect, &.{.{ .value = .{ .text = "leased" } }});
    defer cursor.deinit();
    try testing.expectEqual(1, try (try cursor.next()).?.get(i64, 0));
    while (app.queue.last_error == null) try app.step();
    try testing.expectEqual(error.Busy, app.queue.last_error.?);
}

test "jobs: busy heartbeat cannot delay a subsequent completion until expiry" {
    var handler: Recorder = .{ .mode = .pending };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{
        .owner = 16,
        .handlers = &handlers,
        .lease_ms = 500,
        .heartbeat_ms = 250,
        .poll_ms = 250,
    });
    defer app.deinit();
    try app.db.exec(worker.backlog, &.{});
    while (handler.calls == 0) try app.step();
    try block_until_busy(&app);
    const token = handler.tokens[0].?;
    try token.finish(.completed);
    try app.drain(1000);
    try testing.expectEqual(1, try app.count("completed"));
}

test "jobs: busy settlement retries within the remaining shutdown grace" {
    var handler: Recorder = .{ .mode = .pending };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{
        .owner = 17,
        .handlers = &handlers,
        .poll_ms = 5_000,
        .release_reserve_ms = 400,
    });
    defer app.deinit();
    try app.db.exec(worker.backlog, &.{});
    while (handler.calls == 0) try app.step();
    const deadline = app.scheduler.current_time_ms() + 800;
    app.modules.quiesce(deadline);
    try block_until_busy(&app);
    while (!app.modules.drained() and app.scheduler.current_time_ms() < deadline) try app.step();
    try testing.expect(app.modules.drained());
    try testing.expectEqual(1, handler.cancellations);
    try testing.expectEqual(0, try app.count("leased"));
}

const features = @import("module_options");
const metrics = support.metrics;
const trace = uz.trace;

test "jobs: worker measures backlog age and counts expired final attempts under the SQLite budget" {
    if (!features.metrics) return;
    var registry: metrics.Registry = .{};
    var handler: Recorder = .{ .mode = .pending };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{
        .owner = 24,
        .handlers = &handlers,
        .recovery_ms = 20,
        .sample_ms = 10,
        .diagnostics = .{ .metrics = &registry },
    });
    defer app.deinit();
    for (0..512) |_| try app.db.exec(worker.backlog, &.{});
    app.db.max_vm_steps = 1000;
    var snapshot: metrics.Registry = .{};
    while (snapshot.jobs.queue.depth == 0) {
        try app.step();
        try testing.expectEqual(null, app.queue.last_error);
        metrics.merge(&snapshot, &registry);
    }
    try testing.expectEqual(511, snapshot.jobs.queue.depth);
    try testing.expect(snapshot.jobs.queue.oldest_age_ms > 0);
    try testing.expectEqual(1, handler.calls);
    try app.db.exec(worker.expire, &.{});
    while (snapshot.jobs.events[@backingInt(metrics.JobEvent.lease_expired)] == 0) {
        try app.step();
        snapshot = .{};
        metrics.merge(&snapshot, &registry);
    }
    try testing.expectEqual(1, snapshot.jobs.events[@backingInt(metrics.JobEvent.lease_expired)]);
    try testing.expectEqual(1, snapshot.jobs.events[@backingInt(metrics.JobEvent.dead)]);
    try app.drain(500);
}

fn entropy(_: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    @memset(bytes, 0x64);
}

test "jobs: execution spans contain no kind, payload or key and gauges clear after retries" {
    if (!features.trace) return;
    var slots: [4]trace.Slot = @splat(.{});
    var spans: [5]trace.Span = undefined;
    var tracer = trace.Worker{
        .slots = &slots,
        .queue = .{ .storage = &spans },
        .entropy = .{ .fill = entropy },
    };
    var registry: metrics.Registry = .{};
    var handler: Recorder = .{ .mode = .fail_once };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{
        .owner = 33,
        .handlers = &handlers,
        .poll_ms = 5,
        .retry = .{ .initial_ms = 10, .max_ms = 20 },
        .diagnostics = .{ .metrics = if (features.metrics) &registry else {}, .tracer = &tracer },
    });
    defer app.deinit();
    try app.ready();
    try testing.expect(try worker.enqueue(&app.queue, report));
    try testing.expect(!try worker.enqueue(&app.queue, report));
    while (try app.count("completed") == 0) try app.step();
    try app.drain(250);
    try testing.expectEqual(4, trace.pending(&tracer.queue));
    for ([_]trace.Status{ .ok, .ok, .failed, .ok }, 0..) |status, i| {
        var span: trace.Span = undefined;
        try testing.expect(trace.pop(&tracer.queue, &span));
        try testing.expectEqualStrings(if (i < 2) "job.enqueue" else "job.execute", span.name[0..span.name_len]);
        try testing.expectEqual(if (i < 2) trace.Kind.producer else trace.Kind.consumer, span.kind);
        try testing.expectEqual(status, span.status);
        try testing.expect(span.end_ns >= span.start_ns);
        try testing.expectEqual(0, span.attribute_count);
        try testing.expectEqual(0, span.event_count);
    }
    if (!features.metrics) return;
    try testing.expectEqual(1, metrics.get(&registry, .jobs_enqueued));
    try testing.expectEqual(1, metrics.get(&registry, .jobs_completed));
    try testing.expectEqual(1, metrics.get(&registry, .jobs_failed));
    try testing.expectEqual(0, metrics.diagnostics(&registry, .jobs).active);
    var buffer: [metrics.render_capacity]u8 = undefined;
    const text = try metrics.render(&registry, .prometheus, null, &buffer);
    try testing.expect(std.mem.find(u8, text, "uwz_jobs_claimed_total 2\n") != null);
    try testing.expect(std.mem.find(u8, text, "uwz_jobs_retried_total 1\n") != null);
    try testing.expect(std.mem.find(u8, text, "private") == null);
    try testing.expect(std.mem.find(u8, text, "report") == null);
}

test "jobs: interval schedules run through the worker wheel and stop with the service" {
    var handler: Recorder = .{};
    const handlers = [_]jobs.Handler{handler.binding()};
    const schedules = [_]jobs.Schedule{.{
        .name = "daily-report",
        .job = .{ .kind = "report" },
        .first_run_at_ms = 1,
        .interval_ms = 3_600_000,
        .overlap = .skip,
        .missed = .coalesce,
    }};
    var app = Worker{};
    try app.start(.{ .owner = 15, .handlers = &handlers, .schedules = &schedules, .poll_ms = 5 });
    defer app.deinit();
    try app.ready();
    while (try app.count("completed") == 0) try app.step();
    try app.drain(500);
    try testing.expectEqual(1, handler.calls);
    try testing.expectEqual(0, try app.count("queued"));
}

test "jobs: startup rejects invalidated registrations before taking timer ownership" {
    var handler = Recorder{};
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{ .owner = 36, .handlers = &handlers });
    defer app.deinit();
    var bindings = handlers;
    for (0..2) |index| {
        bindings = handlers;
        var other = try jobs.Jobs.init(.{ .sqlite = &app.store }, .{ .owner = 37, .handlers = &bindings });
        var modules = uz.modules.Registry{};
        defer modules.deinit();
        defer modules.stop(&app.context);
        try modules.provide(other.hooks());
        if (index == 0) bindings[0].kind = "" else other.config.concurrency = jobs.max_concurrency + 1;
        try testing.expectError(error.InvalidConfiguration, modules.start(&app.context));
        try testing.expect(other.poll.owner == null and other.watcher.owner == null);
    }
}

test "jobs: reject a scheduler bound to a different worker before registering any timer" {
    var handler = Recorder{};
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    const config = jobs.Config{ .owner = 34, .handlers = &handlers };
    try app.start(config);
    defer app.deinit();
    var other = try support.loop.init();
    defer support.loop.deinit(&other);
    var second = try jobs.Jobs.init(.{ .sqlite = &app.store }, config);
    var worker_context = app.context;
    worker_context.loop = &other;
    const hooks = second.hooks();
    defer hooks.stop(hooks.context, &worker_context);
    try testing.expectError(error.InvalidConfiguration, hooks.start(hooks.context, &worker_context));
    try testing.expect(second.poll.owner == null and second.watcher.owner == null);
}

test "jobs: a timer driver failure cancels the pending handler and detaches the wheel immediately" {
    var handler: Recorder = .{ .mode = .pending };
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{ .owner = 35, .handlers = &handlers, .poll_ms = 5 });
    defer app.deinit();
    try app.ready();
    try testing.expect(try worker.enqueue(&app.queue, report));
    while (handler.calls == 0) try app.step();
    app.scheduler.record_tick_error(error.Unexpected);
    try testing.expectEqual(1, handler.cancellations);
    try testing.expectEqual(.failed, app.queue.state);
    try testing.expectEqual(error.Unexpected, app.modules.check_failure().?.err);
    try testing.expectEqual(null, app.queue.poll.owner);
    try testing.expectEqual(null, app.queue.watcher.owner);
    try testing.expectError(error.StaleCompletion, handler.tokens[0].?.finish(.completed));
    try testing.expectEqual(1, try app.count("leased"));
}

test "jobs: sqlite service rejects a transaction borrowed from another connection" {
    var handler = Recorder{};
    const handlers = [_]jobs.Handler{handler.binding()};
    var app = Worker{};
    try app.start(.{ .owner = 36, .handlers = &handlers });
    defer app.deinit();
    try app.ready();
    var other = Worker{};
    try other.start(.{ .owner = 37, .handlers = &handlers });
    defer other.deinit();
    try other.ready();
    try app.db.exec(worker.begin, &.{});
    try other.db.exec(worker.begin, &.{});
    var op = jobs.EnqueueOperation{};
    var result = Capture{};
    try testing.expectError(error.InvalidTransaction, app.queue.enqueue(&op, .{ .sqlite = &other.db }, report, &result, Capture.receive));
    try app.db.exec(worker.commit, &.{});
    try other.db.exec(worker.commit, &.{});
    try testing.expectEqual(0, result.calls);
    try testing.expectEqual(0, try app.count("queued"));
    try testing.expectEqual(0, try other.count("queued"));
}

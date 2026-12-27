//! Register real SQL, migration and queue owners on a running App.
const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const uz = support.public_api;
const sql = uz.sql;
const jobs = uz.jobs;
const fixture = @import("../sql-test/sql_test_support.zig");
const ownership = @import("../sql-test/sql_allocation_ownership_tests.zig");
const statement = @import("postgres_tests.zig").statement;
const App = support.app.configured_app_with_timeout(1, 1024, 4096, 0);
const lifecycle = uz.modules;

const migrations = [_]sql.migrate.Migration{
    sql.migrate.embedded(1, "application", "CREATE TABLE app_orders (id bigint PRIMARY KEY)"),
    jobs.postgres.migration(2),
};

/// The first execution stays pending through shutdown. A fresh connection
/// must see its release before the original lease could possibly expire.
const Probe = struct {
    app: *App,
    db: *sql.Db,
    queue: *jobs.Jobs,
    migration: *sql.MigrationService,
    deadline_ms: u64 = 0,
    poll: support.timer_wheel.TimerNode = .{},
    started: bool = false,
    submitted: bool = false,
    busy: bool = false,
    committed: bool = false,
    canceled_while_ready: bool = false,
    calls: usize = 0,
    failure: bool = false,
    tx: sql.Tx = undefined,
    query: sql.Query = undefined,
    pending: jobs.EnqueueOperation = .{},

    fn hooks(self: *Probe) lifecycle.ServiceHooks {
        return .{ .name = "probe", .context = self, .start = start, .stop = stop };
    }

    fn start(context: *anyopaque, _: *const lifecycle.WorkerContext) lifecycle.ServiceError!void {
        const self: *Probe = @ptrCast(@alignCast(context));
        const scheduler = self.db.scheduler orelse return error.InvalidConfiguration;
        self.deadline_ms = scheduler.current_time_ms() + 7_000;
        scheduler.schedule_after(&self.poll, 1, tick, self);
    }

    fn stop(context: *anyopaque, _: *const lifecycle.WorkerContext) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (self.db.scheduler) |scheduler| _ = scheduler.cancel(&self.poll);
    }

    fn fail(self: *Probe) void {
        self.failure = true;
        self.app.request_shutdown();
    }

    fn tick(context: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        const scheduler = self.db.scheduler.?;
        if (scheduler.current_time_ms() >= self.deadline_ms) return self.fail();
        scheduler.schedule_after(&self.poll, 5, tick, self);
        if (self.started or self.app.service_readiness() != null) return;
        if (self.migration.state != .ready or self.queue.state != .running) return self.fail();
        self.started = true;
        const lease = self.db.acquire() catch return self.fail();
        self.tx = sql.Tx.init(self.db, lease) catch return self.fail();
        self.query = .{ .statement = .{ .name = "", .sql = "" }, .context = self, .callback = began };
        self.tx.begin(&self.query) catch self.fail();
    }

    fn began(context: *anyopaque, result: sql.QueryOutcome) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (result == .failure) return self.fail();
        self.query = .{
            .statement = .{ .name = "", .sql = "INSERT INTO app_orders (id) VALUES (7)" },
            .context = self,
            .callback = insert_job,
        };
        self.tx.query(&self.query) catch self.fail();
    }

    fn insert_job(context: *anyopaque, result: sql.QueryOutcome) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (result == .failure) return self.fail();
        const job = jobs.Enqueue{ .kind = "receipt", .payload = "7", .idempotency_key = "order-7" };
        self.queue.enqueue(&self.pending, .{ .postgres = &self.tx }, job, self, inserted) catch return self.fail();
        self.submitted = true;
        self.queue.enqueue_detached(&self.pending, job, self, inserted) catch |err| {
            self.busy = err == error.Busy;
            return;
        };
        self.fail();
    }

    fn inserted(context: *anyopaque, result: jobs.Error!bool) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (!(result catch return self.fail())) return self.fail();
        self.query = .{ .statement = .{ .name = "", .sql = "" }, .context = self, .callback = on_commit };
        self.tx.commit(&self.query) catch self.fail();
    }

    fn on_commit(context: *anyopaque, result: sql.QueryOutcome) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        if (result == .failure) return self.fail();
        self.committed = true;
    }

    fn run(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (!std.mem.eql(u8, job.payload, "7") or job.attempt != 1) self.failure = true;
        self.app.request_shutdown();
        return .{ .pending = .{ .context = self, .cancel = cancel } };
    }

    fn cancel(context: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.canceled_while_ready = self.db.ready() and self.queue.state == .draining;
    }
};

test "jobs: postgres App commits an order and job together then drains its lease before SQL stops" {
    var admin = try fixture.LiveDb.init();
    defer admin.deinit();
    try admin.start();
    _ = try statement(&admin, "CREATE DATABASE uwz_jobs_app");
    defer _ = statement(&admin, "DROP DATABASE uwz_jobs_app") catch @panic("jobs fixture cleanup failed");
    var config = admin.db.config;
    config.database = "uwz_jobs_app";
    var supplied = ownership.SuppliedAllocator{};
    var owner = try sql.Sql.init(supplied.allocator(), config);
    var transferred = false;
    defer if (!transferred) owner.db.deinit();
    var migration = try sql.MigrationService.init(&owner.db, &migrations, .{});
    var app = try App.init(testing.io);
    defer app.deinit();
    app.worker_config.drain_grace_ms = 500;
    var queue: jobs.Jobs = undefined;
    var probe = Probe{ .app = &app, .db = &owner.db, .queue = &queue, .migration = &migration };
    const handlers = [_]jobs.Handler{.{ .kind = "receipt", .context = &probe, .run = Probe.run }};
    var store = jobs.postgres.Store{ .db = &owner.db };
    queue = try jobs.Jobs.init(.{ .postgres = &store }, .{
        .owner = 23,
        .handlers = &handlers,
        .migrations = &migration,
        .poll_ms = 5,
        .lease_ms = 60_000,
        .heartbeat_ms = 50,
        .release_reserve_ms = 200,
    });
    try app.provide(owner.hooks());
    transferred = true;
    try app.provide(migration.hooks());
    try app.provide(queue.hooks());
    try app.provide(probe.hooks());
    try app.listen("127.0.0.1", 0);
    // Deny every subsequent allocation through the supplied SQL allocator.
    supplied.arm();
    try app.run();
    try testing.expect(!probe.failure and probe.submitted and probe.busy and probe.committed);
    try testing.expectEqual(2, migration.applied);
    try testing.expectEqual(1, probe.calls);
    try testing.expect(probe.canceled_while_ready);
    try testing.expectEqual(.stopped, queue.state);
    try testing.expectEqual(null, queue.last_error);
    try testing.expect(owner.db.drained());
    try testing.expectEqual(ownership.Attempts{}, supplied.window);
    app.deinit();
    try ownership.expect_released(&supplied);

    var verify = try fixture.LiveDb.init();
    defer verify.deinit();
    verify.db.config.database = config.database;
    try verify.start();
    const result = try statement(&verify,
        \\SELECT count(*) FROM public.uwz_jobs j JOIN app_orders o ON o.id = 7
        \\WHERE j.state='queued' AND j.attempts=1 AND j.lease_owner IS NULL
        \\AND j.leased_until IS NULL AND j.last_error='shutdown' AND j.idempotency_key='order-7'
    );
    try testing.expectEqual(1, result.integer);
}

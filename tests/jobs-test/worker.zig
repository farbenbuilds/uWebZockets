//! Drive the real timer wheel and service registry with a private SQLite queue.
const std = @import("std");
const support = @import("test_support");
const uz = support.public_api;
const jobs = uz.jobs;
const sql = uz.sql;
const testing = std.testing;

pub const begin = 0;
pub const commit = 1;
pub const rollback = 2;
pub const inspect = 3;
pub const expire = 4;
pub const backlog = 5;
const offset = 6;

pub const Worker = struct {
    statements: [offset + jobs.sqlite.statement_count]sql.sqlite.Prepared = undefined,
    lookaside: [64 * 1024]u8 align(8) = undefined,
    db: sql.sqlite.Db = undefined,
    store: jobs.sqlite.Store = undefined,
    loop: support.loop.Loop = undefined,
    scheduler: support.timer.Scheduler = undefined,
    modules: uz.modules.Registry = .{},
    settings: uz.ServerConfig = .{},
    context: uz.modules.WorkerContext = undefined,
    queue: jobs.Jobs = undefined,
    until_ms: u64 = 0,

    pub fn start(self: *Worker, config: jobs.Config) !void {
        self.db = try sql.sqlite.Db.init(.{}, &self.statements, &self.lookaside);
        errdefer self.db.deinit();
        var failure: sql.migrate_sqlite.Failure = .{};
        _ = try sql.migrate_sqlite.run(&self.db, &.{jobs.sqlite.migration(1)}, &failure);
        try self.db.prepare(begin, "BEGIN IMMEDIATE");
        try self.db.prepare(commit, "COMMIT");
        try self.db.prepare(rollback, "ROLLBACK");
        try self.db.prepare(inspect, "SELECT count(*) FROM uwz_jobs WHERE state=?");
        try self.db.prepare(expire, "UPDATE uwz_jobs SET leased_until=1 WHERE state='leased'");
        try self.db.prepare(backlog,
            \\INSERT INTO uwz_jobs(kind,payload,max_attempts,run_at,created_at,updated_at)
            \\VALUES('report',X'',1,1,1,1)
        );
        self.store = try jobs.sqlite.Store.prepare(&self.db, offset);
        self.db.seal();
        self.loop = try support.loop.init();
        errdefer support.loop.deinit(&self.loop);
        self.scheduler = try support.timer.Scheduler.init(testing.io);
        errdefer self.scheduler.deinit();
        self.context = .{
            .io = testing.io,
            .worker_index = 0,
            .config = &self.settings,
            .loop = &self.loop,
            .scheduler = &self.scheduler,
        };
        self.queue = try jobs.Jobs.init(.{ .sqlite = &self.store }, config);
        try self.modules.provide(self.queue.hooks());
        errdefer self.modules.deinit();
        self.scheduler.start(&self.loop);
        errdefer self.stop_loop();
        try self.modules.start(&self.context);
        self.until_ms = self.scheduler.current_time_ms() + 5_000;
    }

    pub fn step(self: *Worker) !void {
        if (self.scheduler.current_time_ms() >= self.until_ms) return error.WorkerTimeout;
        try self.loop.xev_loop.run(.once);
        if (self.modules.check_failure()) |failure| return failure.err;
    }

    pub fn ready(self: *Worker) !void {
        while (self.modules.readiness() != null) try self.step();
    }

    pub fn drain(self: *Worker, grace: u32) !void {
        self.modules.quiesce(self.scheduler.current_time_ms() + grace);
        while (!self.modules.drained()) try self.step();
    }

    pub fn count(self: *Worker, state: []const u8) !i64 {
        var rows = try self.db.query(inspect, &.{.{ .value = .{ .text = state } }});
        defer rows.deinit();
        const row = (try rows.next()).?;
        return row.get(i64, 0);
    }

    fn stop_loop(self: *Worker) void {
        self.modules.stop(&self.context);
        self.scheduler.stop(&self.loop);
        self.loop.xev_loop.run(.until_done) catch @panic("jobs worker failed to drain");
    }

    pub fn deinit(self: *Worker) void {
        self.stop_loop();
        self.modules.deinit();
        self.scheduler.deinit();
        support.loop.deinit(&self.loop);
        self.db.deinit();
    }
};

pub const Capture = struct {
    calls: usize = 0,
    inserted: bool = false,
    failure: ?jobs.Error = null,

    pub fn receive(context: *anyopaque, result: jobs.Error!bool) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.inserted = result catch |err| {
            self.failure = err;
            return;
        };
    }
};

pub fn enqueue(queue: *jobs.Jobs, job: jobs.Enqueue) !bool {
    var op: jobs.EnqueueOperation = .{};
    var capture: Capture = .{};
    try queue.enqueue_detached(&op, job, &capture, Capture.receive);
    try testing.expectEqual(1, capture.calls);
    if (capture.failure) |failure| return failure;
    return capture.inserted;
}

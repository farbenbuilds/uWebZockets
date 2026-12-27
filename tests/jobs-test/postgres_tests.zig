const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const sql = support.sql;
const jobs = support.public_api.jobs;
const pg = jobs.postgres;
const fixture = @import("../sql-test/sql_test_support.zig");

// A full claim has one seven-column DataRow and a single UPDATE response.
const claim_limits: sql.Limits = .{
    .max_field_bytes = jobs.max_payload_bytes,
    .max_message_bytes = 4343,
    .max_response_bytes = 4572,
    .max_columns = 7,
    .max_parameters = 8,
    .max_rows = 1,
};

/// Keep the adapter's migration history isolated from the other SQL suites.
const Database = struct {
    admin: fixture.LiveDb,
    live: fixture.LiveDb,
    store: pg.Store,
    migration_outcome: ?sql.migrate_pg.Outcome = null,

    fn start(self: *Database) !void {
        self.admin = try fixture.LiveDb.init();
        errdefer self.admin.deinit();
        try self.admin.start();
        _ = try statement(&self.admin, "CREATE DATABASE uwz_jobs_test");
        errdefer self.drop();
        self.live = try fixture.LiveDb.init();
        errdefer self.live.deinit();
        self.live.db.config.database = "uwz_jobs_test";
        self.live.db.config.limits = claim_limits;
        try self.live.start();
        self.store = .{ .db = &self.live.db };
        try self.store.validate();
        self.migration_outcome = null;
        const migrations = [_]sql.migrate.Migration{pg.migration(1)};
        var runner: sql.migrate_pg.Runner = .{
            .db = &self.live.db,
            .migrations = &migrations,
            .context = self,
            .callback = migrated,
        };
        const deadline = self.live.scheduler.current_time_ms() + 5000;
        try runner.start(deadline);
        errdefer drain(&self.live);
        while (self.migration_outcome == null) {
            if (self.live.scheduler.current_time_ms() >= deadline) return error.MigrationTimeout;
            try self.live.loop.xev_loop.run(.once);
        }
        switch (self.migration_outcome.?) {
            .failure => |failure| return failure.err,
            .applied => |count| try testing.expectEqual(1, count),
        }
    }

    fn migrated(context: *anyopaque, result: sql.migrate_pg.Outcome) void {
        const self: *Database = @ptrCast(@alignCast(context));
        std.debug.assert(self.migration_outcome == null);
        self.migration_outcome = result;
    }

    fn drop(self: *Database) void {
        _ = statement(&self.admin, "DROP DATABASE uwz_jobs_test") catch
            @panic("jobs test database cleanup failed");
    }

    fn deinit(self: *Database) void {
        self.live.deinit();
        self.drop();
        self.admin.deinit();
    }

    fn run(self: *Database, action: jobs.Action) !jobs.Outcome {
        var pending: Pending = .{};
        try self.store.submit(&pending.op, action, &pending, Pending.complete);
        return pending.wait(&self.live);
    }
};

/// Drain SQL-owned pointers before an error can unwind borrowed test storage.
fn drain(live: *fixture.LiveDb) void {
    live.db.stop();
    live.scheduler.stop(&live.loop);
    live.loop.xev_loop.run(.until_done) catch @panic("jobs SQL callbacks did not drain");
}

pub fn statement(live: *fixture.LiveDb, comptime text: []const u8) !fixture.QueryCapture {
    var capture: fixture.QueryCapture = .{};
    var request = fixture.request(text, &capture);
    try live.db.query(&request);
    errdefer drain(live);
    try live.wait(&capture);
    if (capture.failure) |failure| return failure;
    try testing.expectEqual('I', capture.status);
    return capture;
}

const Pending = struct {
    op: pg.Operation = .{},
    result: ?jobs.Outcome = null,

    fn complete(context: *anyopaque, result: jobs.Outcome) void {
        const self: *Pending = @ptrCast(@alignCast(context));
        std.debug.assert(self.result == null);
        self.result = result;
    }

    fn wait(self: *const Pending, live: *fixture.LiveDb) !jobs.Outcome {
        errdefer drain(live);
        const deadline = live.scheduler.current_time_ms() + 5000;
        while (self.result == null) {
            if (live.scheduler.current_time_ms() >= deadline) return error.JobsTimeout;
            try live.loop.xev_loop.run(.once);
        }
        return self.result.?;
    }
};

const Control = enum { begin, commit, rollback };

fn control(live: *fixture.LiveDb, tx: *sql.Tx, command: Control) !void {
    var capture: fixture.QueryCapture = .{};
    var query = fixture.request("", &capture);
    switch (command) {
        .begin => try tx.begin(&query),
        .commit => try tx.commit(&query),
        .rollback => try tx.rollback(&query),
    }
    errdefer drain(live);
    try live.wait(&capture);
    if (capture.failure) |failure| return failure;
    try testing.expectEqual(@as(u8, if (command == .begin) 'T' else 'I'), capture.status);
}

fn claim(dest: *jobs.Job, owner: i64) jobs.Action {
    return .{ .claim = .{ .dest = dest, .owner = owner, .lease_ms = 60_000 } };
}

test "jobs: postgres readiness requires the cursor table and claim columns" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    try testing.expect((try db.run(.probe)) == .ready);
    _ = try statement(&db.live, "ALTER TABLE public.uwz_job_schedules RENAME TO hidden_cursors");
    try testing.expectEqual(error.Storage, (try db.run(.probe)).failure);
    _ = try statement(&db.live, "ALTER TABLE public.hidden_cursors RENAME TO uwz_job_schedules");
    _ = try statement(&db.live, "ALTER TABLE public.uwz_jobs RENAME COLUMN payload TO hidden_payload");
    try testing.expectEqual(error.Storage, (try db.run(.probe)).failure);
}

fn unexpected_dispatch(_: *anyopaque, _: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
    return error.Failed;
}

test "jobs: postgres cannot report ready when the probe finishes past its deadline" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    var leases: [sql.pool.max_connections]sql.Lease = undefined;
    const held = leases[0..db.live.db.config.connections];
    for (held) |*lease| lease.* = try db.live.db.acquire();
    const settings = support.public_api.ServerConfig{};
    const worker = support.public_api.modules.WorkerContext{
        .worker_index = db.live.db.pool.worker_index,
        .io = testing.io,
        .loop = &db.live.loop,
        .config = &settings,
        .scheduler = &db.live.scheduler,
    };
    const handlers = [_]jobs.Handler{.{ .kind = "report", .context = &db, .run = unexpected_dispatch }};
    var queue = try jobs.Jobs.init(.{ .postgres = &db.store }, .{ .owner = 1, .handlers = &handlers });
    const hooks = queue.hooks();
    try hooks.start(hooks.context, &worker);
    defer hooks.stop(hooks.context, &worker);
    const limit = db.live.scheduler.current_time_ms() + 5000;
    while (!queue.maintenance_active) {
        if (db.live.scheduler.current_time_ms() >= limit) return error.ProbeTimeout;
        try db.live.loop.xev_loop.run(.once);
    }
    // Deliver the result between deadline and next wheel tick deterministically.
    try testing.expect(db.live.scheduler.cancel(&queue.poll));
    queue.startup_deadline_ms = db.live.scheduler.current_time_ms();
    for (held) |lease| try db.live.db.release(lease);
    while (queue.maintenance_active) {
        if (db.live.scheduler.current_time_ms() >= limit) return error.ProbeTimeout;
        try db.live.loop.xev_loop.run(.once);
    }
    try testing.expectEqual(jobs.State.failed, queue.state);
    try testing.expectEqual(error.DeadlineExceeded, queue.failure.?);
}

test "jobs: postgres committed enqueue has one concurrent claimant and fences stale owners" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    const job: jobs.Enqueue = .{
        .kind = "email'quote",
        .payload = "a\x00b\xff",
        .idempotency_key = "receipt",
    };
    var dest: [2]jobs.Job = undefined;
    for ([_]Control{ .rollback, .commit }) |command| {
        var tx = try sql.Tx.init(&db.live.db, try db.live.db.acquire());
        var pending: Pending = .{};
        try testing.expectError(error.InvalidTransaction, db.store.enqueue(
            &pending.op,
            &tx,
            job,
            &pending,
            Pending.complete,
        ));
        try testing.expect(pending.result == null);
        try control(&db.live, &tx, .begin);
        var wrong_store: pg.Store = .{ .db = &db.admin.db };
        try testing.expectError(error.InvalidTransaction, wrong_store.enqueue(
            &pending.op,
            &tx,
            job,
            &pending,
            Pending.complete,
        ));
        var stale_tx = tx;
        try db.store.enqueue(&pending.op, &tx, job, &pending, Pending.complete);
        try testing.expect((try pending.wait(&db.live)).enqueued);
        try testing.expect(!(try db.run(claim(&dest[0], 1))).claimed);
        try control(&db.live, &tx, command);
        pending.result = null;
        try testing.expectError(error.InvalidTransaction, db.store.enqueue(
            &pending.op,
            &stale_tx,
            job,
            &pending,
            Pending.complete,
        ));
        try testing.expect(pending.result == null);
        if (command == .rollback) try testing.expect(!(try db.run(claim(&dest[0], 1))).claimed);
    }

    var first: Pending = .{};
    var second: Pending = .{};
    errdefer drain(&db.live);
    try db.store.submit(&first.op, claim(&dest[0], 1), &first, Pending.complete);
    try db.store.submit(&second.op, claim(&dest[1], 2), &second, Pending.complete);
    const a = try first.wait(&db.live);
    const b = try second.wait(&db.live);
    try testing.expect(a.claimed != b.claimed);
    const won = &dest[@intFromBool(b.claimed)];
    try testing.expectEqualStrings(job.kind, won.kind());
    try testing.expectEqualStrings(job.payload, won.payload());
    try testing.expectEqualStrings(job.idempotency_key.?, won.idempotency_key().?);
    try testing.expectEqual(1, won.lease.attempt);
    try testing.expectEqual(@as(i64, if (a.claimed) 1 else 2), won.lease.owner);
    var stale = won.lease;
    stale.owner = 3;
    const denied = try db.run(.{ .finish = .{ .lease = stale, .disposition = .completed } });
    try testing.expectEqual(error.LeaseLost, denied.failure);
    const done = try db.run(.{ .finish = .{ .lease = won.lease, .disposition = .completed } });
    try testing.expectEqual(jobs.Disposition.completed, done.finished);
    try testing.expect(!(try db.run(claim(&dest[0], 3))).claimed);
}

test "jobs: postgres admission errors leave the slot idle and never invoke the callback" {
    var db = try sql.Db.init(testing.allocator, .{
        .user = "test",
        .database = "test",
        .allow_plaintext = true,
        .limits = .{ .max_message_bytes = 256, .max_response_bytes = 256 },
    });
    defer db.deinit();
    var store: pg.Store = .{ .db = &db };
    var pending: Pending = .{};
    const oversized: [jobs.max_payload_bytes + 1]u8 = @splat('p');
    const action: jobs.Action = .{ .enqueue_detached = .{
        .kind = "large",
        .payload = &oversized,
    } };
    try testing.expectError(error.PayloadTooLarge, store.submit(
        &pending.op,
        action,
        &pending,
        Pending.complete,
    ));
    try testing.expectError(error.NotReady, store.submit(
        &pending.op,
        .stats,
        &pending,
        Pending.complete,
    ));
    try testing.expectError(error.NotReady, store.cancel(&pending.op));
    try testing.expect(pending.result == null);
    try testing.expect(@sizeOf(pg.Operation) < jobs.max_payload_bytes);
}

test "jobs: postgres startup checks full-size claims, schedules and statement limits" {
    var db = try sql.Db.init(testing.allocator, .{
        .user = "test",
        .database = "test",
        .allow_plaintext = true,
        .limits = claim_limits,
        .write_bytes = 6144,
    });
    defer db.deinit();
    const store: pg.Store = .{ .db = &db };
    const limits = &db.config.limits;
    try store.validate();
    limits.max_field_bytes -= 1;
    try testing.expectError(error.InvalidConfiguration, store.validate());
    limits.* = claim_limits;
    limits.max_message_bytes -= 1;
    try testing.expectError(error.InvalidConfiguration, store.validate());
    limits.* = claim_limits;
    limits.max_response_bytes -= 1;
    try testing.expectError(error.InvalidConfiguration, store.validate());
    limits.* = claim_limits;
    limits.max_parameters -= 1;
    try testing.expectError(error.InvalidConfiguration, store.validate());
    limits.* = claim_limits;
    limits.max_columns -= 1;
    try testing.expectError(error.InvalidConfiguration, store.validate());
    limits.* = claim_limits;
    limits.max_statement_bytes = 1024;
    try testing.expectError(error.InvalidConfiguration, store.validate());
    limits.* = claim_limits;
    db.config.write_bytes = 5120;
    try testing.expectError(error.InvalidConfiguration, store.validate());
}

/// Reuse a canceled operation from its inline callback, while the pool is full.
const Resubmit = struct {
    store: *pg.Store,
    pending: Pending = .{},
    canceled: ?jobs.Outcome = null,

    fn complete(context: *anyopaque, outcome: jobs.Outcome) void {
        const self: *Resubmit = @ptrCast(@alignCast(context));
        std.debug.assert(self.canceled == null);
        self.canceled = outcome;
        const p = &self.pending;
        self.store.submit(&p.op, .stats, p, Pending.complete) catch |err| {
            p.result = .{ .failure = err };
        };
    }
};

test "jobs: postgres claims never wait behind a saturated SQL pool" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    const job = jobs.Enqueue{ .kind = "single_attempt", .max_attempts = 1 };
    try testing.expect((try db.run(.{ .enqueue_detached = job })).enqueued);
    var leases: [sql.pool.max_connections]sql.Lease = undefined;
    const held = leases[0..db.live.db.config.connections];
    for (held) |*lease| lease.* = try db.live.db.acquire();
    var dest: jobs.Job = undefined;
    var pending = Pending{};
    errdefer drain(&db.live);
    try testing.expectError(error.Busy, db.store.submit(
        &pending.op,
        claim(&dest, 1),
        &pending,
        Pending.complete,
    ));
    try testing.expectEqual(0, db.live.db.pool.waiting_count);
    for (held) |lease| try db.live.db.release(lease);
    try testing.expect((try db.run(claim(&dest, 2))).claimed);
    try testing.expectEqual(1, dest.lease.attempt);
    try testing.expectEqual(2, dest.lease.owner);
    try testing.expectEqual(null, pending.result);
}

test "jobs: postgres queued cancellation frees its slot before calling back" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    var leases: [sql.pool.max_connections]sql.Lease = undefined;
    const held = leases[0..db.live.db.config.connections];
    for (held) |*lease| lease.* = try db.live.db.acquire();
    var state: Resubmit = .{ .store = &db.store };
    errdefer drain(&db.live);
    try db.store.submit(&state.pending.op, .stats, &state, Resubmit.complete);
    try testing.expectError(error.Busy, db.store.submit(
        &state.pending.op,
        .stats,
        &state.pending,
        Pending.complete,
    ));
    try testing.expect(state.canceled == null);
    try db.store.cancel(&state.pending.op);
    try testing.expectEqual(error.Stopping, state.canceled.?.failure);
    try testing.expect(state.pending.result == null);
    for (held) |lease| try db.live.db.release(lease);
    const stats = (try state.pending.wait(&db.live)).stats;
    try testing.expectEqual(0, stats.depth);
    try testing.expectEqual(0, stats.oldest_age_ms);
    try testing.expectError(error.NotReady, db.store.cancel(&state.pending.op));
}

fn lock_first(live: *fixture.LiveDb, tx: *sql.Tx) !i64 {
    tx.* = try sql.Tx.init(&live.db, try live.db.acquire());
    try control(live, tx, .begin);
    var capture: fixture.QueryCapture = .{};
    var query = fixture.request(
        "SELECT id FROM public.uwz_jobs ORDER BY run_at, id LIMIT 1 FOR UPDATE",
        &capture,
    );
    try tx.query(&query);
    errdefer drain(live);
    try live.wait(&capture);
    if (capture.failure) |failure| return failure;
    try testing.expectEqual(1, capture.rows);
    return capture.integer;
}

test "jobs: postgres claim and bounded recovery skip a row locked by another connection" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    for ([_]i64{ 2, 1, 1, std.math.maxInt(i64) }) |at| {
        const job: jobs.Enqueue = .{ .kind = "reindex", .run_at_ms = at };
        try testing.expect((try db.run(.{ .enqueue_detached = job })).enqueued);
    }
    var dest: jobs.Job = undefined;
    var tx: sql.Tx = undefined;
    const locked = try lock_first(&db.live, &tx);
    try testing.expect((try db.run(claim(&dest, 1))).claimed);
    try testing.expect(dest.lease.id > locked);
    try control(&db.live, &tx, .rollback);
    try testing.expect((try db.run(claim(&dest, 2))).claimed);
    try testing.expectEqual(locked, dest.lease.id);
    try testing.expect((try db.run(claim(&dest, 3))).claimed);
    try testing.expect(!(try db.run(claim(&dest, 4))).claimed);
    _ = try statement(&db.live,
        \\UPDATE public.uwz_jobs SET leased_until = 1 WHERE state = 'leased'
    );
    try testing.expectEqual(locked, try lock_first(&db.live, &tx));
    try testing.expectEqual(1, (try db.run(.{ .recover = 1 })).recovered.expired);
    try testing.expectEqual(1, (try db.run(.{ .recover = 8 })).recovered.expired);
    try control(&db.live, &tx, .rollback);
    try testing.expectEqual(1, (try db.run(.{ .recover = 8 })).recovered.expired);
    try testing.expectEqual(0, (try db.run(.{ .recover = 8 })).recovered.expired);
    const stats = (try db.run(.stats)).stats;
    try testing.expectEqual(4, stats.depth);
}

test "jobs: postgres keeps binary payloads and fences expired and superseded attempts" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    const payload: [jobs.max_payload_bytes]u8 = @splat(0xff);
    const action: jobs.Action = .{ .enqueue_detached = .{
        .kind = &@as([jobs.max_kind_bytes]u8, @splat('k')),
        .payload = &payload,
        .idempotency_key = &@as([jobs.max_key_bytes]u8, @splat('i')),
        .max_attempts = 2,
    } };
    try testing.expect((try db.run(action)).enqueued);
    try testing.expect(!(try db.run(action)).enqueued);
    try testing.expectEqual(1, (try db.run(.stats)).stats.depth);
    var dest: jobs.Job = undefined;
    try testing.expect((try db.run(claim(&dest, 1))).claimed);
    const first = dest.lease;
    const renew: jobs.Action = .{ .renew = .{ .lease = first, .lease_ms = 120_000 } };
    try testing.expect((try db.run(renew)) == .renewed);
    try testing.expectEqualStrings(&payload, dest.payload());
    const expire = "UPDATE public.uwz_jobs SET leased_until = 1 WHERE state = 'leased'";
    _ = try statement(&db.live, expire);
    const done: jobs.Action = .{ .finish = .{ .lease = first, .disposition = .completed } };
    try testing.expectEqual(error.LeaseLost, (try db.run(renew)).failure);
    try testing.expectEqual(error.LeaseLost, (try db.run(done)).failure);
    const recovered = (try db.run(.{ .recover = 1 })).recovered;
    try testing.expectEqual(1, recovered.expired);
    try testing.expectEqual(0, recovered.dead);
    try testing.expect((try db.run(claim(&dest, 1))).claimed);
    try testing.expectEqual(first.id, dest.lease.id);
    try testing.expectEqual(2, dest.lease.attempt);
    try testing.expectEqual(error.LeaseLost, (try db.run(renew)).failure);
    try testing.expectEqual(error.LeaseLost, (try db.run(done)).failure);
    _ = try statement(&db.live, expire);
    const exhausted = (try db.run(.{ .recover = 2 })).recovered;
    try testing.expectEqual(1, exhausted.expired);
    try testing.expectEqual(1, exhausted.dead);
    try testing.expect(!(try db.run(claim(&dest, 1))).claimed);
    const dead = try statement(&db.live,
        \\SELECT count(*) FROM public.uwz_jobs
        \\WHERE state = 'dead' AND last_error = 'lease_expired'
        \\  AND lease_owner IS NULL AND leased_until IS NULL
    );
    try testing.expectEqual(1, dead.integer);
    try testing.expect(!(try db.run(action)).enqueued);
}

test "jobs: postgres retries use database time and stop at the attempt limit" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    var dest: jobs.Job = undefined;
    for ([_]jobs.Disposition{ .retry, .release }) |disposition| {
        const reason: jobs.Reason = if (disposition == .retry) .handler else .shutdown;
        const action: jobs.Action = .{ .enqueue_detached = .{
            .kind = "index",
            .max_attempts = 2,
        } };
        try testing.expect((try db.run(action)).enqueued);
        try testing.expect((try db.run(claim(&dest, 1))).claimed);
        try testing.expectEqual(null, dest.idempotency_key());
        var finish: jobs.Action = .{ .finish = .{
            .lease = dest.lease,
            .disposition = disposition,
            .reason = reason,
            .delay_ms = if (disposition == .retry) 60_000 else 0,
        } };
        try testing.expectEqual(disposition, (try db.run(finish)).finished);
        try testing.expectEqual(1, (try db.run(.stats)).stats.depth);
        if (disposition == .retry) {
            try testing.expect(!(try db.run(claim(&dest, 2))).claimed);
            const delay = try statement(&db.live,
                \\SELECT run_at - updated_at FROM public.uwz_jobs
                \\WHERE state = 'queued' AND last_error = 'handler'
            );
            try testing.expectEqual(60_000, delay.integer);
            _ = try statement(&db.live, "UPDATE public.uwz_jobs SET run_at = 0");
        }
        try testing.expect((try db.run(claim(&dest, 2))).claimed);
        finish.finish.lease = dest.lease;
        try testing.expectEqual(jobs.Disposition.dead, (try db.run(finish)).finished);
        try testing.expect(!(try db.run(claim(&dest, 1))).claimed);
    }
}

fn tick(overlap: jobs.Overlap, previous: ?i64, occurrence: ?i64, next: i64) jobs.Action {
    return .{ .schedule = .{
        .schedule = .{
            .name = "hourly",
            .job = .{ .kind = "summary" },
            .first_run_at_ms = 10,
            .interval_ms = 10,
            .missed = .catch_up,
            .overlap = overlap,
        },
        .expected_next_ms = previous,
        .tick_ms = occurrence,
        .next_ms = next,
    } };
}

fn race_tick(db: *Database, action: jobs.Action) !void {
    var a: Pending = .{};
    var b: Pending = .{};
    errdefer drain(&db.live);
    try db.store.submit(&a.op, action, &a, Pending.complete);
    try db.store.submit(&b.op, action, &b, Pending.complete);
    const first = (try a.wait(&db.live)).scheduled;
    const second = (try b.wait(&db.live)).scheduled;
    try testing.expect(first == .enqueued or second == .enqueued);
    try testing.expect(first == .stale or second == .stale);
}

test "jobs: postgres merges ordinary jobs with unlocked schedule heads in due order" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    try testing.expectEqual(.enqueued, (try db.run(tick(.queue, null, 10, 20))).scheduled);
    try testing.expectEqual(.enqueued, (try db.run(tick(.queue, 20, 20, 30))).scheduled);
    for ([_]i64{ 30, 10 }) |at| {
        const job = jobs.Enqueue{ .kind = "ordinary", .run_at_ms = at };
        try testing.expect((try db.run(.{ .enqueue_detached = job })).enqueued);
    }
    var dest: jobs.Job = undefined;
    var tx: sql.Tx = undefined;
    const first = try lock_first(&db.live, &tx);
    try testing.expect((try db.run(claim(&dest, 1))).claimed);
    try testing.expectEqualStrings("ordinary", dest.kind());
    const earlier = dest.lease.id;
    // A locked schedule head also blocks its later occurrences.
    try testing.expect((try db.run(claim(&dest, 2))).claimed);
    try testing.expectEqualStrings("ordinary", dest.kind());
    try testing.expect(dest.lease.id < earlier);
    try testing.expect(!(try db.run(claim(&dest, 3))).claimed);
    try control(&db.live, &tx, .rollback);
    try testing.expect((try db.run(claim(&dest, 3))).claimed);
    try testing.expectEqual(first, dest.lease.id);
    try testing.expect(!(try db.run(claim(&dest, 4))).claimed);
}

test "jobs: postgres races a schedule cursor and serializes delayed retries" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    const cursor: jobs.Action = .{ .cursor = "hourly" };
    const initial = (try db.run(cursor)).cursor;
    try testing.expectEqual(null, initial.next_ms);
    try testing.expect(initial.now_ms > 0);
    const missing = try db.run(tick(.queue, 20, 20, 30));
    try testing.expectEqual(jobs.Scheduled.stale, missing.scheduled);
    try race_tick(&db, tick(.queue, null, 10, 20));
    try race_tick(&db, tick(.queue, 20, 20, 30));
    try testing.expectEqual(30, (try db.run(cursor)).cursor.next_ms.?);
    try testing.expectEqual(2, (try db.run(.stats)).stats.depth);
    var dest: jobs.Job = undefined;
    try testing.expect((try db.run(claim(&dest, 1))).claimed);
    const lease = dest.lease;
    try testing.expect(!(try db.run(claim(&dest, 2))).claimed);
    const retry = try db.run(.{ .finish = .{
        .lease = lease,
        .disposition = .retry,
        .reason = .handler,
        .delay_ms = 60_000,
    } });
    try testing.expectEqual(jobs.Disposition.retry, retry.finished);
    try testing.expect(!(try db.run(claim(&dest, 2))).claimed);
    _ = try statement(&db.live, "UPDATE public.uwz_jobs SET run_at = 100 WHERE scheduled_at = 10");
    try testing.expect((try db.run(claim(&dest, 2))).claimed);
    try testing.expectEqual(lease.id, dest.lease.id);
    const done = try db.run(.{ .finish = .{ .lease = dest.lease, .disposition = .completed } });
    try testing.expectEqual(jobs.Disposition.completed, done.finished);
    try testing.expect((try db.run(claim(&dest, 2))).claimed);
    try testing.expect(dest.lease.id > lease.id);
}

test "jobs: postgres skip and replace advance once and a missed tick creates no work" {
    var db: Database = undefined;
    try db.start();
    defer db.deinit();
    const first = try db.run(tick(.skip, null, 10, 20));
    try testing.expectEqual(jobs.Scheduled.enqueued, first.scheduled);
    const skipped = try db.run(tick(.skip, 20, 20, 30));
    try testing.expectEqual(jobs.Scheduled.skipped, skipped.scheduled);
    try testing.expectEqual(1, (try db.run(.stats)).stats.depth);
    var dest: jobs.Job = undefined;
    try testing.expect((try db.run(claim(&dest, 1))).claimed);
    const lease = dest.lease;
    const missed = try db.run(tick(.replace, 30, null, 60));
    try testing.expectEqual(jobs.Scheduled.skipped, missed.scheduled);
    try testing.expectEqual(0, (try db.run(.stats)).stats.depth);
    const renewal: jobs.Action = .{ .renew = .{ .lease = lease, .lease_ms = 60_000 } };
    try testing.expect((try db.run(renewal)) == .renewed);
    _ = try statement(&db.live,
        \\ALTER TABLE public.uwz_jobs ADD CONSTRAINT test_failure CHECK (scheduled_at <> 60)
    );
    const failed = try db.run(tick(.replace, 60, 60, 70));
    try testing.expectEqual(error.Storage, failed.failure);
    try testing.expectEqual(60, (try db.run(.{ .cursor = "hourly" })).cursor.next_ms.?);
    try testing.expect((try db.run(renewal)) == .renewed);
    _ = try statement(&db.live, "ALTER TABLE public.uwz_jobs DROP CONSTRAINT test_failure");
    try race_tick(&db, tick(.replace, 60, 60, 70));
    try testing.expectEqual(error.LeaseLost, (try db.run(renewal)).failure);
    try testing.expectEqual(1, (try db.run(.stats)).stats.depth);
    try testing.expectEqual(70, (try db.run(.{ .cursor = "hourly" })).cursor.next_ms.?);
    const canceled = try statement(&db.live,
        \\SELECT count(*) FROM public.uwz_jobs
        \\WHERE state = 'canceled' AND lease_owner IS NULL AND leased_until IS NULL
        \\AND last_error = 'replaced'
    );
    try testing.expectEqual(1, canceled.integer);
}

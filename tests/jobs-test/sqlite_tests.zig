//! Use the real SQLite migration and a sealed connection for every queue operation.
const std = @import("std");
const testing = std.testing;
const uz = @import("test_support").public_api;
const sql = uz.sql;
const jobs = uz.jobs;
const sqlite = jobs.sqlite;

const begin = 0;
const commit = 1;
const rollback = 2;
const expire = 3;
const remove = 4;
const make_due = 5;
const states = 6;
const reject_tick = 7;
const make_retry_later = 8;
const import_row = 9;
const change_id = 10;
const change_rowid = 11;
const first_slot = 12;

/// SQLite borrows this fixture's prepared cache and lookaside until deinit.
const Fixture = struct {
    statements: [first_slot + sqlite.statement_count]sql.sqlite.Prepared = undefined,
    lookaside: [64 * 1024]u8 align(8) = undefined,
    db: sql.sqlite.Db = undefined,
    store: sqlite.Store = undefined,
    op: sqlite.Operation = .{},

    fn open(self: *Fixture, options: sql.sqlite.Options) !void {
        self.db = try sql.sqlite.Db.init(options, &self.statements, &self.lookaside);
        errdefer self.db.deinit();
        var failure: sql.migrate_sqlite.Failure = .{};
        _ = try sql.migrate_sqlite.run(&self.db, &.{sqlite.migration(1)}, &failure);
        try self.db.prepare(begin, "BEGIN IMMEDIATE");
        try self.db.prepare(commit, "COMMIT");
        try self.db.prepare(rollback, "ROLLBACK");
        try self.db.prepare(expire, "UPDATE uwz_jobs SET leased_until=1 WHERE state='leased'");
        try self.db.prepare(remove, "DELETE FROM uwz_jobs");
        try self.db.prepare(change_id, "UPDATE uwz_jobs SET id=id+100");
        try self.db.prepare(change_rowid, "UPDATE uwz_jobs SET rowid=rowid+100");
        try self.db.prepare(make_due,
            \\UPDATE uwz_jobs SET run_at=1 WHERE state='queued' AND attempts>0
        );
        try self.db.prepare(make_retry_later,
            \\UPDATE uwz_jobs SET run_at=1000 WHERE id=1 AND state='queued' AND attempts>0
        );
        try self.db.prepare(import_row,
            \\INSERT INTO uwz_jobs(kind,payload,max_attempts,run_at,created_at,updated_at,idempotency_key)
            \\VALUES(CAST(?1 AS TEXT),X'',3,1,1,1,CAST(?2 AS TEXT))
        );
        try self.db.prepare(states, "SELECT state,last_error FROM uwz_jobs ORDER BY id");
        try self.db.prepare(reject_tick,
            \\CREATE TRIGGER reject_tick BEFORE INSERT ON uwz_jobs WHEN NEW.kind='reject'
            \\BEGIN SELECT RAISE(ABORT, 'private diagnostic'); END
        );
        self.store = try sqlite.Store.prepare(&self.db, first_slot);
        self.db.seal();
    }

    fn submit(self: *Fixture, action: jobs.Action) !jobs.Outcome {
        var result = Result{};
        try self.store.submit(&self.op, action, &result, Result.receive);
        try testing.expectEqual(1, result.count);
        try testing.expectEqual(null, self.db.active_index);
        if (result.outcome == .failure) return result.outcome.failure;
        return result.outcome;
    }

    fn claim(self: *Fixture, owner: i64, dest: *jobs.Job) !bool {
        const claim_one = jobs.Claim{ .owner = owner, .lease_ms = 60_000, .dest = dest };
        return (try self.submit(.{ .claim = claim_one })).claimed;
    }

    fn finish(self: *Fixture, action: jobs.Finish) !jobs.Disposition {
        return (try self.submit(.{ .finish = action })).finished;
    }
};

/// Track both successful and failed completions to catch accidental double callbacks.
const Result = struct {
    outcome: jobs.Outcome = undefined,
    count: usize = 0,

    fn receive(context: *anyopaque, outcome: jobs.Outcome) void {
        const result: *Result = @ptrCast(@alignCast(context));
        result.outcome = outcome;
        result.count += 1;
    }
};

test "jobs: sqlite enqueue follows caller rollback and rejects detached work in transaction" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    const job = jobs.Enqueue{ .kind = "mail", .idempotency_key = "delivery-1" };
    const store = &fixture.store;
    const op = &fixture.op;
    var result = Result{};
    try testing.expectError(
        error.InvalidTransaction,
        store.enqueue(op, job, &result, Result.receive),
    );
    try fixture.db.exec(begin, &.{});
    const detached = jobs.Action{ .enqueue_detached = job };
    try testing.expectError(
        error.InvalidTransaction,
        store.submit(op, detached, &result, Result.receive),
    );
    try testing.expectEqual(0, result.count);
    try store.enqueue(op, job, &result, Result.receive);
    try testing.expectEqual(1, result.count);
    try testing.expectEqual(jobs.Outcome{ .enqueued = true }, result.outcome);
    try fixture.db.exec(rollback, &.{});
    try testing.expectEqual(0, (try fixture.submit(.stats)).stats.depth);

    try fixture.db.exec(begin, &.{});
    try store.enqueue(op, job, &result, Result.receive);
    try testing.expectEqual(2, result.count);
    try testing.expectEqual(jobs.Outcome{ .enqueued = true }, result.outcome);
    try fixture.db.exec(commit, &.{});
    try testing.expect(!(try fixture.submit(detached)).enqueued);
    try testing.expectEqual(1, (try fixture.submit(.stats)).stats.depth);
    try fixture.db.exec(begin, &.{});
    try fixture.db.exec(remove, &.{});
    try fixture.db.exec(rollback, &.{});
    try testing.expectEqual(1, (try fixture.submit(.stats)).stats.depth);
    try fixture.db.exec(remove, &.{});
    try testing.expectEqual(jobs.Stats{ .depth = 0, .oldest_age_ms = 0 }, (try fixture.submit(.stats)).stats);
}

test "jobs: sqlite preparation preserves caller slots and never opts into busy waits" {
    var slots: [sqlite.statement_count + 1]sql.sqlite.Prepared = undefined;
    var lookaside: [64 * 1024]u8 align(8) = undefined;
    {
        var db = try sql.sqlite.Db.init(.{ .busy_timeout_ms = 1 }, &slots, &lookaside);
        defer db.deinit();
        var failure: sql.migrate_sqlite.Failure = .{};
        _ = try sql.migrate_sqlite.run(&db, &.{sqlite.migration(1)}, &failure);
        try testing.expectError(error.InvalidConfiguration, sqlite.Store.prepare(&db, 0));
        try testing.expectEqual(null, slots[0].handle);
    }
    var db = try sql.sqlite.Db.init(.{}, &slots, &lookaside);
    defer db.deinit();
    try testing.expectError(error.InvalidConfiguration, sqlite.Store.prepare(&db, 2));
    try testing.expectError(error.InvalidConfiguration, sqlite.Store.prepare(&db, ~@as(usize, 0)));
    try testing.expectError(error.Storage, sqlite.Store.prepare(&db, 0));
    for (slots) |slot| try testing.expectEqual(null, slot.handle);
    var failure: sql.migrate_sqlite.Failure = .{};
    _ = try sql.migrate_sqlite.run(&db, &.{sqlite.migration(1)}, &failure);
    const last = slots.len - 1;
    try db.prepare(last, "SELECT 42");
    try testing.expectError(error.InvalidConfiguration, sqlite.Store.prepare(&db, 1));
    try testing.expectEqual(null, slots[1].handle);
    var store = try sqlite.Store.prepare(&db, 0);
    var op = sqlite.Operation{};
    var result = Result{};
    try testing.expectError(error.NotReady, store.submit(&op, .stats, &result, Result.receive));
    db.seal();
    try testing.expectError(error.NotReady, sqlite.Store.prepare(&db, 0));
    var rows = try db.query(last, &.{});
    defer rows.deinit();
    try testing.expectError(error.Busy, store.submit(&op, .stats, &result, Result.receive));
    try testing.expectEqual(42, try (try rows.next()).?.get(i64, 0));
    rows.deinit();
    const bad = jobs.Action{ .enqueue_detached = .{ .kind = "" } };
    try testing.expectError(error.InvalidKind, store.submit(&op, bad, &result, Result.receive));
    try testing.expectEqual(0, result.count);
}

test "jobs: sqlite rejects UTF-16 databases before queue operations" {
    var slots: [sqlite.statement_count + 1]sql.sqlite.Prepared = undefined;
    var lookaside: [64 * 1024]u8 align(8) = undefined;
    for ([_][]const u8{ "PRAGMA encoding='UTF-16le'", "PRAGMA encoding='UTF-16be'" }) |pragma| {
        var db = try sql.sqlite.Db.init(.{}, &slots, &lookaside);
        defer db.deinit();
        try db.prepare(0, pragma);
        try db.exec(0, &.{});
        var failure: sql.migrate_sqlite.Failure = .{};
        _ = try sql.migrate_sqlite.run(&db, &.{sqlite.migration(1)}, &failure);
        try testing.expectError(error.InvalidConfiguration, sqlite.Store.prepare(&db, 1));
        try testing.expect(slots[0].handle != null);
        for (slots[1..]) |slot| try testing.expectEqual(null, slot.handle);
    }
}

test "jobs: sqlite refuses slots another startup routine replaced before sealing" {
    var slots: [sqlite.statement_count]sql.sqlite.Prepared = undefined;
    var lookaside: [64 * 1024]u8 align(8) = undefined;
    var db = try sql.sqlite.Db.init(.{}, &slots, &lookaside);
    defer db.deinit();
    var failure: sql.migrate_sqlite.Failure = .{};
    _ = try sql.migrate_sqlite.run(&db, &.{sqlite.migration(1)}, &failure);
    var store = try sqlite.Store.prepare(&db, 0);
    for (0..slots.len) |index| try db.prepare(index, "SELECT 0,0");
    db.seal();
    var result = Result{};
    var op = sqlite.Operation{};
    try testing.expectError(error.NotReady, store.submit(&op, .stats, &result, Result.receive));
    try testing.expectEqual(0, result.count);
}

const minimum_limits = sql.Limits{
    .max_columns = 15,
    .max_parameters = 6,
    .max_rows = jobs.max_concurrency,
    .max_field_bytes = 4608,
    .max_response_bytes = 4608,
};

test "jobs: sqlite rejects an SQL budget smaller than its maximum persisted record" {
    const limits = [_]sql.Limits{
        .{ .max_statement_bytes = 32 },
        .{ .max_columns = minimum_limits.max_columns - 1 },
        .{ .max_parameters = minimum_limits.max_parameters - 1 },
        .{ .max_rows = minimum_limits.max_rows - 1 },
        .{ .max_field_bytes = minimum_limits.max_field_bytes - 1 },
    };
    for (limits) |limit| {
        var slots: [sqlite.statement_count]sql.sqlite.Prepared = undefined;
        var lookaside: [64 * 1024]u8 align(8) = undefined;
        var db = try sql.sqlite.Db.init(.{ .limits = limit }, &slots, &lookaside);
        defer db.deinit();
        try testing.expectError(error.InvalidConfiguration, sqlite.Store.prepare(&db, 0));
        for (slots) |slot| try testing.expectEqual(null, slot.handle);
    }
}

test "jobs: sqlite migration follows the application history with its assigned id" {
    var slots: [sqlite.statement_count]sql.sqlite.Prepared = undefined;
    var lookaside: [64 * 1024]u8 align(8) = undefined;
    var db = try sql.sqlite.Db.init(.{}, &slots, &lookaside);
    defer db.deinit();
    var failure: sql.migrate_sqlite.Failure = .{};
    const app = sql.migrate.embedded(5, "app", "CREATE TABLE account(id INTEGER PRIMARY KEY)");
    const migrations = [_]sql.migrate.Migration{ app, sqlite.migration(37) };
    try testing.expectEqual(37, migrations[1].id);
    try testing.expectEqual(1, try sql.migrate_sqlite.run(&db, migrations[0..1], &failure));
    try testing.expectEqual(1, try sql.migrate_sqlite.run(&db, &migrations, &failure));
    try testing.expectEqual(0, try sql.migrate_sqlite.run(&db, &migrations, &failure));
    _ = try sqlite.Store.prepare(&db, 0);
}

test "jobs: sqlite claim orders due work, copies bytes, guards lease and retries" {
    var fixture = Fixture{};
    try fixture.open(.{ .limits = minimum_limits });
    defer fixture.db.deinit();
    const late = jobs.Enqueue{ .kind = "late", .run_at_ms = std.math.maxInt(i64) };
    try testing.expect((try fixture.submit(.{ .enqueue_detached = late })).enqueued);
    var job: jobs.Job = undefined;
    try testing.expect(!try fixture.claim(1, &job));
    const bounded = jobs.Enqueue{
        .kind = &@as([jobs.max_kind_bytes]u8, @splat('k')),
        .payload = &@as([jobs.max_payload_bytes]u8, @splat(0xff)),
        .idempotency_key = &@as([jobs.max_key_bytes]u8, @splat('i')),
        .max_attempts = 2,
    };
    try testing.expect((try fixture.submit(.{ .enqueue_detached = bounded })).enqueued);
    const first = jobs.Enqueue{ .kind = "first", .run_at_ms = 1 };
    try testing.expect((try fixture.submit(.{ .enqueue_detached = first })).enqueued);
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqualStrings("first", job.kind());
    try testing.expectEqual(.completed, try fixture.finish(.{
        .lease = job.lease,
        .disposition = .completed,
    }));
    try testing.expect(try fixture.claim(2, &job));
    const lease = job.lease;
    try testing.expectEqual(1, lease.attempt);
    try testing.expectEqual(2, lease.owner);
    try testing.expectEqual(2, job.max_attempts);
    try testing.expectEqual(1, (try fixture.submit(.stats)).stats.depth);
    try testing.expectEqualStrings(bounded.kind, job.kind());
    try testing.expectEqualSlices(u8, bounded.payload, job.payload());
    try testing.expectEqualStrings(bounded.idempotency_key.?, job.idempotency_key().?);
    var other = lease;
    other.owner = 1;
    try testing.expectError(error.LeaseLost, fixture.submit(.{
        .renew = .{ .lease = other, .lease_ms = 60_000 },
    }));
    try testing.expectError(error.LeaseLost, fixture.finish(.{
        .lease = other,
        .disposition = .completed,
    }));
    try testing.expectEqual(.renewed, try fixture.submit(.{
        .renew = .{ .lease = lease, .lease_ms = 60_000 },
    }));
    try testing.expectEqual(.retry, try fixture.finish(.{
        .lease = lease,
        .disposition = .retry,
        .reason = .handler,
        .delay_ms = 60_000,
    }));
    try testing.expect(!try fixture.claim(1, &job));
    try fixture.db.exec(make_due, &.{});
    try testing.expect(try fixture.claim(2, &job));
    try testing.expectEqual(2, job.lease.attempt);
    try testing.expectError(error.LeaseLost, fixture.finish(.{
        .lease = lease,
        .disposition = .completed,
    }));
    try testing.expectEqual(.dead, try fixture.finish(.{
        .lease = job.lease,
        .disposition = .retry,
        .reason = .timeout,
    }));
    var rows = try fixture.db.query(states, &.{});
    defer rows.deinit();
    _ = try rows.next();
    const dead = (try rows.next()).?;
    try testing.expectEqualStrings("dead", try dead.get([]const u8, 0));
    try testing.expectEqualStrings("timeout", try dead.get([]const u8, 1));
    const done = (try rows.next()).?;
    try testing.expectEqualStrings("completed", try done.get([]const u8, 0));
    try testing.expectEqual(.null, try done.value(1));
}

test "jobs: sqlite restart and writer contention preserve one claim and fence removed rows" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const dir = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/jobs.db", .{dir}, 0);
    const options = sql.sqlite.Options{ .path = path, .wal = true };
    const action = jobs.Action{ .enqueue_detached = .{ .kind = "restart" } };
    var first = Fixture{};
    {
        try first.open(options);
        defer first.db.deinit();
        try testing.expect((try first.submit(action)).enqueued);
    }
    try first.open(options);
    defer first.db.deinit();
    var second = Fixture{};
    try second.open(options);
    defer second.db.deinit();
    var result = Result{};
    var job: jobs.Job = undefined;
    try first.db.exec(begin, &.{});
    const claim = jobs.Action{ .claim = .{ .owner = 1, .lease_ms = 60_000, .dest = &job } };
    try second.store.submit(&second.op, claim, &result, Result.receive);
    try testing.expectEqual(1, result.count);
    try testing.expectEqual(jobs.Outcome{ .failure = error.Busy }, result.outcome);
    try first.db.exec(rollback, &.{});
    try testing.expect(try second.claim(1, &job));
    const old = job.lease;
    try testing.expect(!try first.claim(2, &job));
    try first.db.exec(remove, &.{});
    try testing.expect((try first.submit(action)).enqueued);
    try testing.expect(try first.claim(1, &job));
    try testing.expect(job.lease.id > old.id);
    try testing.expectError(error.LeaseLost, second.finish(.{
        .lease = old,
        .disposition = .completed,
    }));
    const same_tick = jobs.Action{ .schedule = tick("both", .replace, null) };
    try testing.expectEqual(.enqueued, (try first.submit(same_tick)).scheduled);
    try testing.expectEqual(.stale, (try second.submit(same_tick)).scheduled);
    try testing.expectEqual(1, (try second.submit(.stats)).stats.depth);
}

test "jobs: sqlite imported names and keys reject embedded NUL" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    const bad = sql.Param{ .value = .{ .bytea = "a\x00b" } };
    const valid = sql.Param{ .value = .{ .bytea = "valid" } };
    try testing.expectError(error.SqliteConstraint, fixture.db.exec(import_row, &.{ bad, valid }));
    try testing.expectError(error.SqliteConstraint, fixture.db.exec(import_row, &.{ valid, bad }));
}

test "jobs: sqlite malformed imported text cannot block the next claim" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    const bad = sql.Param{ .value = .{ .bytea = "\xff" } };
    const valid = sql.Param{ .value = .{ .bytea = "valid" } };
    try fixture.db.exec(import_row, &.{ bad, valid });
    try fixture.db.exec(import_row, &.{ valid, bad });
    try testing.expect((try fixture.submit(.{ .enqueue_detached = .{ .kind = "mail" } })).enqueued);
    var job: jobs.Job = undefined;
    const action = jobs.Action{ .claim = .{ .dest = &job, .owner = 1, .lease_ms = 1000 } };
    for (0..2) |_| {
        var result = Result{};
        try fixture.store.submit(&fixture.op, action, &result, Result.receive);
        try testing.expectEqual(1, result.count);
        try testing.expect(result.outcome == .quarantined);
    }
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqualStrings("mail", job.kind());
    var rows = try fixture.db.query(states, &.{});
    defer rows.deinit();
    for (0..2) |_| {
        const row = (try rows.next()).?;
        try testing.expectEqualStrings("dead", try row.get([]const u8, 0));
        try testing.expectEqualStrings("invalid_row", try row.get([]const u8, 1));
    }
}

test "jobs: sqlite bounded recovery fences expired attempts and dead letters at the limit" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    var job: jobs.Job = undefined;
    for (0..jobs.max_concurrency) |i| {
        const max_attempts: u8 = if (i == 0) 3 else 1;
        const enqueue = jobs.Enqueue{ .kind = "expire", .max_attempts = max_attempts };
        try testing.expect((try fixture.submit(.{ .enqueue_detached = enqueue })).enqueued);
        try testing.expect(try fixture.claim(1, &job));
        if (i == 0) try testing.expectEqual(1, job.lease.id);
    }
    const first = jobs.Lease{ .id = 1, .owner = 1, .attempt = 1 };
    try testing.expectEqual(0, (try fixture.submit(.{ .recover = 1 })).recovered.expired);
    try fixture.db.exec(expire, &.{});
    try testing.expectError(error.LeaseLost, fixture.submit(.{
        .renew = .{ .lease = first, .lease_ms = 60_000 },
    }));
    try testing.expectError(error.LeaseLost, fixture.finish(.{
        .lease = first,
        .disposition = .completed,
    }));
    const one = (try fixture.submit(.{ .recover = 1 })).recovered;
    try testing.expectEqual(jobs.Recovery{ .expired = 1, .dead = 0 }, one);
    const rest = jobs.max_concurrency - 1;
    const recovered = try fixture.submit(.{ .recover = jobs.max_concurrency });
    try testing.expectEqual(jobs.Recovery{ .expired = rest, .dead = rest }, recovered.recovered);
    try testing.expectEqual(1, (try fixture.submit(.stats)).stats.depth);
    var rows = try fixture.db.query(states, &.{});
    defer rows.deinit();
    for (0..jobs.max_concurrency) |i| {
        const row = (try rows.next()).?;
        const state = try row.get([]const u8, 0);
        try testing.expectEqualStrings(if (i == 0) "queued" else "dead", state);
        try testing.expectEqualStrings("lease_expired", try row.get([]const u8, 1));
    }
    rows.deinit();
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqual(2, job.lease.attempt);
    try testing.expectError(error.LeaseLost, fixture.submit(.{
        .renew = .{ .lease = first, .lease_ms = 60_000 },
    }));
    const release = jobs.Finish{
        .disposition = .release,
        .lease = job.lease,
        .reason = .shutdown,
    };
    try testing.expectEqual(.release, try fixture.finish(release));
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqual(3, job.lease.attempt);
    try testing.expectEqual(.dead, try fixture.finish(.{
        .disposition = .release,
        .lease = job.lease,
        .reason = .shutdown,
    }));
    try testing.expect(!try fixture.claim(2, &job));
}

fn tick(name: []const u8, overlap: jobs.Overlap, expected: ?i64) jobs.Tick {
    const previous = expected orelse 1;
    return .{
        .schedule = .{
            .name = name,
            .job = .{ .kind = "daily" },
            .first_run_at_ms = 1,
            .interval_ms = 1,
            .overlap = overlap,
            .missed = .catch_up,
        },
        .expected_next_ms = expected,
        .tick_ms = previous,
        .next_ms = previous + 1,
    };
}

test "jobs: sqlite schedule cursor rejects competing ticks and advances skipped ticks" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    const cursor = jobs.Action{ .cursor = "cron" };
    const missing = (try fixture.submit(cursor)).cursor;
    try testing.expectEqual(null, missing.next_ms);
    try testing.expect(missing.now_ms > 0);
    const later = jobs.Action{ .schedule = tick("cron", .skip, 2) };
    try testing.expectEqual(.stale, (try fixture.submit(later)).scheduled);
    const first = jobs.Action{ .schedule = tick("cron", .skip, null) };
    try testing.expectEqual(.enqueued, (try fixture.submit(first)).scheduled);
    try testing.expectEqual(.stale, (try fixture.submit(first)).scheduled);
    try testing.expectEqual(.skipped, (try fixture.submit(later)).scheduled);
    try testing.expectEqual(.stale, (try fixture.submit(later)).scheduled);
    try testing.expectEqual(3, (try fixture.submit(cursor)).cursor.next_ms);
    var job: jobs.Job = undefined;
    try testing.expect(try fixture.claim(1, &job));
    const running = jobs.Action{ .schedule = tick("cron", .skip, 3) };
    try testing.expectEqual(.skipped, (try fixture.submit(running)).scheduled);
    const replace = jobs.Action{ .schedule = tick("cron", .replace, 4) };
    try testing.expectEqual(.enqueued, (try fixture.submit(replace)).scheduled);
    try testing.expectError(error.LeaseLost, fixture.finish(.{
        .disposition = .completed,
        .lease = job.lease,
    }));
    var missed = tick("cron", .replace, 5);
    missed.tick_ms = null;
    missed.next_ms = 7;
    try testing.expectEqual(.skipped, (try fixture.submit(.{ .schedule = missed })).scheduled);
    try testing.expectEqual(7, (try fixture.submit(cursor)).cursor.next_ms);
    try testing.expectEqual(1, (try fixture.submit(.stats)).stats.depth);
    var rows = try fixture.db.query(states, &.{});
    defer rows.deinit();
    const canceled = (try rows.next()).?;
    try testing.expectEqualStrings("canceled", try canceled.get([]const u8, 0));
    try testing.expectEqualStrings("replaced", try canceled.get([]const u8, 1));
    try testing.expectEqualStrings("queued", try (try rows.next()).?.get([]const u8, 0));
    try testing.expectEqual(null, try rows.next());
}

test "jobs: sqlite queued ticks wait through older leases and delayed retries" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    const first = jobs.Action{ .schedule = tick("a", .queue, null) };
    const second = jobs.Action{ .schedule = tick("a", .queue, 2) };
    try testing.expectEqual(.enqueued, (try fixture.submit(first)).scheduled);
    try testing.expectEqual(.enqueued, (try fixture.submit(second)).scheduled);
    var job: jobs.Job = undefined;
    try testing.expect(try fixture.claim(1, &job));
    const oldest = job.lease;
    try testing.expect(!try fixture.claim(2, &job));
    try testing.expectEqual(.retry, try fixture.finish(.{
        .lease = oldest,
        .disposition = .retry,
        .reason = .handler,
        .delay_ms = 60_000,
    }));
    try testing.expect(!try fixture.claim(2, &job));
    const separate = jobs.Action{ .schedule = tick("b", .queue, null) };
    try testing.expectEqual(.enqueued, (try fixture.submit(separate)).scheduled);
    try testing.expect(try fixture.claim(2, &job));
    try testing.expect(job.lease.id > oldest.id);
    try fixture.db.exec(make_due, &.{});
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqual(oldest.id, job.lease.id);
    try testing.expectEqual(.completed, try fixture.finish(.{
        .lease = job.lease,
        .disposition = .completed,
    }));
    try testing.expect(try fixture.claim(2, &job));
    try testing.expect(job.lease.id > oldest.id);
}

test "jobs: sqlite a delayed schedule head cannot starve unrelated work or its own retry" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    for (1..514) |at| {
        const cursor: ?i64 = if (at == 1) null else @intCast(at);
        const action = jobs.Action{ .schedule = tick("mail", .queue, cursor) };
        try testing.expectEqual(.enqueued, (try fixture.submit(action)).scheduled);
    }
    var job: jobs.Job = undefined;
    try testing.expect(try fixture.claim(1, &job));
    const first = job.lease;
    try testing.expectEqual(.retry, try fixture.finish(.{
        .lease = first,
        .disposition = .retry,
        .reason = .handler,
        .delay_ms = 60_000,
    }));
    const unrelated = jobs.Enqueue{ .kind = "independent", .run_at_ms = 999 };
    try testing.expect((try fixture.submit(.{ .enqueue_detached = unrelated })).enqueued);
    fixture.db.max_vm_steps = 1000;
    try testing.expectEqual(514, (try fixture.submit(.stats)).stats.depth);
    try testing.expect(try fixture.claim(2, &job));
    try testing.expectEqualStrings("independent", job.kind());
    try testing.expect(!try fixture.claim(2, &job));
    // Move the retried head behind all other due ticks in claim order.
    try fixture.db.exec(make_retry_later, &.{});
    try testing.expect(try fixture.claim(2, &job));
    try testing.expectEqual(first.id, job.lease.id);
    try testing.expectEqual(2, job.lease.attempt);
    try testing.expectEqual(.completed, try fixture.finish(.{ .lease = job.lease, .disposition = .completed }));
    try testing.expect(try fixture.claim(3, &job));
    try testing.expectEqual(first.id + 1, job.lease.id);
}

test "jobs: sqlite bounded claims ignore retired schedule history" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    var name: [24]u8 = undefined;
    for (0..512) |i| {
        const old = try std.fmt.bufPrint(&name, "old-{d}", .{i});
        var skipped = tick(old, .skip, null);
        skipped.tick_ms = null;
        try testing.expectEqual(.skipped, (try fixture.submit(.{ .schedule = skipped })).scheduled);
    }
    const ordinary = jobs.Enqueue{ .kind = "ordinary", .run_at_ms = 2 };
    try testing.expect((try fixture.submit(.{ .enqueue_detached = ordinary })).enqueued);
    fixture.db.max_vm_steps = 1000;
    try testing.expectEqual(.enqueued, (try fixture.submit(.{ .schedule = tick("current", .queue, null) })).scheduled);
    var job: jobs.Job = undefined;
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqualStrings("daily", job.kind());
    try testing.expect(try fixture.claim(2, &job));
    try testing.expectEqualStrings("ordinary", job.kind());
    try testing.expect(!try fixture.claim(1, &job));
    try testing.expectEqual(.enqueued, (try fixture.submit(.{ .schedule = tick("retiring", .queue, null) })).scheduled);
    try fixture.db.exec(remove, &.{});
    try testing.expect((try fixture.submit(.{ .enqueue_detached = ordinary })).enqueued);
    try testing.expect(try fixture.claim(3, &job));
    try testing.expectEqualStrings("ordinary", job.kind());
}

test "jobs: sqlite keeps scheduled job identities stable across manual updates" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    try testing.expectEqual(.enqueued, (try fixture.submit(.{ .schedule = tick("current", .queue, null) })).scheduled);
    try testing.expectError(error.SqliteConstraint, fixture.db.exec(change_id, &.{}));
    try testing.expectError(error.SqliteConstraint, fixture.db.exec(change_rowid, &.{}));
    const ordinary = jobs.Enqueue{ .kind = "ordinary", .run_at_ms = 2 };
    try testing.expect((try fixture.submit(.{ .enqueue_detached = ordinary })).enqueued);
    var job: jobs.Job = undefined;
    try testing.expect(try fixture.claim(1, &job));
    try testing.expectEqual(1, job.lease.id);
    try testing.expectEqualStrings("daily", job.kind());
    try testing.expect(try fixture.claim(2, &job));
    try testing.expectEqualStrings("ordinary", job.kind());
}

test "jobs: sqlite bounded recovery makes progress with eight expired leases" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    var job: jobs.Job = undefined;
    var name: [24]u8 = undefined;
    for (0..jobs.max_concurrency) |i| {
        const scheduled = try std.fmt.bufPrint(&name, "retry-{d}", .{i});
        try testing.expectEqual(.enqueued, (try fixture.submit(.{ .schedule = tick(scheduled, .queue, null) })).scheduled);
        try testing.expect(try fixture.claim(1, &job));
    }
    try fixture.db.exec(expire, &.{});
    fixture.db.max_vm_steps = 1000;
    var remaining: u8 = jobs.max_concurrency;
    while (remaining > 0) {
        const batch = (try fixture.submit(.{ .recover = jobs.max_concurrency })).recovered;
        try testing.expect(batch.expired > 0 and batch.expired <= remaining);
        try testing.expectEqual(0, batch.dead);
        remaining -= batch.expired;
    }
    try testing.expectEqual(jobs.max_concurrency, (try fixture.submit(.stats)).stats.depth);
    for (0..jobs.max_concurrency) |_| {
        try testing.expect(try fixture.claim(2, &job));
        try testing.expectEqual(2, job.lease.attempt);
    }
    try testing.expect(!try fixture.claim(3, &job));
}

test "jobs: sqlite failed replacement rolls back cursor and previous lease together" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    try fixture.db.exec(reject_tick, &.{});
    const initial = jobs.Action{ .schedule = tick("reports", .replace, null) };
    try testing.expectEqual(.enqueued, (try fixture.submit(initial)).scheduled);
    var job: jobs.Job = undefined;
    try testing.expect(try fixture.claim(1, &job));
    var replacement = tick("reports", .replace, 2);
    replacement.schedule.job.kind = "reject";
    try testing.expectError(error.Storage, fixture.submit(.{ .schedule = replacement }));
    const cursor = (try fixture.submit(.{ .cursor = "reports" })).cursor;
    try testing.expectEqual(2, cursor.next_ms);
    try testing.expectEqual(.completed, try fixture.finish(.{
        .lease = job.lease,
        .disposition = .completed,
    }));
}

test "jobs: sqlite recovery exceeding the SQL row budget rolls back the whole batch" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    var job: jobs.Job = undefined;
    for (0..2) |_| {
        const action = jobs.Action{ .enqueue_detached = .{ .kind = "short" } };
        try testing.expect((try fixture.submit(action)).enqueued);
        try testing.expect(try fixture.claim(1, &job));
    }
    try fixture.db.exec(expire, &.{});
    // Force the second RETURNING row to fail after the writer lock is acquired.
    fixture.db.limits.max_rows = 1;
    try testing.expectError(error.Storage, fixture.submit(.{ .recover = 2 }));
    try testing.expectEqual(0, (try fixture.submit(.stats)).stats.depth);
    for (0..2) |_| {
        try testing.expectEqual(1, (try fixture.submit(.{ .recover = 1 })).recovered.expired);
    }
    try testing.expectEqual(2, (try fixture.submit(.stats)).stats.depth);
}

/// Exercise the same connection and operation while the outer callback is on the stack.
const Nested = struct {
    fixture: *Fixture,
    outer: Result = .{},
    inner: Result = .{},
    failure: ?jobs.Error = null,

    fn receive(context: *anyopaque, outcome: jobs.Outcome) void {
        const self: *Nested = @ptrCast(@alignCast(context));
        Result.receive(&self.outer, outcome);
        const store = &self.fixture.store;
        store.submit(&self.fixture.op, .stats, &self.inner, Result.receive) catch |err| {
            self.failure = err;
        };
    }
};

test "jobs: sqlite callback reuses prepared storage after the writer commits" {
    var fixture = Fixture{};
    try fixture.open(.{});
    defer fixture.db.deinit();
    const action = jobs.Action{ .enqueue_detached = .{ .kind = "repeat" } };
    var job: jobs.Job = undefined;
    const claim = jobs.Action{ .claim = .{ .owner = 1, .lease_ms = 60_000, .dest = &job } };
    try testing.expect((try fixture.submit(action)).enqueued);
    try testing.expect((try fixture.submit(claim)).claimed);
    try testing.expectEqual(.completed, try fixture.finish(.{
        .lease = job.lease,
        .disposition = .completed,
    }));
    _ = try fixture.submit(.stats);
    const before = try fixture.db.memory_usage();
    for (0..32) |_| {
        try testing.expect((try fixture.submit(action)).enqueued);
        var nested = Nested{ .fixture = &fixture };
        try fixture.store.submit(&fixture.op, claim, &nested, Nested.receive);
        try testing.expectEqual(null, nested.failure);
        try testing.expectEqual(1, nested.outer.count);
        try testing.expect(nested.outer.outcome.claimed);
        try testing.expectEqual(1, nested.inner.count);
        try testing.expectEqual(0, nested.inner.outcome.stats.depth);
        try testing.expectEqual(.completed, try fixture.finish(.{
            .lease = job.lease,
            .disposition = .completed,
        }));
    }
    const after = try fixture.db.memory_usage();
    try testing.expectEqual(before.statement_bytes, after.statement_bytes);
    try testing.expectEqual(before.lookaside_used, after.lookaside_used);
}

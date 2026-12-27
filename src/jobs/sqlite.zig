//! Durable queues on a worker-owned SQLite connection. SQLite's pager and VM
//! retain their ADR 0013 allocation policy. All Zig storage is caller-owned.
const std = @import("std");
const c = @import("sqlite_c");
const sql = @import("../sql/root.zig");
const sqlite = sql.sqlite;
const types = @import("types.zig");

pub fn migration(comptime id: u64) sql.migrate.Migration {
    return sql.migrate.embedded(id, "uwz_jobs", @embedFile("sqlite.sql"));
}

/// Number of consecutive, empty slots to reserve before Db.seal.
pub const statement_count = std.enums.values(Statement).len;

// SQLITE_LIMIT_LENGTH applies to a whole encoded record, including both
// names, the key, fixed-width columns, state, reason and record headers.
const record_bytes = types.max_payload_bytes + 2 * types.max_kind_bytes +
    types.max_key_bytes + 256;

/// One live submission. The callback can immediately reuse this storage.
pub const Operation = struct { active: bool = false };

/// The connection owns the prepared statements for its entire sealed lifetime.
pub const Store = struct {
    db: *sqlite.Db,
    first_slot: usize,
    verified: bool = false,

    /// Run the migration first. Requires UTF-8 and a zero busy timeout.
    pub fn prepare(db: *sqlite.Db, first_slot: usize) types.Error!Store {
        if (db.sealed or db.handle == null) return error.NotReady;
        if (db.active_index != null) return error.Busy;
        if (c.sqlite3_get_autocommit(db.handle.?) == 0) return error.InvalidTransaction;
        if (db.limits.max_field_bytes < record_bytes) return error.InvalidConfiguration;
        if (db.limits.max_columns < 15 or db.limits.max_parameters < 6)
            return error.InvalidConfiguration;
        if (db.limits.max_rows < types.max_concurrency) return error.InvalidConfiguration;
        if (db.statements.len -| first_slot < statement_count) return error.InvalidConfiguration;
        const slots = db.statements[first_slot..][0..statement_count];
        for (slots, std.enums.values(Statement)) |slot, statement| {
            if (slot.handle != null) return error.InvalidConfiguration;
            if (source(statement).len > db.limits.max_statement_bytes)
                return error.InvalidConfiguration;
        }
        errdefer {
            for (slots) |*slot| {
                // Each step error is reported before cleanup.
                if (slot.handle) |handle| _ = c.sqlite3_finalize(handle);
                slot.* = .{};
            }
        }

        check_connection(db, first_slot) catch |err| return map_error(err);
        for (std.enums.values(Statement), 0..) |statement, offset| {
            db.prepare(first_slot + offset, source(statement)) catch |err| return map_error(err);
        }
        return .{ .db = db, .first_slot = first_slot };
    }

    /// The caller owns the transaction and decides whether to commit.
    pub fn enqueue(
        self: *Store,
        op: *Operation,
        job: types.Enqueue,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        try job.validate();
        try self.admit(op, false);
        const result = self.insert(job) catch |err| types.Outcome{ .failure = map_error(err) };
        op.active = false;
        callback(context, result);
    }

    /// Detached work must never join an application transaction by accident.
    pub fn submit(
        self: *Store,
        op: *Operation,
        action: types.Action,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        try action.validate();
        try self.admit(op, true);
        const result = self.execute(action) catch |err| types.Outcome{ .failure = map_error(err) };
        op.active = false;
        callback(context, result);
    }

    fn admit(self: *Store, op: *Operation, autocommit: bool) types.Error!void {
        const handle = self.db.handle orelse return error.NotReady;
        if (!self.db.sealed) return error.NotReady;
        if (op.active or self.db.active_index != null) return error.Busy;
        if ((c.sqlite3_get_autocommit(handle) != 0) != autocommit) return error.InvalidTransaction;
        if (!self.verified) {
            // Other startup routines could have reused a slot before seal.
            // Once sealed, the catalog is immutable for this connection.
            for (std.enums.values(Statement)) |statement| {
                const slot = self.db.statements[self.index(statement)];
                const actual = c.sqlite3_sql(slot.handle orelse return error.NotReady);
                if (actual == null) return error.NotReady;
                if (!std.mem.eql(u8, std.mem.span(actual), source(statement))) return error.NotReady;
            }
            self.verified = true;
        }
        op.active = true;
    }

    fn index(self: Store, statement: Statement) usize {
        return self.first_slot + @backingInt(statement);
    }

    fn insert(self: Store, job: types.Enqueue) DbError!types.Outcome {
        try self.db.exec(self.index(.enqueue), &.{
            .{ .value = .{ .text = job.kind } },
            .{ .value = .{ .bytea = job.payload } },
            integer(job.max_attempts),
            integer(job.run_at_ms),
            .{ .value = if (job.idempotency_key) |key| .{ .text = key } else .null },
        });
        return .{ .enqueued = c.sqlite3_changes(self.db.handle.?) == 1 };
    }

    fn execute(self: Store, action: types.Action) DbError!types.Outcome {
        // Own the writer lock from selection until RETURNING rows have been
        // copied and validated. Never roll back a caller-owned transaction.
        const exclusive = switch (action) {
            .claim, .finish, .recover, .schedule => true,
            .probe, .enqueue_detached, .stats, .renew, .cursor => false,
        };
        if (exclusive) try self.db.exec(self.index(.begin), &.{});
        errdefer {
            if (exclusive and c.sqlite3_get_autocommit(self.db.handle.?) == 0) {
                // A failed rollback leaves the connection unsafe for other users.
                self.db.exec(self.index(.rollback), &.{}) catch self.db.deinit();
            }
        }
        const outcome = try switch (action) {
            .probe => blk: {
                try self.db.exec(self.index(.probe), &.{});
                break :blk types.Outcome.ready;
            },
            .enqueue_detached => |job| self.insert(job),
            .stats => self.stats(),
            .claim => |request| self.claim(request),
            .renew => |request| self.renew(request),
            .finish => |request| self.finish(request),
            .recover => |limit| self.recover(limit),
            .cursor => |name| self.cursor(name),
            .schedule => |tick| self.schedule(tick),
        };
        if (exclusive) try self.db.exec(self.index(.commit), &.{});
        return outcome;
    }

    fn claim(self: Store, request: types.Claim) DbError!types.Outcome {
        var rows = try self.db.query(self.index(.claim), &.{
            integer(request.owner), integer(request.lease_ms),
        });
        defer rows.deinit();
        const row = try rows.next() orelse return .{ .claimed = false };
        const key = try row.value(6);
        const id = try row.get(i64, 0);
        request.dest.copy(.{
            .id = id,
            .owner = try row.get(i64, 1),
            .attempt = try row.get(i64, 2),
            .max_attempts = try row.get(i64, 3),
            .kind = try row.get([]const u8, 4),
            .payload = try row.get([]const u8, 5),
            .idempotency_key = switch (key) {
                .text => |bytes| bytes,
                .null => null,
                else => return error.InvalidRow,
            },
        }) catch |err| {
            // External imports can put invalid UTF-8 into a STRICT text column.
            // Quarantine only definitive validation failures under this writer lock.
            if (err != error.InvalidRow or try rows.next() != null) return err;
            try self.db.exec(self.index(.quarantine), &.{ integer(id), integer(request.owner) });
            if (c.sqlite3_changes(self.db.handle.?) != 1) return error.InvalidRow;
            return .quarantined;
        };
        if (try rows.next() != null) return error.InvalidRow;
        return .{ .claimed = true };
    }

    fn renew(self: Store, request: types.Renew) DbError!types.Outcome {
        const lease = request.lease;
        try self.db.exec(self.index(.renew), &.{
            integer(lease.id),
            integer(lease.owner),
            integer(lease.attempt),
            integer(request.lease_ms),
        });
        if (c.sqlite3_changes(self.db.handle.?) == 0) return error.LeaseLost;
        return .renewed;
    }

    fn finish(self: Store, request: types.Finish) DbError!types.Outcome {
        const state: []const u8 = switch (request.disposition) {
            .completed => "completed",
            .dead => "dead",
            .retry, .release => "queued",
        };
        const reason: sql.Value = if (request.reason == .none)
            .null
        else
            .{ .text = @tagName(request.reason) };
        const lease = request.lease;
        var rows = try self.db.query(self.index(.finish), &.{
            integer(lease.id),
            integer(lease.owner),
            integer(lease.attempt),
            .{ .value = .{ .text = state } },
            .{ .value = reason },
            integer(request.delay_ms),
        });
        defer rows.deinit();
        const row = try rows.next() orelse return error.LeaseLost;
        const dead = try row.get(bool, 0);
        if (try rows.next() != null) return error.InvalidRow;
        return .{ .finished = if (dead) .dead else request.disposition };
    }

    fn recover(self: Store, limit: u8) DbError!types.Outcome {
        // Leave one progress-handler interval per update, including index
        // maintenance and triggers. A small VM budget still makes progress.
        const batch = @min(limit, self.db.max_vm_steps / sqlite.progress_interval);
        var rows = try self.db.query(self.index(.recover), &.{integer(batch)});
        defer rows.deinit();
        var result = types.Recovery{ .expired = 0, .dead = 0 };
        while (try rows.next()) |row| {
            if (result.expired == batch) return error.InvalidRow;
            result.expired += 1;
            result.dead += @intFromBool(try row.get(bool, 0));
        }
        return .{ .recovered = result };
    }

    fn stats(self: Store) DbError!types.Outcome {
        var rows = try self.db.query(self.index(.stats), &.{});
        defer rows.deinit();
        const row = try rows.next() orelse return error.InvalidRow;
        const depth = try row.get(i64, 0);
        const age = try row.get(i64, 1);
        if (depth < 0 or age < 0) return error.InvalidRow;
        if (try rows.next() != null) return error.InvalidRow;
        return .{ .stats = .{ .depth = @intCast(depth), .oldest_age_ms = @intCast(age) } };
    }

    fn cursor(self: Store, name: []const u8) DbError!types.Outcome {
        var rows = try self.db.query(self.index(.cursor), &.{.{ .value = .{ .text = name } }});
        defer rows.deinit();
        const row = try rows.next() orelse return error.InvalidRow;
        const now = try row.get(i64, 0);
        const next: ?i64 = switch (try row.value(1)) {
            .int8 => |value| if (value >= 0) value else return error.InvalidRow,
            .null => null,
            else => return error.InvalidRow,
        };
        if (now < 0 or try rows.next() != null) return error.InvalidRow;
        return .{ .cursor = .{ .next_ms = next, .now_ms = now } };
    }

    fn schedule(self: Store, tick: types.Tick) DbError!types.Outcome {
        const name = sql.Param{ .value = .{ .text = tick.schedule.name } };
        if (tick.expected_next_ms) |expected| {
            try self.db.exec(self.index(.advance_cursor), &.{
                name, integer(tick.next_ms), integer(expected),
            });
        } else {
            try self.db.exec(self.index(.create_cursor), &.{ name, integer(tick.next_ms) });
        }
        if (c.sqlite3_changes(self.db.handle.?) == 0) return .{ .scheduled = .stale };
        const at = tick.tick_ms orelse return .{ .scheduled = .skipped };
        const overlap = tick.schedule.overlap;
        if (overlap == .replace) try self.db.exec(self.index(.replace), &.{ name, integer(at) });
        const job = tick.schedule.job;
        try self.db.exec(self.index(.tick), &.{
            name,
            integer(at),
            .{ .value = .{ .text = job.kind } },
            .{ .value = .{ .bytea = job.payload } },
            integer(job.max_attempts),
            .{ .value = .{ .bool = overlap == .skip } },
        });
        if (c.sqlite3_changes(self.db.handle.?) == 1) return .{ .scheduled = .enqueued };
        if (overlap == .skip) return .{ .scheduled = .skipped };
        return error.Storage;
    }
};

const DbError = sqlite.Error || types.Error;

fn map_error(err: DbError) types.Error {
    return switch (err) {
        error.SqliteBusy, error.ConnectionBusy => error.Busy,
        error.ConnectionClosed, error.NotReady => error.NotReady,
        error.InvalidConfiguration => error.InvalidConfiguration,
        error.InvalidRow, error.NullValue, error.InvalidValue, error.TypeMismatch => error.InvalidRow,
        error.LeaseLost => error.LeaseLost,
        else => error.Storage,
    };
}

fn check_connection(db: *sqlite.Db, slot: usize) DbError!void {
    // The schema checks text byte lengths and NULs in the database encoding.
    {
        try db.prepare(slot, "PRAGMA encoding");
        var rows = try db.query(slot, &.{});
        defer rows.deinit();
        const row = try rows.next() orelse return error.InvalidConfiguration;
        if (!std.mem.eql(u8, try row.get([]const u8, 0), "UTF-8")) return error.InvalidConfiguration;
    }
    try db.prepare(slot, "PRAGMA busy_timeout");
    var rows = try db.query(slot, &.{});
    defer rows.deinit();
    const row = try rows.next() orelse return error.InvalidConfiguration;
    if (try row.get(i64, 0) != 0) return error.InvalidConfiguration;
}

fn integer(value: i64) sql.Param {
    return .{ .value = .{ .int8 = value } };
}

const Statement = enum {
    probe,
    begin,
    commit,
    rollback,
    enqueue,
    stats,
    claim,
    quarantine,
    renew,
    finish,
    recover,
    cursor,
    advance_cursor,
    create_cursor,
    replace,
    tick,
};

// SQLite fixes 'now' within each statement. Round the fractional Unix second
// to recover the millisecond represented by the database clock.
const now_ms = "CAST(unixepoch('subsec') * 1000 + 0.5 AS INTEGER)";
const lease_guard = " WHERE id=?1 AND lease_owner=?2 AND attempts=?3 " ++
    "AND state='leased' AND leased_until>" ++ now_ms;

// Compare one eligible ordinary job and one scheduled head under the writer lock.
const claim_candidates =
    "WITH ordinary AS (" ++
    "SELECT id,run_at FROM uwz_jobs INDEXED BY uwz_jobs_claim " ++
    "WHERE state='queued' AND schedule_name IS NULL " ++
    "AND run_at<=" ++ now_ms ++ " ORDER BY run_at,id LIMIT 1), " ++
    "scheduled AS (SELECT head_id,due_ms FROM uwz_job_schedules INDEXED BY uwz_schedules_due " ++
    "WHERE due_ms<=" ++ now_ms ++ " ORDER BY due_ms,head_id LIMIT 1), " ++
    "candidates AS (SELECT id,run_at FROM ordinary UNION ALL SELECT head_id,due_ms FROM scheduled) ";

fn source(statement: Statement) []const u8 {
    return switch (statement) {
        .probe => @import("schema.zig").probe("main."),
        .begin => "BEGIN IMMEDIATE",
        .commit => "COMMIT",
        .rollback => "ROLLBACK",
        .enqueue => "INSERT INTO uwz_jobs " ++
            "(kind,payload,max_attempts,run_at,idempotency_key,created_at,updated_at) " ++
            "VALUES(?1,?2,?3,COALESCE(NULLIF(?4,0)," ++ now_ms ++ "),?5," ++
            now_ms ++ "," ++ now_ms ++ ") ON CONFLICT(idempotency_key) DO NOTHING",
        .stats => "SELECT depth,max(0,COALESCE(" ++ now_ms ++
            "-(SELECT created_at FROM uwz_jobs INDEXED BY uwz_jobs_age " ++
            "WHERE state='queued' ORDER BY created_at LIMIT 1),0)) " ++
            "FROM uwz_job_depth WHERE id=1",
        .claim => claim_candidates ++ "UPDATE uwz_jobs SET state='leased',attempts=attempts+1,lease_owner=?1," ++
            "leased_until=" ++ now_ms ++ "+?2,updated_at=" ++ now_ms ++
            " WHERE id=(SELECT id FROM candidates ORDER BY run_at,id LIMIT 1) AND state='queued' " ++
            "RETURNING id,lease_owner,attempts,max_attempts,kind,payload,idempotency_key",
        .quarantine => "UPDATE uwz_jobs SET state='dead',last_error='invalid_row'," ++
            "lease_owner=NULL,leased_until=NULL,updated_at=" ++ now_ms ++
            " WHERE id=?1 AND lease_owner=?2 AND state='leased'",
        .renew => "UPDATE uwz_jobs SET leased_until=" ++ now_ms ++ "+?4,updated_at=" ++
            now_ms ++ lease_guard,
        .finish => "UPDATE uwz_jobs SET lease_owner=NULL,leased_until=NULL,last_error=?5," ++
            "state=CASE WHEN ?4='queued' AND attempts>=max_attempts THEN 'dead' ELSE ?4 END," ++
            "run_at=CASE WHEN ?4='queued' AND attempts<max_attempts THEN " ++ now_ms ++
            "+?6 ELSE run_at END,updated_at=" ++ now_ms ++ lease_guard ++ " RETURNING state='dead'",
        .recover => "UPDATE uwz_jobs SET lease_owner=NULL,leased_until=NULL," ++
            "state=CASE WHEN attempts>=max_attempts THEN 'dead' ELSE 'queued' END," ++
            "last_error='lease_expired',run_at=" ++ now_ms ++ ",updated_at=" ++ now_ms ++
            " WHERE id IN (SELECT id FROM uwz_jobs WHERE state='leased' AND leased_until<=" ++
            now_ms ++ " ORDER BY leased_until,id LIMIT ?1) RETURNING state='dead'",
        .cursor => "SELECT " ++ now_ms ++ ",(SELECT next_ms FROM uwz_job_schedules WHERE name=?1)",
        .advance_cursor => "UPDATE uwz_job_schedules SET next_ms=?2 WHERE name=?1 AND next_ms=?3",
        .create_cursor => "INSERT INTO uwz_job_schedules(name,next_ms) VALUES(?1,?2) " ++
            "ON CONFLICT(name) DO NOTHING",
        .replace => "UPDATE uwz_jobs SET state='canceled',lease_owner=NULL,leased_until=NULL," ++
            "last_error='replaced',updated_at=" ++ now_ms ++
            " WHERE schedule_name=?1 AND scheduled_at<?2 AND state IN ('queued','leased')",
        .tick => "INSERT INTO uwz_jobs " ++
            "(schedule_name,scheduled_at,kind,payload,max_attempts," ++
            "run_at,created_at,updated_at) " ++
            "SELECT ?1,?2,?3,?4,?5,?2," ++ now_ms ++ "," ++ now_ms ++
            " WHERE NOT ?6 OR NOT EXISTS (SELECT 1 FROM uwz_jobs WHERE schedule_name=?1 " ++
            "AND scheduled_at<?2 AND state IN ('queued','leased'))",
    };
}

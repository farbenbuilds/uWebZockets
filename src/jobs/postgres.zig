//! One PostgreSQL statement per job transition on the application's SQL pool.
const std = @import("std");
const sql = @import("../sql/root.zig");
const types = @import("types.zig");
const probe_sql = @import("schema.zig").probe("public.");

const max_parameters = 8;
const claim_columns = 7;

/// Append this migration to the application's ordered SQL migration list.
pub fn migration(comptime id: u64) sql.migrate.Migration {
    return sql.migrate.embedded(id, "uwz_jobs", @embedFile("postgres.sql"));
}

/// Caller-owned storage for one query. Keep borrowed job slices, the claim
/// destination and this address valid until the callback starts.
pub const Operation = struct {
    query: sql.Query = undefined,
    params: [max_parameters]sql.Param = undefined,
    action: types.Action = undefined,
    context: *anyopaque = undefined,
    callback: ?types.Callback = null,

    fn prepare(
        self: *Operation,
        action: types.Action,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        if (self.callback != null) return error.Busy;
        try action.validate();
        self.action = action;
        self.context = context;
        self.callback = callback;
        self.query = bind(self, action);
    }

    fn complete(context: *anyopaque, result: sql.QueryOutcome) void {
        const self: *Operation = @ptrCast(@alignCast(context));
        const callback = self.callback.?;
        const user_context = self.context;
        const outcome: types.Outcome = switch (result) {
            .failure => |failure| .{ .failure = storage_error(failure) },
            .success => |success| decode(self, success) catch .{ .failure = error.InvalidRow },
        };
        self.* = .{};
        callback(user_context, outcome);
    }
};

/// The SQL database and all submitted operations belong to the same worker.
pub const Store = struct {
    db: *sql.Db,

    /// Check runtime statements before starting workers. The application's
    /// migration runner has independent history and script size requirements.
    pub fn validate(self: *const Store) types.Error!void {
        const config = &self.db.config;
        const limits = config.limits;
        if (limits.max_parameters < max_parameters or limits.max_columns < claim_columns)
            return error.InvalidConfiguration;
        if (limits.max_field_bytes < types.max_payload_bytes or limits.max_rows < 1)
            return error.InvalidConfiguration;
        if (limits.max_message_bytes < claim_message or limits.max_response_bytes < claim_response)
            return error.InvalidConfiguration;
        if (limits.max_statement_bytes < longest_statement or config.write_bytes < max_write)
            return error.InvalidConfiguration;
    }

    /// Enqueue succeeds provisionally until the caller commits its transaction.
    pub fn enqueue(
        self: *Store,
        op: *Operation,
        tx: *sql.Tx,
        job: types.Enqueue,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        if (tx.db != self.db or tx.state != .active) return error.InvalidTransaction;
        self.db.pool.validate(tx.lease) catch return error.InvalidTransaction;
        if (self.db.connections[tx.lease.index].transaction_status != 'T')
            return error.InvalidTransaction;
        try op.prepare(.{ .enqueue_detached = job }, context, callback);
        errdefer op.* = .{};
        tx.query(&op.query) catch |err| return storage_error(err);
    }

    /// A submission error invokes no callback. An accepted operation completes
    /// once and its slot may be resubmitted from within that callback.
    pub fn submit(
        self: *Store,
        op: *Operation,
        action: types.Action,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        try op.prepare(action, context, callback);
        errdefer op.* = .{};
        self.db.query(&op.query) catch |err| return storage_error(err);
    }

    /// Cancellation may complete inline. A lost reply cannot prove rollback.
    pub fn cancel(self: *Store, op: *Operation) types.Error!void {
        if (op.callback == null) return error.NotReady;
        self.db.cancel(&op.query) catch |err| return storage_error(err);
    }
};

fn storage_error(err: sql.RuntimeError) types.Error {
    return switch (err) {
        error.InvalidTransaction,
        error.StaleLease,
        error.WrongPool,
        error.WrongWorker,
        => error.InvalidTransaction,
        error.Canceled, error.Stopped => error.Stopping,
        error.NotReady => error.NotReady,
        error.PoolExhausted, error.ConnectionBusy, error.QueryAlreadyActive => error.Busy,
        else => error.Storage,
    };
}

/// Only statement literals reach Parse. The pool may defer encoding Bind
/// until a connection becomes available, so parameters live in the slot.
fn request(op: *Operation, comptime text: []const u8, values: []const sql.Value) sql.Query {
    std.debug.assert(values.len <= op.params.len);
    for (op.params[0..values.len], values) |*param, value| param.* = .{ .value = value };
    return .{
        .statement = .{ .name = "", .sql = text },
        .params = op.params[0..values.len],
        // Claims measure the lease from submission. Retry on a later poll
        // instead of starting a lease after a pool wait or during shutdown.
        .wait_for_connection = op.action != .claim,
        .context = op,
        .callback = Operation.complete,
    };
}

fn bind(op: *Operation, action: types.Action) sql.Query {
    return switch (action) {
        .probe => request(op, probe_sql, &.{}),
        .enqueue_detached => |job| request(op, enqueue_sql, &.{
            .{ .text = job.kind },
            .{ .bytea = job.payload },
            .{ .int2 = job.max_attempts },
            .{ .int8 = job.run_at_ms },
            if (job.idempotency_key) |key| .{ .text = key } else .null,
        }),
        .claim => |claim| request(op, claim_sql, &.{
            .{ .int8 = claim.owner },
            .{ .int8 = claim.lease_ms },
        }),
        .renew => |renew| request(op, renew_sql, &.{
            .{ .int8 = renew.lease.id },
            .{ .int8 = renew.lease.owner },
            .{ .int2 = renew.lease.attempt },
            .{ .int8 = renew.lease_ms },
        }),
        .finish => |finish| request(op, finish_sql, &.{
            .{ .int8 = finish.lease.id },
            .{ .int8 = finish.lease.owner },
            .{ .int2 = finish.lease.attempt },
            .{ .text = @tagName(finish.disposition) },
            .{ .text = @tagName(finish.reason) },
            .{ .int8 = finish.delay_ms },
        }),
        .recover => |limit| request(op, recover_sql, &.{.{ .int8 = limit }}),
        .stats => request(op, stats_sql, &.{}),
        .cursor => |name| request(op, cursor_sql, &.{.{ .text = name }}),
        .schedule => |tick| request(op, schedule_sql, &.{
            .{ .text = tick.schedule.name },
            if (tick.expected_next_ms) |expected| .{ .int8 = expected } else .null,
            .{ .int8 = tick.next_ms },
            if (tick.tick_ms) |ms| .{ .int8 = ms } else .null,
            .{ .text = @tagName(tick.schedule.overlap) },
            .{ .text = tick.schedule.job.kind },
            .{ .bytea = tick.schedule.job.payload },
            .{ .int2 = tick.schedule.job.max_attempts },
        }),
    };
}

/// Reject unexpected result shapes before writing to a worker slot. Every
/// statement, including batch recovery, returns at most one row.
fn decode(op: *const Operation, result: sql.QueryResult) sql.SqlError!types.Outcome {
    const expected_status: u8 = if (op.query.auto_release) 'I' else 'T';
    if (result.transaction_status != expected_status) return .{ .failure = error.Storage };
    const columns: usize = switch (op.action) {
        .probe, .enqueue_detached, .renew, .finish => 1,
        .claim => claim_columns,
        .recover, .stats, .cursor, .schedule => 2,
    };
    var rows = result.rows;
    if (rows.columns.len != columns) return error.TypeMismatch;
    const row = (try rows.next()) orelse return switch (op.action) {
        .enqueue_detached => .{ .enqueued = false },
        .claim => .{ .claimed = false },
        .renew, .finish => .{ .failure = error.LeaseLost },
        else => error.InvalidValue,
    };
    if ((try rows.next()) != null) return error.TooManyRows;
    return switch (op.action) {
        .probe => if (try row.get(bool, 0)) .ready else error.InvalidValue,
        .enqueue_detached => if (try row.get(i64, 0) > 0)
            .{ .enqueued = true }
        else
            error.InvalidValue,
        .claim => |claim| try copy_claim(claim, row),
        .renew => |renew| if (try row.get(i64, 0) == renew.lease.id)
            .renewed
        else
            error.InvalidValue,
        .finish => |finish| .{ .finished = try disposition(finish, try row.get([]const u8, 0)) },
        .recover => |limit| blk: {
            const expired = try row.get(i64, 0);
            const dead = try row.get(i64, 1);
            if (expired < 0 or expired > limit or dead < 0 or dead > expired)
                return error.InvalidValue;
            break :blk .{ .recovered = .{ .expired = @intCast(expired), .dead = @intCast(dead) } };
        },
        .stats => blk: {
            const depth = try row.get(i64, 0);
            const age = try row.get(i64, 1);
            if (depth < 0 or age < 0) return error.InvalidValue;
            break :blk .{ .stats = .{ .depth = @intCast(depth), .oldest_age_ms = @intCast(age) } };
        },
        .cursor => blk: {
            const now_ms = try row.get(i64, 0);
            const next_ms: ?i64 = switch (try row.value(1)) {
                .null => null,
                .int8 => |ms| ms,
                else => return error.TypeMismatch,
            };
            if (now_ms < 0 or (next_ms orelse 0) < 0) return error.InvalidValue;
            break :blk .{ .cursor = .{ .now_ms = now_ms, .next_ms = next_ms } };
        },
        .schedule => blk: {
            const advanced = try row.get(bool, 0);
            const enqueued = try row.get(bool, 1);
            if (!advanced and enqueued) return error.InvalidValue;
            if (!advanced) return .{ .scheduled = .stale };
            break :blk .{ .scheduled = if (enqueued) .enqueued else .skipped };
        },
    };
}

fn copy_claim(claim: types.Claim, row: sql.Row) sql.SqlError!types.Outcome {
    const owner = try row.get(i64, 1);
    if (owner != claim.owner) return error.InvalidValue;
    const kind = try row.value(4);
    const payload = try row.value(5);
    if (kind != .text or payload != .bytea) return error.TypeMismatch;
    const key: ?[]const u8 = switch (try row.value(6)) {
        .null => null,
        .text => |bytes| bytes,
        else => return error.TypeMismatch,
    };
    claim.dest.copy(.{
        .id = try row.get(i64, 0),
        .owner = owner,
        .attempt = try row.get(i16, 2),
        .max_attempts = try row.get(i16, 3),
        .kind = kind.text,
        .payload = payload.bytea,
        .idempotency_key = key,
    }) catch return error.InvalidValue;
    return .{ .claimed = true };
}

fn disposition(finish: types.Finish, state: []const u8) sql.SqlError!types.Disposition {
    if (finish.disposition == .completed) {
        if (!std.mem.eql(u8, state, "completed")) return error.InvalidValue;
        return .completed;
    }
    if (std.mem.eql(u8, state, "dead")) return .dead;
    if (finish.disposition == .dead or !std.mem.eql(u8, state, "queued"))
        return error.InvalidValue;
    return finish.disposition;
}

// A stable timestamp keeps due and expiry predicates usable as index bounds.
const stamp =
    \\WITH stamp AS (SELECT floor(extract(epoch FROM statement_timestamp()) * 1000)::bigint AS ms)
;

const enqueue_sql = stamp ++
    \\ INSERT INTO public.uwz_jobs
    \\     (kind, payload, max_attempts, run_at, idempotency_key, created_at, updated_at)
    \\ SELECT $1, $2, $3, coalesce(nullif($4, 0), ms), $5::text, ms, ms FROM stamp
    \\ ON CONFLICT (idempotency_key) DO NOTHING RETURNING id
;

// Merge ordered ordinary work with the first active row of each schedule.
// Lock each candidate only as it is visited, so a busy head blocks just its
// own schedule and an unrelated job remains available to other workers.
const claim_sql = stamp ++
    \\, available AS (
    \\    (SELECT id, run_at FROM public.uwz_jobs
    \\     WHERE state = 'queued' AND schedule_name IS NULL AND run_at <= (SELECT ms FROM stamp)
    \\     ORDER BY run_at, id)
    \\    UNION ALL
    \\    (SELECT h.id, h.run_at FROM public.uwz_job_schedules s CROSS JOIN LATERAL (
    \\        SELECT id, state, run_at FROM public.uwz_jobs
    \\        WHERE schedule_name = s.name AND state IN ('queued', 'leased')
    \\        ORDER BY scheduled_at LIMIT 1
    \\    ) h WHERE h.state = 'queued' AND h.run_at <= (SELECT ms FROM stamp)
    \\     ORDER BY h.run_at, h.id)
    \\), candidate AS (
    \\    SELECT picked.id FROM available a CROSS JOIN LATERAL (
    \\        SELECT j.id FROM public.uwz_jobs j
    \\        WHERE j.id = a.id AND j.state = 'queued' AND j.run_at = a.run_at
    \\        FOR UPDATE SKIP LOCKED
    \\    ) picked ORDER BY a.run_at, a.id LIMIT 1
    \\)
    \\UPDATE public.uwz_jobs j
    \\SET state = 'leased', attempts = j.attempts + 1, lease_owner = $1,
    \\    leased_until = stamp.ms + $2, updated_at = stamp.ms
    \\FROM candidate, stamp WHERE j.id = candidate.id
    \\RETURNING j.id, j.lease_owner, j.attempts, j.max_attempts,
    \\          j.kind, j.payload, j.idempotency_key
;

// Check expiry after obtaining the lock. A blocked heartbeat must never
// resurrect a lease that expired during the wait.
const owned =
    \\WITH locked AS (
    \\    SELECT id, leased_until FROM public.uwz_jobs
    \\    WHERE id = $1 AND lease_owner = $2 AND attempts = $3 AND state = 'leased'
    \\    FOR UPDATE
    \\), owned AS (
    \\    SELECT locked.*, floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint AS ms
    \\    FROM locked
    \\)
;

const renew_sql = owned ++
    \\ UPDATE public.uwz_jobs j SET leased_until = owned.ms + $4, updated_at = owned.ms
    \\ FROM owned WHERE j.id = owned.id AND owned.leased_until > owned.ms
    \\ RETURNING j.id
;

const finish_sql = owned ++
    \\ UPDATE public.uwz_jobs j
    \\ SET state = CASE WHEN $4 = 'completed' THEN 'completed'
    \\                  WHEN $4 = 'dead' OR j.attempts >= j.max_attempts THEN 'dead'
    \\                  ELSE 'queued' END,
    \\     run_at = CASE WHEN $4 IN ('release', 'retry') AND j.attempts < j.max_attempts
    \\                   THEN owned.ms + $6 ELSE j.run_at END,
    \\     lease_owner = NULL, leased_until = NULL,
    \\     last_error = nullif($5, 'none'), updated_at = owned.ms
    \\ FROM owned WHERE j.id = owned.id AND owned.leased_until > owned.ms
    \\ RETURNING j.state
;

const recover_sql = stamp ++
    \\, expired AS (
    \\    SELECT j.id FROM public.uwz_jobs j, stamp
    \\    WHERE j.state = 'leased' AND j.leased_until <= stamp.ms
    \\    ORDER BY j.leased_until, j.id LIMIT $1 FOR UPDATE OF j SKIP LOCKED
    \\), recovered AS (
    \\    UPDATE public.uwz_jobs j
    \\    SET state = CASE WHEN j.attempts >= j.max_attempts THEN 'dead' ELSE 'queued' END,
    \\        lease_owner = NULL, leased_until = NULL, last_error = 'lease_expired',
    \\        updated_at = stamp.ms, run_at = stamp.ms
    \\    FROM expired, stamp WHERE j.id = expired.id RETURNING j.state
    \\)
    \\SELECT count(*), count(*) FILTER (WHERE state = 'dead') FROM recovered
;

const stats_sql = stamp ++
    \\ SELECT count(*), greatest(0, (SELECT ms FROM stamp) - min(created_at))
    \\ FROM public.uwz_jobs WHERE state = 'queued'
;

const cursor_sql = stamp ++
    \\ SELECT ms, (SELECT next_ms FROM public.uwz_job_schedules WHERE name = $1) FROM stamp
;

// The disjoint creation and update paths both return the schedule name only
// to the winning scheduler. Every mutation depends on that returned row.
const schedule_sql = stamp ++
    \\, created AS (
    \\    INSERT INTO public.uwz_job_schedules (name, next_ms)
    \\    SELECT $1, $3 WHERE $2::bigint IS NULL ON CONFLICT (name) DO NOTHING RETURNING name
    \\), advanced AS (
    \\    UPDATE public.uwz_job_schedules SET next_ms = $3
    \\    WHERE name = $1 AND next_ms = $2 RETURNING name
    \\), won AS (
    \\    SELECT name FROM created UNION ALL SELECT name FROM advanced
    \\), retired AS (
    \\    UPDATE public.uwz_jobs j
    \\    SET state = 'canceled', lease_owner = NULL, leased_until = NULL,
    \\        last_error = 'replaced', updated_at = stamp.ms
    \\    FROM won, stamp
    \\    WHERE $5 = 'replace' AND j.schedule_name = won.name
    \\      AND j.scheduled_at < $4::bigint AND j.state IN ('queued', 'leased')
    \\), inserted AS (
    \\    INSERT INTO public.uwz_jobs
    \\        (kind, payload, max_attempts, run_at, created_at, updated_at,
    \\         schedule_name, scheduled_at)
    \\    SELECT $6, $7, $8, $4, stamp.ms, stamp.ms, won.name, $4 FROM won, stamp
    \\    WHERE $4 IS NOT NULL AND ($5 <> 'skip' OR NOT EXISTS (
    \\        SELECT FROM public.uwz_jobs older
    \\        WHERE older.schedule_name = won.name AND older.scheduled_at < $4
    \\          AND older.state IN ('queued', 'leased')
    \\    ))
    \\    RETURNING id
    \\)
    \\SELECT EXISTS (SELECT FROM won), EXISTS (SELECT FROM inserted)
;

// DataRow has a header, a column count, signed field lengths and binary
// values. RowDescription adds a terminated name and 18 bytes per column.
const claim_bytes = 2 * 8 + 2 * 2 + types.max_kind_bytes + types.max_payload_bytes +
    types.max_key_bytes;
const claim_message = 5 + 2 + 4 * claim_columns + claim_bytes;
const claim_names = "id".len + "lease_owner".len + "attempts".len + "max_attempts".len +
    "kind".len + "payload".len + "idempotency_key".len;
const claim_description = 5 + 2 + 19 * claim_columns + claim_names;
// ParseComplete, BindComplete, RowDescription, DataRow, CommandComplete, ReadyForQuery.
const claim_response = 5 + 5 + claim_description + claim_message + 5 + "UPDATE 1\x00".len + 6;

const longest_statement = @max(
    probe_sql.len,
    enqueue_sql.len,
    claim_sql.len,
    renew_sql.len,
    finish_sql.len,
    recover_sql.len,
    stats_sql.len,
    cursor_sql.len,
    schedule_sql.len,
);
// Unnamed Parse, Bind, Describe, Execute and Sync consume 48 fixed bytes.
// Each parameter adds a four-byte OID and a four-byte length.
const schedule_bytes = 2 * types.max_kind_bytes + types.max_payload_bytes + 3 * 8 +
    "replace".len + 2;
const enqueue_bytes = types.max_kind_bytes + types.max_payload_bytes + 2 + 8 + types.max_key_bytes;
const max_write = 48 + @max(
    longest_statement + 8 * max_parameters + schedule_bytes,
    enqueue_sql.len + 8 * 5 + enqueue_bytes,
);

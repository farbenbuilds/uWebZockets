//! Shared admission limits, durable row format and storage operations.
const std = @import("std");

pub const max_kind_bytes = 64;
pub const max_key_bytes = 128;
pub const max_payload_bytes = 4096;
pub const max_concurrency = 8;
pub const max_handlers = 32;
pub const max_schedules = 32;

/// No database diagnostics or application data cross this boundary.
pub const Error = error{
    InvalidKind,
    InvalidKey,
    PayloadTooLarge,
    InvalidConfiguration,
    InvalidTransaction,
    InvalidRow,
    Busy,
    NotReady,
    Storage,
    LeaseLost,
    StaleCompletion,
    Stopping,
};

/// Both SQL engines require portable, nonempty text for names and keys.
pub fn valid_text(value: []const u8, limit: usize) bool {
    if (value.len == 0 or value.len > limit) return false;
    return std.mem.indexOfScalar(u8, value, 0) == null and std.unicode.utf8ValidateSlice(value);
}

/// Borrowed until the enqueue callback. Zero run_at_ms means immediately.
pub const Enqueue = struct {
    kind: []const u8,
    payload: []const u8 = "",
    max_attempts: u8 = 3,
    run_at_ms: i64 = 0,
    idempotency_key: ?[]const u8 = null,

    pub fn validate(self: Enqueue) Error!void {
        if (!valid_text(self.kind, max_kind_bytes)) return error.InvalidKind;
        if (self.payload.len > max_payload_bytes) return error.PayloadTooLarge;
        if (self.idempotency_key) |key| {
            if (!valid_text(key, max_key_bytes)) return error.InvalidKey;
        }
        if (self.max_attempts == 0 or self.run_at_ms < 0) return error.InvalidConfiguration;
    }
};

/// Attempt changes even when the same owner reclaims an expired row.
pub const Lease = struct {
    id: i64,
    owner: i64,
    attempt: u8,

    fn validate(self: Lease) Error!void {
        if (self.id <= 0 or self.owner <= 0 or self.attempt == 0) return error.InvalidConfiguration;
    }
};

/// Borrowed SQL values, validated before converting to in-memory widths.
pub const Fields = struct {
    id: i64,
    owner: i64,
    attempt: i64,
    max_attempts: i64,
    kind: []const u8,
    payload: []const u8,
    idempotency_key: ?[]const u8,
};

/// A worker slot owns the claimed bytes after its SQL callback returns.
pub const Job = struct {
    lease: Lease,
    max_attempts: u8,
    kind_bytes: [max_kind_bytes]u8,
    payload_bytes: [max_payload_bytes]u8,
    key_bytes: [max_key_bytes]u8,
    kind_len: u8,
    payload_len: u16,
    key_len: u8,

    pub fn copy(self: *Job, row: Fields) Error!void {
        if (row.id <= 0 or row.owner <= 0 or row.attempt <= 0) return error.InvalidRow;
        if (row.max_attempts < row.attempt or row.max_attempts > std.math.maxInt(u8)) return error.InvalidRow;
        const job = Enqueue{ .kind = row.kind, .payload = row.payload, .idempotency_key = row.idempotency_key };
        job.validate() catch return error.InvalidRow;
        self.lease = .{ .id = row.id, .owner = row.owner, .attempt = @intCast(row.attempt) };
        self.max_attempts = @intCast(row.max_attempts);
        self.kind_len = @intCast(row.kind.len);
        self.payload_len = @intCast(row.payload.len);
        const key = row.idempotency_key orelse "";
        self.key_len = @intCast(key.len);
        @memcpy(self.kind_bytes[0..self.kind_len], row.kind);
        @memcpy(self.payload_bytes[0..self.payload_len], row.payload);
        @memcpy(self.key_bytes[0..self.key_len], key);
    }

    pub fn kind(self: *const Job) []const u8 {
        return self.kind_bytes[0..self.kind_len];
    }

    pub fn payload(self: *const Job) []const u8 {
        return self.payload_bytes[0..self.payload_len];
    }

    pub fn idempotency_key(self: *const Job) ?[]const u8 {
        if (self.key_len == 0) return null;
        return self.key_bytes[0..self.key_len];
    }
};

/// Queue serializes all occurrences. Replace fences any older active lease.
pub const Overlap = enum { skip, queue, replace };
/// Catch up advances one interval at a time. Coalesce keeps the latest due tick.
pub const Missed = enum { skip, coalesce, catch_up };

/// Interval policies are mandatory and shared by every scheduler of this name.
pub const Schedule = struct {
    name: []const u8,
    job: Enqueue,
    first_run_at_ms: i64,
    interval_ms: u32,
    overlap: Overlap,
    missed: Missed,

    pub fn validate(self: Schedule) Error!void {
        if (!valid_text(self.name, max_kind_bytes)) return error.InvalidConfiguration;
        if (self.first_run_at_ms < 0 or self.interval_ms == 0) return error.InvalidConfiguration;
        if (self.job.idempotency_key != null or self.job.run_at_ms != 0) return error.InvalidConfiguration;
        try self.job.validate();
    }
};

/// A null expected cursor creates the first row. A null tick only advances it.
pub const Tick = struct {
    schedule: Schedule,
    expected_next_ms: ?i64,
    tick_ms: ?i64,
    next_ms: i64,

    pub fn validate(self: Tick) Error!void {
        try self.schedule.validate();
        const previous = self.expected_next_ms orelse self.schedule.first_run_at_ms;
        if (previous < 0 or self.next_ms <= previous) return error.InvalidConfiguration;
        if (@mod(self.next_ms - previous, self.schedule.interval_ms) != 0) return error.InvalidConfiguration;
        if (self.tick_ms) |tick| {
            if (tick < previous or self.next_ms - self.schedule.interval_ms != tick) return error.InvalidConfiguration;
        }
    }
};

/// Portable reasons stored in last_error. Handler text and payloads stay private.
pub const Reason = enum { none, handler, timeout, unknown_kind, lease_expired, shutdown, replaced, invalid_row };
pub const Disposition = enum { completed, retry, dead, release };

/// Claim a single free worker slot. The caller retains the destination.
pub const Claim = struct { owner: i64, lease_ms: u32, dest: *Job };
pub const Renew = struct { lease: Lease, lease_ms: u32 };
pub const Finish = struct {
    lease: Lease,
    disposition: Disposition,
    reason: Reason = .none,
    delay_ms: u32 = 0,

    fn validate(self: Finish) Error!void {
        try self.lease.validate();
        if (self.disposition != .retry and self.delay_ms != 0) return error.InvalidConfiguration;
        switch (self.disposition) {
            .completed => if (self.reason != .none) return error.InvalidConfiguration,
            .retry, .dead => if (self.reason == .none) return error.InvalidConfiguration,
            .release => if (self.reason != .shutdown) return error.InvalidConfiguration,
        }
    }
};

/// Bounded SQL actions. Only the explicit detached operation bypasses a caller transaction.
pub const Action = union(enum) {
    probe,
    enqueue_detached: Enqueue,
    claim: Claim,
    renew: Renew,
    finish: Finish,
    recover: u8,
    stats,
    cursor: []const u8,
    schedule: Tick,

    pub fn validate(self: Action) Error!void {
        switch (self) {
            .enqueue_detached => |job| try job.validate(),
            .claim => |c| if (c.owner <= 0 or c.lease_ms == 0) return error.InvalidConfiguration,
            .renew => |r| {
                try r.lease.validate();
                if (r.lease_ms == 0) return error.InvalidConfiguration;
            },
            .finish => |f| try f.validate(),
            .recover => |limit| if (limit == 0 or limit > max_concurrency) return error.InvalidConfiguration,
            .probe, .stats => {},
            .cursor => |name| if (!valid_text(name, max_kind_bytes)) return error.InvalidConfiguration,
            .schedule => |tick| try tick.validate(),
        }
    }
};

/// Queue depth includes delayed rows. Age is measured from the oldest queued creation.
pub const Stats = struct { depth: u64, oldest_age_ms: u64 };
pub const Recovery = struct { expired: u8, dead: u8 };
pub const Cursor = struct { next_ms: ?i64, now_ms: i64 };
pub const Scheduled = enum { enqueued, skipped, stale };

/// A false enqueue means the supplied idempotency key already exists.
/// A successful finish reports the actual disposition after the attempt limit.
pub const Outcome = union(enum) {
    failure: Error,
    ready,
    enqueued: bool,
    claimed: bool,
    /// The claim found an invalid imported row and moved it to the dead letter state.
    quarantined,
    renewed,
    finished: Disposition,
    recovered: Recovery,
    stats: Stats,
    cursor: Cursor,
    scheduled: Scheduled,
};

/// Accepted operations deliver one completion, possibly before submission returns.
pub const Callback = *const fn (context: *anyopaque, outcome: Outcome) void;

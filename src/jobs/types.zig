/// Borrowed until the enqueue callback. Times are Unix milliseconds.
pub const Enqueue = struct {
    kind: []const u8,
    payload: []const u8 = "",
    max_attempts: u8 = 3,
    run_at_ms: i64 = 0,
    idempotency_key: ?[]const u8 = null,
};

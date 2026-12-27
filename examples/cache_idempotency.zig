//! One reservation row is both the effect and its immutable receipt.
//! This in-memory database protects retries only for this connection's lifetime.
const std = @import("std");
const uz = @import("uWebZockets");
const sqlite = uz.sql.sqlite;

const Request = struct { account_id: u32, request_id: u32, seats: u16 };
const Receipt = struct { id: i64, seats: i32 };
const Rejection = error{ IdempotencyConflict, InvalidSeatCount };
const Receipts = uz.memory_cache.cache(Receipt, .{ .capacity = 1 });
const schema = 0;
const insert = 1;
const lookup = 2;
const verify = 3;

pub fn main() !void {
    var statements: [verify + 1]sqlite.Prepared = undefined;
    var lookaside: [16 * 1024]u8 align(8) = undefined;
    var db = try sqlite.Db.init(.{ .path = ":memory:" }, &statements, &lookaside);
    defer db.deinit();
    try db.prepare(schema,
        \\CREATE TABLE reservations (
        \\  id INTEGER PRIMARY KEY, account_id INTEGER NOT NULL, request_id INTEGER NOT NULL,
        \\  seats INTEGER NOT NULL CHECK (seats > 0), UNIQUE (account_id, request_id)
        \\)
    );
    try db.exec(schema, &.{});
    try db.prepare(insert,
        \\INSERT INTO reservations(account_id, request_id, seats) VALUES (?1, ?2, ?3)
        \\ON CONFLICT (account_id, request_id) DO NOTHING
    );
    try db.prepare(lookup,
        \\SELECT id, seats FROM reservations WHERE account_id = ?1 AND request_id = ?2
    );
    try db.prepare(verify,
        \\SELECT count(*), min(id), min(seats) FROM reservations
        \\WHERE account_id = ?1 AND request_id = ?2
    );
    db.seal();

    var receipts: Receipts = undefined;
    try receipts.init(.{ .default_ttl_ms = 1_000 });
    defer receipts.deinit();
    const original = Request{ .account_id = 7, .request_id = 42, .seats = 2 };
    var changed = original;
    changed.seats += 1;
    var invalid = original;
    invalid.seats = 0;

    const id = try reserve(&db, &receipts, original, 0);
    try expect_rejection(&db, &receipts, invalid, 1, error.InvalidSeatCount);
    if (try reserve(&db, &receipts, original, 1) != id) return error.WrongReplay;
    if (receipts.stats(1).hits != 1) return error.MissingCacheHit;
    try expect_rejection(&db, &receipts, changed, 2, error.IdempotencyConflict);
    if (receipts.stats(2).hits != 2) return error.MissingCacheHit;

    if (try reserve(&db, &receipts, original, 1_000) != id) return error.WrongReplay;
    if (receipts.stats(1_000).expirations != 1) return error.MissingExpiry;

    // Another account can reuse the same request ID, forcing the only slot out.
    var other = original;
    other.account_id += 1;
    if (try reserve(&db, &receipts, other, 1_001) == id) return error.CrossAccountReplay;
    if (receipts.stats(1_001).evictions != 1) return error.MissingEviction;
    try expect_rejection(&db, &receipts, invalid, 1_001, error.InvalidSeatCount);
    if (try reserve(&db, &receipts, original, 1_002) != id) return error.WrongReplay;
    try expect_rejection(&db, &receipts, changed, 2_002, error.IdempotencyConflict);
    if (receipts.stats(2_002).misses != 5) return error.MissingCacheMiss;

    var rows = try db.query(verify, &.{
        .{ .value = .{ .int8 = original.account_id } },
        .{ .value = .{ .int8 = original.request_id } },
    });
    defer rows.deinit();
    const row = try rows.next() orelse return error.MissingCount;
    if (try row.get(i64, 0) != 1) return error.WrongReservationCount;
    if (try row.get(i64, 1) != id) return error.WrongReservation;
    if (try row.get(i32, 2) != original.seats) return error.WrongSeatCount;
    std.log.info("SQLite preserved one reservation through retries, expiry and eviction", .{});
}

fn expect_rejection(db: *sqlite.Db, receipts: *Receipts, request: Request, now_ms: u64, expected: Rejection) !void {
    if (reserve(db, receipts, request, now_ms)) |_| {
        return error.AcceptedInvalidReservation;
    } else |err| {
        if (err != expected) return err;
    }
}

// Authorize the account before every attempt. The client reuses its request ID.
fn reserve(db: *sqlite.Db, receipts: *Receipts, request: Request, now_ms: u64) !i64 {
    if (request.seats == 0) return error.InvalidSeatCount;
    const key = uz.memory_cache.Key{
        .integer = (@as(u64, request.account_id) << 32) | request.request_id,
    };
    const receipt = try receipts.get(key, now_ms) orelse load: {
        const saved = try insert_or_replay(db, request);
        try receipts.put(key, saved, .default, now_ms);
        break :load saved;
    };
    if (receipt.seats != request.seats) return error.IdempotencyConflict;
    return receipt.id;
}

fn insert_or_replay(db: *sqlite.Db, request: Request) !Receipt {
    const params = [_]sqlite.Param{
        .{ .value = .{ .int8 = request.account_id } },
        .{ .value = .{ .int8 = request.request_id } },
        .{ .value = .{ .int4 = request.seats } },
    };
    // Commit the unique insert before caching the winning row.
    try db.exec(insert, &params);
    var rows = try db.query(lookup, params[0..2]);
    defer rows.deinit();
    const row = try rows.next() orelse return error.MissingReservation;
    return .{ .id = try row.get(i64, 0), .seats = try row.get(i32, 1) };
}

//! Save an order and enqueue its receipt on one sealed, worker-local connection.
const std = @import("std");
const uz = @import("uWebZockets");
const demo = @import("jobs_common.zig");
const sql = uz.sql;
const jobs = uz.jobs;

const schema = [_]sql.migrate.Migration{
    sql.migrate.embedded(1, "orders",
        \\CREATE TABLE orders (id TEXT PRIMARY KEY);
        \\CREATE TABLE receipts (order_id TEXT PRIMARY KEY REFERENCES orders(id));
    ),
    jobs.sqlite.migration(2),
};
const begin = 0;
const insert_order = 1;
const commit = 2;
const rollback = 3;
const insert_receipt = 4;
const verify = 5;
const first_job_statement = 6;

const Shop = struct {
    app: *demo.App,
    db: *sql.sqlite.Db,
};

pub fn main(init: std.process.Init) !void {
    const capacity = first_job_statement + jobs.sqlite.statement_count;
    var statements: [capacity]sql.sqlite.Prepared = undefined;
    var lookaside: [64 * 1024]u8 align(8) = undefined;
    var db = try sql.sqlite.Db.init(.{}, &statements, &lookaside);
    defer db.deinit();
    var failure: sql.migrate_sqlite.Failure = .{};
    _ = try sql.migrate_sqlite.run(&db, &schema, &failure);
    try db.prepare(begin, "BEGIN IMMEDIATE");
    try db.prepare(insert_order, "INSERT INTO orders(id) VALUES(?1)");
    try db.prepare(commit, "COMMIT");
    try db.prepare(rollback, "ROLLBACK");
    // A redelivery after an interrupted acknowledgement must not issue a second receipt.
    try db.prepare(insert_receipt,
        \\INSERT INTO receipts(order_id) VALUES(?1) ON CONFLICT(order_id) DO NOTHING
    );
    try db.prepare(verify,
        \\SELECT count(*) FROM receipts r JOIN uwz_jobs j ON j.idempotency_key = r.order_id
        \\WHERE j.state = 'completed'
    );
    var store = try jobs.sqlite.Store.prepare(&db, first_job_statement);
    db.seal();

    var app = try demo.App.init(init.io);
    defer app.deinit();
    var shop = Shop{ .app = &app, .db = &db };
    const handlers = [_]jobs.Handler{.{ .kind = "receipt", .context = &shop, .run = receipt }};
    var queue = try jobs.Jobs.init(.{ .sqlite = &store }, .{ .owner = 1, .handlers = &handlers });
    try demo.run(&app, &queue, &shop, place_order);
    var rows = try db.query(verify, &.{});
    defer rows.deinit();
    const row = try rows.next() orelse return error.MissingReceipt;
    if (try row.get(i64, 0) != 1) return error.MissingReceipt;
    std.log.info("SQLite committed the order and completed its receipt job", .{});
}

fn place_order(context: *anyopaque, queue: *jobs.Jobs) demo.SubmitError!void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    const db = shop.db;
    const order_id = "order-7";
    db.exec(begin, &.{}) catch return error.Storage;
    errdefer db.exec(rollback, &.{}) catch |err| {
        std.log.err("Order rollback failed with {s}", .{@errorName(err)});
    };
    db.exec(insert_order, &.{.{ .value = .{ .text = order_id } }}) catch return error.Storage;
    // SQLite completes inline, so the operation and result can live on this stack.
    var operation: jobs.EnqueueOperation = .{};
    var inserted: jobs.Error!bool = error.NotReady;
    try queue.enqueue(&operation, .{ .sqlite = db }, .{
        .kind = "receipt",
        .payload = order_id,
        .idempotency_key = order_id,
    }, &inserted, on_insert);
    if (!try inserted) return error.DuplicateJob;
    db.exec(commit, &.{}) catch return error.Storage;
}

fn on_insert(context: *anyopaque, result: jobs.Error!bool) void {
    const inserted: *(jobs.Error!bool) = @ptrCast(@alignCast(context));
    inserted.* = result;
}

fn receipt(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
    const shop: *Shop = @ptrCast(@alignCast(context));
    const order = sql.Param{ .value = .{ .text = job.payload } };
    shop.db.exec(insert_receipt, &.{order}) catch return error.Failed;
    shop.app.request_shutdown();
    return .completed;
}

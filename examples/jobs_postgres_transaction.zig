//! Use an empty, dedicated PGDATABASE. The worker claims any eligible job in it.
const std = @import("std");
const uz = @import("uWebZockets");
const demo = @import("jobs_common.zig");
const configuration = @import("sql_config.zig");
const jobs = uz.jobs;
const sql = uz.sql;

const schema = [_]sql.migrate.Migration{
    sql.migrate.embedded(1, "orders",
        \\CREATE TABLE public.orders (
        \\    id text PRIMARY KEY,
        \\    quantity integer NOT NULL CHECK (quantity > 0)
        \\);
    ),
    jobs.postgres.migration(2),
};
const order_id = "order-7";
const trial_id = "order-6";
const Failure = sql.RuntimeError || demo.SubmitError || error{DuplicateAccepted};

const create_orders = sql.Statement{
    .name = "",
    .sql = "INSERT INTO public.orders(id, quantity) VALUES ($1, 1), ($2, 1)",
};
const read_order = sql.Statement{
    .name = "",
    .sql = "SELECT quantity FROM public.orders WHERE id = $1",
};
const update_order = sql.Statement{
    .name = "",
    .sql = "UPDATE public.orders SET quantity = $2 WHERE id = $1 RETURNING quantity",
};
const delete_draft = sql.Statement{
    .name = "",
    .sql = "DELETE FROM public.orders WHERE id = $1 RETURNING quantity",
};

/// One worker owns these borrowed requests and their parameters through shutdown.
const Shop = struct {
    app: *demo.App,
    db: *sql.Db,
    queue: *jobs.Jobs = undefined,
    tx: sql.Tx = undefined,
    query: sql.Query = undefined,
    params: [3]sql.Param = undefined,
    batch: [4]sql.BoundStatement = undefined,
    operation: jobs.EnqueueOperation = .{},
    id: []const u8 = trial_id,
    failure: ?Failure = null,
    committed: bool = false,
    received: bool = false,
};

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("PGDATABASE") == null) return error.ExampleDatabaseRequired;
    const config = try configuration.load(init);
    if (config.tls == null and !std.mem.eql(u8, config.host, "127.0.0.1")) {
        return error.LocalPostgresRequired;
    }

    var app = try demo.App.init(init.io);
    defer app.deinit();
    var database = try sql.Sql.init(init.gpa, config);
    app.provide(database.hooks()) catch |err| {
        database.db.deinit();
        return err;
    };
    var migrations = try sql.MigrationService.init(&database.db, &schema, .{});
    try app.provide(migrations.hooks());
    var store = jobs.postgres.Store{ .db = &database.db };
    var shop = Shop{ .app = &app, .db = &database.db };
    const handlers = [_]jobs.Handler{.{ .kind = "receipt", .context = &shop, .run = receipt }};
    var queue = try jobs.Jobs.init(.{ .postgres = &store }, .{
        .owner = 1,
        .handlers = &handlers,
        .migrations = &migrations,
    });
    try demo.run(&app, &queue, &shop, submit);
    if (shop.failure) |err| return err;
    if (!shop.committed or !shop.received) return error.MissingReceipt;
    std.log.info("PostgreSQL rolled back the duplicate and committed the order and receipt", .{});
}

fn submit(context: *anyopaque, queue: *jobs.Jobs) jobs.Error!void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    shop.queue = queue;
    begin(shop) catch |err| stop(shop, err);
}

fn begin(shop: *Shop) sql.RuntimeError!void {
    const lease = try shop.db.acquire();
    errdefer shop.db.discard(lease) catch |err| {
        std.log.err("Order lease discard failed with {s}", .{@errorName(err)});
    };
    shop.tx = try sql.Tx.init(shop.db, lease);
    shop.query = .{
        .statement = .{ .name = "", .sql = "" },
        .context = shop,
        .callback = on_begin,
    };
    try shop.tx.begin(&shop.query);
}

fn on_begin(context: *anyopaque, outcome: sql.QueryOutcome) void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    if (outcome == .failure) return rollback(shop, outcome.failure);
    shop.params = .{
        .{ .value = .{ .text = "draft" } },
        .{ .value = .{ .text = shop.id } },
        .{ .value = .{ .int4 = 2 } },
    };
    shop.batch = .{
        .{ .statement = create_orders, .params = shop.params[0..2] },
        .{ .statement = read_order, .params = shop.params[1..2] },
        .{ .statement = update_order, .params = shop.params[1..3] },
        .{ .statement = delete_draft, .params = shop.params[0..1] },
    };
    shop.query.batch = &shop.batch;
    shop.query.callback = on_orders;
    shop.tx.query(&shop.query) catch |err| rollback(shop, err);
}

fn on_orders(context: *anyopaque, outcome: sql.QueryOutcome) void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    if (outcome == .failure) return rollback(shop, outcome.failure);
    const results = outcome.success.results;
    if (results.len != shop.batch.len) return rollback(shop, error.InvalidRow);
    check_quantity(results[1], 1) catch |err| return rollback(shop, err);
    check_quantity(results[2], 2) catch |err| return rollback(shop, err);
    check_quantity(results[3], 1) catch |err| return rollback(shop, err);
    enqueue(shop, on_insert);
}

fn check_quantity(result: sql.ResultSet, expected: i32) Failure!void {
    var rows = result.rows;
    const row = try rows.next() orelse return error.InvalidRow;
    if (try row.get(i32, 0) != expected) return error.InvalidRow;
    if (try rows.next() != null) return error.TooManyRows;
}

fn enqueue(shop: *Shop, callback: jobs.EnqueueCallback) void {
    shop.queue.enqueue(&shop.operation, .{ .postgres = &shop.tx }, .{
        .kind = "receipt",
        .payload = shop.id,
        .idempotency_key = shop.id,
    }, shop, callback) catch |err| rollback(shop, err);
}

fn on_insert(context: *anyopaque, result: jobs.Error!bool) void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    const inserted = result catch |err| return rollback(shop, err);
    if (!inserted) return rollback(shop, error.DuplicateJob);
    // Force a real key conflict while both the trial order and its job are provisional.
    if (std.mem.eql(u8, shop.id, trial_id)) return enqueue(shop, on_duplicate);
    shop.query.callback = on_commit;
    shop.tx.commit(&shop.query) catch |err| rollback(shop, err);
}

fn on_duplicate(context: *anyopaque, result: jobs.Error!bool) void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    const inserted = result catch |err| return rollback(shop, err);
    rollback(shop, if (inserted) error.DuplicateAccepted else null);
}

fn rollback(shop: *Shop, failure: ?Failure) void {
    shop.failure = failure;
    if (shop.tx.state == .closed) return shop.app.request_shutdown();
    shop.query.callback = on_rollback;
    shop.query.deadline_ms = 0;
    shop.tx.rollback(&shop.query) catch |err| {
        shop.tx.discard() catch |discard_err| return stop(shop, discard_err);
        stop(shop, err);
    };
}

fn on_rollback(context: *anyopaque, outcome: sql.QueryOutcome) void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    if (outcome == .failure) return stop(shop, outcome.failure);
    if (!std.mem.eql(u8, outcome.success.command_tag, "ROLLBACK")) {
        return stop(shop, error.InvalidTransaction);
    }
    if (shop.failure != null) return shop.app.request_shutdown();
    shop.id = order_id;
    begin(shop) catch |err| stop(shop, err);
}

fn on_commit(context: *anyopaque, outcome: sql.QueryOutcome) void {
    const shop: *Shop = @ptrCast(@alignCast(context));
    if (outcome == .failure) return stop(shop, outcome.failure);
    if (!std.mem.eql(u8, outcome.success.command_tag, "COMMIT")) {
        return stop(shop, error.InvalidTransaction);
    }
    shop.committed = true;
    if (shop.received) shop.app.request_shutdown();
}

fn receipt(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
    const shop: *Shop = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, job.payload, order_id)) return .dead;
    // Another pool connection can claim the job before the COMMIT reply arrives.
    shop.received = true;
    if (shop.committed) shop.app.request_shutdown();
    return .completed;
}

fn stop(shop: *Shop, err: Failure) void {
    shop.failure = err;
    shop.app.request_shutdown();
}

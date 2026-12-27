//! Use a dedicated PGDATABASE. This worker claims any eligible jobs in its database.
const std = @import("std");
const uz = @import("uWebZockets");
const demo = @import("jobs_common.zig");
const configuration = @import("sql_config.zig");
const jobs = uz.jobs;
const sql = uz.sql;

const Catalog = struct {
    app: *demo.App,
    operation: jobs.EnqueueOperation = .{},
    failure: ?jobs.Error = null,
    inserted: bool = false,
    revision: u32 = 0,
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
    const schema = [_]sql.migrate.Migration{jobs.postgres.migration(1)};
    var migrations = try sql.MigrationService.init(&database.db, &schema, .{});
    try app.provide(migrations.hooks());
    var store = jobs.postgres.Store{ .db = &database.db };
    var catalog = Catalog{ .app = &app };
    const handlers = [_]jobs.Handler{.{
        .kind = "catalog_revision",
        .context = &catalog,
        .run = update,
    }};
    var queue = try jobs.Jobs.init(.{ .postgres = &store }, .{
        .owner = 1,
        .handlers = &handlers,
        .migrations = &migrations,
    });
    try demo.run(&app, &queue, &catalog, submit);
    if (catalog.failure) |err| return err;
    if (!catalog.inserted or catalog.revision != 42) return error.CatalogUpdateFailed;
    std.log.info("PostgreSQL job applied catalog revision {d}", .{catalog.revision});
}

fn submit(context: *anyopaque, queue: *jobs.Jobs) jobs.Error!void {
    const catalog: *Catalog = @ptrCast(@alignCast(context));
    try queue.enqueue_detached(&catalog.operation, .{
        .kind = "catalog_revision",
        .payload = "42",
    }, catalog, on_insert);
}

fn on_insert(context: *anyopaque, result: jobs.Error!bool) void {
    const catalog: *Catalog = @ptrCast(@alignCast(context));
    catalog.inserted = result catch |err| {
        catalog.failure = err;
        catalog.app.request_shutdown();
        return;
    };
    if (!catalog.inserted) catalog.app.request_shutdown();
}

fn update(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
    const catalog: *Catalog = @ptrCast(@alignCast(context));
    const revision = std.fmt.parseInt(u32, job.payload, 10) catch return .dead;
    // Replaying an older revision cannot undo a more recent update.
    catalog.revision = @max(catalog.revision, revision);
    catalog.app.request_shutdown();
    return .completed;
}

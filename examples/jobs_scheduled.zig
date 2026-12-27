//! Refresh twice using database time, with no extra scheduling thread.
const std = @import("std");
const uz = @import("uWebZockets");
const demo = @import("jobs_common.zig");
const jobs = uz.jobs;
const sql = uz.sql;

const schedules = [_]jobs.Schedule{.{
    .name = "refresh_summary",
    .job = .{ .kind = "refresh" },
    .first_run_at_ms = 0,
    .interval_ms = 250,
    .overlap = .skip,
    .missed = .coalesce,
}};

const Summary = struct {
    app: *demo.App,
    last_id: i64 = 0,
    refreshes: u32 = 0,
};

pub fn main(init: std.process.Init) !void {
    var statements: [jobs.sqlite.statement_count]sql.sqlite.Prepared = undefined;
    var lookaside: [64 * 1024]u8 align(8) = undefined;
    var db = try sql.sqlite.Db.init(.{}, &statements, &lookaside);
    defer db.deinit();
    var failure: sql.migrate_sqlite.Failure = .{};
    _ = try sql.migrate_sqlite.run(&db, &.{jobs.sqlite.migration(1)}, &failure);
    var store = try jobs.sqlite.Store.prepare(&db, 0);
    db.seal();

    var app = try demo.App.init(init.io);
    defer app.deinit();
    var summary = Summary{ .app = &app };
    const handlers = [_]jobs.Handler{.{ .kind = "refresh", .context = &summary, .run = refresh }};
    var queue = try jobs.Jobs.init(.{ .sqlite = &store }, .{
        .owner = 1,
        .handlers = &handlers,
        .schedules = &schedules,
        .poll_ms = 25,
    });
    try demo.run(&app, &queue, &summary, null);
    if (summary.refreshes != 2) return error.MissingRefresh;
    std.log.info("Completed two scheduled refreshes", .{});
}

fn refresh(context: *anyopaque, job: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
    const summary: *Summary = @ptrCast(@alignCast(context));
    if (job.id <= summary.last_id) return .completed;
    summary.last_id = job.id;
    summary.refreshes += 1;
    if (summary.refreshes == 2) summary.app.request_shutdown();
    return .completed;
}

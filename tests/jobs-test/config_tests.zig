const std = @import("std");
const support = @import("test_support");
const jobs = support.public_api.jobs;
const Control = support.jobs_control.Control;
const testing = std.testing;

fn start(_: *anyopaque, _: *const jobs.JobContext) jobs.HandlerError!jobs.Result {
    return .completed;
}

const daily = jobs.Schedule{
    .name = "daily",
    .job = .{ .kind = "report" },
    .first_run_at_ms = 20,
    .interval_ms = 100,
    .missed = .catch_up,
    .overlap = .skip,
};

test "jobs: invalid worker limits and ambiguous dispatch fail at registration" {
    var context: u32 = 0;
    const handler = jobs.Handler{ .kind = "report", .context = &context, .run = start };
    var cfg = jobs.Config{ .owner = 1, .handlers = &.{handler} };
    try cfg.validate();
    try testing.expect(cfg.lookup("report") != null);
    try testing.expectEqual(null, cfg.lookup("other"));
    cfg.owner = 0;
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.owner = 1;
    cfg.concurrency = jobs.max_concurrency + 1;
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.concurrency = 0;
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.concurrency = jobs.max_concurrency;
    cfg.handlers = &.{};
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.handlers = &.{ handler, handler };
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.handlers = &@as([jobs.max_handlers + 1]jobs.Handler, @splat(handler));
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.handlers = &.{handler};
    cfg.schedules = &.{ daily, daily };
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    var invalid = daily;
    invalid.job.kind = "no-handler";
    cfg.schedules = &.{invalid};
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.schedules = &.{daily};
    try cfg.validate();
    cfg.heartbeat_ms = cfg.lease_ms;
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.heartbeat_ms = 0;
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
    cfg.heartbeat_ms = 20;
    cfg.lease_ms = 50;
    try cfg.validate();
    cfg.poll_ms = 0;
    try testing.expectError(error.InvalidConfiguration, cfg.validate());
}

test "jobs: maintenance rotates across recovery samples and multiple intervals without unbounded replay" {
    var context: u8 = 0;
    var second = daily;
    second.name = "second";
    const cfg = jobs.Config{
        .owner = 1,
        .handlers = &.{.{ .kind = "report", .context = &context, .run = start }},
        .schedules = &.{ daily, second },
        .poll_ms = 100,
        .recovery_ms = 100,
        .sample_ms = 100,
    };
    try cfg.validate();
    var control: Control = .{};
    try testing.expectEqual(jobs.max_concurrency, control.take(&cfg, 0, true).?.recover);
    try testing.expectEqual(.stats, control.take(&cfg, 1, true).?);
    try testing.expectEqualStrings("daily", control.take(&cfg, 2, true).?.cursor);
    try control.on_cursor(&cfg, .{ .next_ms = null, .now_ms = 12_000 });
    const overdue = control.take(&cfg, 3, true).?.schedule;
    try testing.expectEqual(20, overdue.tick_ms.?);
    try testing.expectEqual(120, overdue.next_ms);
    try testing.expectEqualStrings("second", control.take(&cfg, 4, true).?.cursor);
    try control.on_cursor(&cfg, .{ .next_ms = 12_001, .now_ms = 12_000 });
    try testing.expectEqual(null, control.take(&cfg, 5, true));
    try testing.expect(control.take(&cfg, 100, false).? == .recover);
    try testing.expectEqualStrings("daily", control.take(&cfg, 102, false).?.cursor);
    try testing.expectEqualStrings("second", control.take(&cfg, 104, false).?.cursor);
    try testing.expectEqual(null, control.take(&cfg, 105, false));
}

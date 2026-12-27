const std = @import("std");
const jobs = @import("test_support").public_api.jobs;
const expect_equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;

const interval = jobs.Schedule{
    .name = "daily",
    .job = .{ .kind = "report" },
    .first_run_at_ms = 100,
    .interval_ms = 20,
    .overlap = .queue,
    .missed = .catch_up,
};

test "jobs: restart advances from durable interval cursor one occurrence at a time" {
    const before = jobs.Cursor{ .next_ms = null, .now_ms = 99 };
    try expect_equal(null, try jobs.due(interval, before));
    const first = (try jobs.due(interval, .{ .next_ms = null, .now_ms = 100 })).?;
    try expect_equal(null, first.expected_next_ms);
    try expect_equal(100, first.tick_ms.?);
    try expect_equal(120, first.next_ms);
    try first.validate();

    const restart = jobs.Cursor{ .next_ms = first.next_ms, .now_ms = 171 };
    const late = (try jobs.due(interval, restart)).?;
    try expect_equal(120, late.expected_next_ms.?);
    try expect_equal(120, late.tick_ms.?);
    try expect_equal(140, late.next_ms);
    try late.validate();
    var schedule = interval;
    schedule.missed = .coalesce;
    schedule.overlap = .replace;
    const latest = (try jobs.due(schedule, restart)).?;
    try expect_equal(160, latest.tick_ms.?);
    try expect_equal(180, latest.next_ms);
    try expect_equal(.replace, latest.schedule.overlap);
    try latest.validate();
    schedule.missed = .skip;
    const skip = (try jobs.due(schedule, restart)).?;
    try expect_equal(null, skip.tick_ms);
    try expect_equal(180, skip.next_ms);
    try skip.validate();
    const on_time = (try jobs.due(schedule, .{ .next_ms = 180, .now_ms = 199 })).?;
    try expect_equal(180, on_time.tick_ms.?);
    try expect_equal(null, try jobs.due(schedule, .{ .next_ms = 200, .now_ms = 179 }));
}

test "jobs: malformed and exhausted interval cursors fail without wrapping" {
    try expect_error(error.InvalidRow, jobs.due(interval, .{ .next_ms = -1, .now_ms = 0 }));
    try expect_error(error.InvalidRow, jobs.due(interval, .{ .next_ms = null, .now_ms = -1 }));
    const last = std.math.maxInt(i64);
    try expect_error(error.InvalidConfiguration, jobs.due(interval, .{ .next_ms = last, .now_ms = last }));
    var schedule = interval;
    schedule.missed = .skip;
    try expect_error(error.InvalidConfiguration, jobs.due(schedule, .{ .next_ms = 0, .now_ms = last }));
    schedule.interval_ms = 0;
    try expect_error(error.InvalidConfiguration, jobs.due(schedule, .{ .next_ms = null, .now_ms = 0 }));
}

test "jobs: bounded exponential retry turns the final failure into a dead letter" {
    const policy = jobs.RetryPolicy{ .initial_ms = 50, .max_ms = 201 };
    var lease = jobs.Lease{ .id = 7, .owner = 9, .attempt = 1 };
    for ([_]u32{ 50, 100, 200, 201, 201 }, 1..) |expected, attempt| {
        lease.attempt = @intCast(attempt);
        const result = try policy.failure(lease, 6, .handler);
        try expect_equal(expected, result.delay_ms);
        try expect_equal(.handler, result.reason);
        try expect_equal(.retry, result.disposition);
    }
    lease.attempt = 6;
    const dead = try policy.failure(lease, 6, .timeout);
    try expect_equal(.dead, dead.disposition);
    try expect_equal(.timeout, dead.reason);
    try expect_equal(0, dead.delay_ms);

    const maximum = jobs.RetryPolicy{ .initial_ms = 1, .max_ms = std.math.maxInt(u32) };
    lease.attempt = 254;
    try expect_equal(std.math.maxInt(u32), (try maximum.failure(lease, 255, .handler)).delay_ms);
    lease.attempt = 0;
    try expect_error(error.InvalidConfiguration, maximum.failure(lease, 255, .handler));
    lease.attempt = 2;
    try expect_error(error.InvalidConfiguration, maximum.failure(lease, 1, .handler));
    try expect_error(error.InvalidConfiguration, maximum.failure(lease, 2, .none));
    const backwards = jobs.RetryPolicy{ .initial_ms = 51, .max_ms = 50 };
    try expect_error(error.InvalidConfiguration, backwards.validate());
    const zero = jobs.RetryPolicy{ .initial_ms = 0, .max_ms = 5 };
    try expect_error(error.InvalidConfiguration, zero.validate());
}

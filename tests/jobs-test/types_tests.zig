const std = @import("std");
const jobs = @import("test_support").public_api.jobs;
const expectError = std.testing.expectError;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "jobs: enqueue bounds are in bytes and payloads are binary" {
    const valid = jobs.Enqueue{
        .kind = &@as([jobs.max_kind_bytes]u8, @splat('a')),
        .payload = &@as([jobs.max_payload_bytes]u8, @splat(0)),
        .idempotency_key = &@as([jobs.max_key_bytes]u8, @splat('k')),
    };
    try valid.validate();
    var job = valid;
    job.kind = "";
    try expectError(error.InvalidKind, job.validate());
    job.kind = &@as([jobs.max_kind_bytes + 1]u8, @splat('a'));
    try expectError(error.InvalidKind, job.validate());
    job.kind = "a\x00b";
    try expectError(error.InvalidKind, job.validate());
    job.kind = "\xff";
    try expectError(error.InvalidKind, job.validate());
    job.kind = "ok";
    job.payload = &@as([jobs.max_payload_bytes + 1]u8, @splat('p'));
    try expectError(error.PayloadTooLarge, job.validate());
    job.payload = "";
    job.idempotency_key = &@as([jobs.max_key_bytes + 1]u8, @splat('k'));
    try expectError(error.InvalidKey, job.validate());
    job.idempotency_key = "";
    try expectError(error.InvalidKey, job.validate());
    job.idempotency_key = "\xff";
    try expectError(error.InvalidKey, job.validate());
    job.idempotency_key = null;
    job.run_at_ms = -1;
    try expectError(error.InvalidConfiguration, job.validate());
    job.run_at_ms = 0;
    job.max_attempts = 0;
    try expectError(error.InvalidConfiguration, job.validate());
}

test "jobs: leased job owns row bytes and rejects invalid storage before narrowing" {
    var bytes = [_]u8{ 'x', 'y', 'z' };
    var result: jobs.Job = undefined;
    var row = jobs.Fields{
        .id = 42,
        .owner = 7,
        .attempt = 2,
        .max_attempts = 3,
        .kind = &bytes,
        .payload = &bytes,
        .idempotency_key = &bytes,
    };
    try result.copy(row);
    bytes[0] = 'w';
    try expectEqualStrings("xyz", result.kind());
    try expectEqualStrings("xyz", result.payload());
    try expectEqualStrings("xyz", result.idempotency_key().?);
    try expectEqual(@as(u8, 2), result.lease.attempt);
    row.idempotency_key = null;
    try result.copy(row);
    try expectEqual(null, result.idempotency_key());
    row.attempt = 4;
    try expectError(error.InvalidRow, result.copy(row));
    row.max_attempts = 256;
    try expectError(error.InvalidRow, result.copy(row));
    row.max_attempts = 10;
    row.owner = 0;
    try expectError(error.InvalidRow, result.copy(row));
    row.owner = 1;
    row.payload = &@as([jobs.max_payload_bytes + 1]u8, @splat('p'));
    try expectError(error.InvalidRow, result.copy(row));
}

test "jobs: invalid lease and unbounded batch operations fail before submission" {
    var dest: jobs.Job = undefined;
    const bad_claim = jobs.Action{ .claim = .{ .owner = 0, .lease_ms = 20, .dest = &dest } };
    try expectError(error.InvalidConfiguration, bad_claim.validate());
    const bad_renew = jobs.Action{ .renew = .{ .lease = .{ .id = 0, .owner = 1, .attempt = 3 }, .lease_ms = 20 } };
    try expectError(error.InvalidConfiguration, bad_renew.validate());
    const bad_recovery = jobs.Action{ .recover = jobs.max_concurrency + 1 };
    try expectError(error.InvalidConfiguration, bad_recovery.validate());
    const bad_settle = jobs.Action{ .finish = .{
        .lease = .{ .id = 3, .owner = 1, .attempt = 1 },
        .disposition = .completed,
        .reason = .handler,
    } };
    try expectError(error.InvalidConfiguration, bad_settle.validate());
}

test "jobs: an interval must own a unique tick and cannot reuse a fixed enqueue key" {
    var schedule = jobs.Schedule{
        .name = "rollup",
        .job = .{ .kind = "rollup" },
        .first_run_at_ms = 20,
        .interval_ms = 0,
        .overlap = .queue,
        .missed = .catch_up,
    };
    try expectError(error.InvalidConfiguration, schedule.validate());
    schedule.interval_ms = 10;
    try schedule.validate();
    schedule.job.idempotency_key = "same-for-all";
    try expectError(error.InvalidConfiguration, schedule.validate());
    schedule.job.idempotency_key = null;
    var tick = jobs.Tick{ .schedule = schedule, .expected_next_ms = null, .tick_ms = 20, .next_ms = 20 };
    try expectError(error.InvalidConfiguration, tick.validate());
    tick.next_ms = 30;
    try tick.validate();
    tick.expected_next_ms = 30;
    try expectError(error.InvalidConfiguration, tick.validate());
}

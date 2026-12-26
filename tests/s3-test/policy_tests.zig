const std = @import("std");
const support = @import("test_support");
const s3 = support.public_api.s3;
const policy = support.s3_policy;
const testing = std.testing;

test "s3: policy maps HTTP and XML errors to stable categories" {
    try testing.expectEqual(error.RequestTimeTooSkewed, policy.service_failure(403, "RequestTimeTooSkewed"));
    try testing.expectEqual(error.AccessDenied, policy.service_failure(403, "unexpected"));
    try testing.expectEqual(error.NotFound, policy.service_failure(404, ""));
    try testing.expectEqual(error.NoSuchKey, policy.service_failure(404, "NoSuchKey"));
    try testing.expectEqual(error.NoSuchUpload, policy.service_failure(404, "NoSuchUpload"));
    try testing.expectEqual(error.Conflict, policy.service_failure(409, "BucketAlreadyExists"));
    try testing.expectEqual(error.Throttled, policy.service_failure(429, ""));
    try testing.expectEqual(error.SlowDown, policy.service_failure(503, "SlowDown"));
    try testing.expectEqual(error.ServiceUnavailable, policy.service_failure(500, ""));
    try testing.expectEqual(error.InternalError, policy.service_failure(200, "InternalError"));
    try testing.expectEqual(error.InvalidPart, policy.service_failure(200, "InvalidPart"));
    try testing.expectEqual(error.RegionMismatch, policy.service_failure(400, "AuthorizationHeaderMalformed"));
    try testing.expectEqual(error.Redirect, policy.service_failure(307, "SlowDown"));
    try testing.expectEqual(error.Redirect, policy.service_failure(301, "PermanentRedirect"));
    try testing.expectEqual(error.InvalidResponse, policy.service_failure(206, ""));
}

test "s3: policy admits only replay-safe attempts before delivering data" {
    for ([_]s3.Operation{ .head_object, .get_object, .list_objects_v2, .upload_part }) |operation| {
        for ([_]s3.Failure{ error.Throttled, error.SlowDown, error.ServiceUnavailable, error.Closed, error.Timeout }) |failure| {
            try testing.expect(policy.may_retry(operation, failure, false));
            try testing.expect(!policy.may_retry(operation, failure, true));
        }
        for ([_]s3.Failure{ error.TlsFailed, error.Redirect, error.RequestTimeTooSkewed, error.SinkFailed, error.InvalidResponse, error.NoSuchKey }) |failure| {
            try testing.expect(!policy.may_retry(operation, failure, false));
        }
    }
    for ([_]s3.Operation{ .create_multipart_upload, .complete_multipart_upload, .abort_multipart_upload, .copy_object, .put_object, .delete_object }) |operation| {
        try testing.expect(!policy.may_retry(operation, error.SlowDown, false));
    }
}

test "s3: policy caps jitter and never retries before Retry-After or past deadline" {
    const retry: s3.RetryPolicy = .{ .max_attempts = 5, .initial_delay_ms = 10, .max_delay_ms = 24 };
    try testing.expectEqual(@as(?u32, 5), policy.retry_delay_ms(retry, 1, null, 0, 100));
    try testing.expectEqual(@as(?u32, 10), policy.retry_delay_ms(retry, 1, null, 5, 100));
    try testing.expectEqual(@as(?u32, 10), policy.retry_delay_ms(retry, 2, null, 0, 100));
    try testing.expectEqual(@as(?u32, 12), policy.retry_delay_ms(retry, 3, null, 0, 100));
    try testing.expectEqual(@as(?u32, 12), policy.retry_delay_ms(retry, 4, null, 0, 100));
    try testing.expectEqual(@as(?u32, 80), policy.retry_delay_ms(retry, 1, 80, 0, 100));
    try testing.expectEqual(null, policy.retry_delay_ms(retry, 1, 80, 0, 80));
    try testing.expectEqual(null, policy.retry_delay_ms(retry, 1, std.math.maxInt(u64), 0, 100));
    try testing.expectEqual(null, policy.retry_delay_ms(retry, 5, 0, 0, 100));
    try testing.expectEqual(null, policy.retry_delay_ms(retry, 0, 0, 0, 100));
    try testing.expectEqual(null, policy.retry_delay_ms(.{ .max_attempts = 1 }, 1, null, 0, 100));
    try testing.expect(!policy.valid_retry(.{ .max_attempts = 0 }));
    try testing.expect(!policy.valid_retry(.{ .max_attempts = 9 }));
    try testing.expect(!policy.valid_retry(.{ .initial_delay_ms = 0 }));
    try testing.expect(!policy.valid_retry(.{ .initial_delay_ms = 11, .max_delay_ms = 10 }));
    try testing.expect(!policy.valid_retry(.{ .deadline_ms = 0 }));
}

test "s3: policy rejects unsafe or credential-bearing request identifiers" {
    const credentials: s3.Credentials = .{ .access_key_id = "access-id", .secret_access_key = "private-key", .session_token = "session-value" };
    try testing.expectEqualStrings("9D730D5F012ABC", policy.safe_id("9D730D5F012ABC", credentials));
    for ([_][]const u8{ "access-id", "xprivate-key", "session-value", "leak\r\n", "has space", &@as([129]u8, @splat(97)) }) |unsafe| {
        try testing.expectEqualStrings("", policy.safe_id(unsafe, credentials));
    }
}

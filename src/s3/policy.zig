const std = @import("std");
const Credentials = @import("credentials.zig").Credentials;

/// One request is one operation, including any bounded retry attempts.
pub const Operation = enum {
    head_object,
    get_object,
    put_object,
    delete_object,
    copy_object,
    list_objects_v2,
    create_multipart_upload,
    upload_part,
    complete_multipart_upload,
    abort_multipart_upload,
};

/// Stable completion reasons. Peer messages and transport diagnostics stay private.
pub const Failure = error{
    AccessDenied,
    InvalidAccessKeyId,
    SignatureDoesNotMatch,
    ExpiredToken,
    InvalidToken,
    RequestTimeTooSkewed,
    RegionMismatch,
    Redirect,
    NotFound,
    NoSuchKey,
    NoSuchBucket,
    NoSuchUpload,
    Conflict,
    InvalidPart,
    InvalidPartOrder,
    InvalidRequest,
    EntityTooSmall,
    EntityTooLarge,
    PreconditionFailed,
    Throttled,
    SlowDown,
    InternalError,
    ServiceUnavailable,
    InvalidResponse,
    BufferTooSmall,
    SourceFailed,
    SinkFailed,
    ConnectFailed,
    TlsFailed,
    Closed,
    Timeout,
    DeadlineExceeded,
    Canceled,
    SigningFailed,
};

const ServiceCode = struct { name: []const u8, reason: Failure };
const codes = [_]ServiceCode{
    .{ .name = "AccessDenied", .reason = error.AccessDenied },
    .{ .name = "InvalidAccessKeyId", .reason = error.InvalidAccessKeyId },
    .{ .name = "SignatureDoesNotMatch", .reason = error.SignatureDoesNotMatch },
    .{ .name = "ExpiredToken", .reason = error.ExpiredToken },
    .{ .name = "InvalidToken", .reason = error.InvalidToken },
    .{ .name = "RequestTimeTooSkewed", .reason = error.RequestTimeTooSkewed },
    .{ .name = "AuthorizationHeaderMalformed", .reason = error.RegionMismatch },
    .{ .name = "IncorrectEndpoint", .reason = error.RegionMismatch },
    .{ .name = "PermanentRedirect", .reason = error.Redirect },
    .{ .name = "TemporaryRedirect", .reason = error.Redirect },
    .{ .name = "NoSuchKey", .reason = error.NoSuchKey },
    .{ .name = "NoSuchBucket", .reason = error.NoSuchBucket },
    .{ .name = "NoSuchUpload", .reason = error.NoSuchUpload },
    .{ .name = "InvalidPart", .reason = error.InvalidPart },
    .{ .name = "InvalidPartOrder", .reason = error.InvalidPartOrder },
    .{ .name = "InvalidRequest", .reason = error.InvalidRequest },
    .{ .name = "EntityTooSmall", .reason = error.EntityTooSmall },
    .{ .name = "EntityTooLarge", .reason = error.EntityTooLarge },
    .{ .name = "PreconditionFailed", .reason = error.PreconditionFailed },
    .{ .name = "SlowDown", .reason = error.SlowDown },
    .{ .name = "InternalError", .reason = error.InternalError },
    .{ .name = "RequestTimeout", .reason = error.Timeout },
    .{ .name = "ServiceUnavailable", .reason = error.ServiceUnavailable },
};

/// An error document can arrive with HTTP 200 on copy and completion.
pub fn service_failure(status: u16, code: []const u8) Failure {
    if (status >= 300 and status < 400) return error.Redirect;
    for (codes) |entry| {
        if (std.mem.eql(u8, code, entry.name)) return entry.reason;
    }
    return switch (status) {
        400 => error.InvalidRequest,
        401, 403 => error.AccessDenied,
        404 => error.NotFound,
        408 => error.Timeout,
        409 => error.Conflict,
        412 => error.PreconditionFailed,
        413 => error.EntityTooLarge,
        429 => error.Throttled,
        500, 502, 503, 504 => error.ServiceUnavailable,
        else => error.InvalidResponse,
    };
}

/// Only validated correlation IDs may outlive the response. A peer can echo
/// a credential in an otherwise valid header or XML element.
pub fn safe_id(value: []const u8, credentials: Credentials) []const u8 {
    if (value.len == 0 or value.len > 128) return "";
    for (value) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return "";
    }
    if (std.mem.find(u8, value, credentials.access_key_id) != null) return "";
    if (std.mem.find(u8, value, credentials.secret_access_key) != null) return "";
    if (credentials.session_token) |token| {
        if (std.mem.find(u8, value, token) != null) return "";
    }
    return value;
}

/// The deadline spans signing, attempts, and waits. max_attempts includes the first send.
pub const RetryPolicy = struct {
    max_attempts: u8 = 3,
    initial_delay_ms: u32 = 100,
    max_delay_ms: u32 = 2000,
    deadline_ms: u32 = 30_000,
};

pub fn valid_retry(policy: RetryPolicy) bool {
    return policy.max_attempts >= 1 and policy.max_attempts <= 8 and policy.deadline_ms != 0 and
        policy.initial_delay_ms >= 1 and policy.initial_delay_ms <= policy.max_delay_ms;
}

pub fn may_retry(operation: Operation, reason: Failure, consumed: bool) bool {
    if (consumed) return false;
    switch (operation) {
        // The same upload ID and part number replace that part. Whole-object
        // writes and deletes can create additional versions or delete markers.
        .get_object, .head_object, .list_objects_v2, .upload_part => {},
        else => return false,
    }
    return switch (reason) {
        error.ConnectFailed, error.Closed, error.Timeout, error.Throttled, error.SlowDown, error.InternalError, error.ServiceUnavailable => true,
        else => false,
    };
}

/// Equal jitter over the upper half of a capped exponential window. A larger
/// server delay wins, but never extend the absolute deadline to fit a retry.
pub fn retry_delay_ms(policy: RetryPolicy, attempts: u8, server_ms: ?u64, entropy: u32, remaining_ms: u32) ?u32 {
    if (!valid_retry(policy) or attempts == 0 or attempts >= policy.max_attempts) return null;
    const shift: u5 = @intCast(attempts - 1);
    const window = @min(policy.initial_delay_ms <<| shift, policy.max_delay_ms);
    const floor = @max(1, window / 2);
    const jitter = entropy % (window - floor + 1);
    const delay = @max(server_ms orelse 0, floor + jitter);
    if (delay >= remaining_ms) return null;
    return @intCast(delay);
}

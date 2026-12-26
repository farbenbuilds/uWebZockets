//! Optional worker-local access to S3-compatible object storage.

pub const Credentials = @import("credentials.zig").Credentials;
pub const signing = @import("signing.zig");
pub const xml = @import("xml.zig");

pub const Endpoint = @import("endpoint.zig").Endpoint;
pub const validate_endpoint = @import("endpoint.zig").validate_endpoint;
pub const Operation = @import("policy.zig").Operation;
pub const Failure = @import("policy.zig").Failure;
pub const RetryPolicy = @import("policy.zig").RetryPolicy;

/// All slices must remain immutable through worker shutdown.
pub const Config = struct {
    endpoint: Endpoint,
    ca_path: [:0]const u8,
    region: []const u8,
    credentials: Credentials,
    allowlist: []const Endpoint = &.{},
    retry: RetryPolicy = .{},
};

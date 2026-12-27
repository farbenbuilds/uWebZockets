const std = @import("std");
const tls = @import("../crypto/tls_client.zig");
const destinations = @import("endpoint.zig");
const policy = @import("policy.zig");
const signing = @import("signing.zig");

pub const max_upload_bytes: u64 = 5 * 1024 * 1024 * 1024;

/// All slices must remain immutable through worker shutdown. Each connection
/// verifies the DNS authority against the explicitly supplied CA bundle.
pub const Config = struct {
    endpoint: destinations.Endpoint,
    ca_path: [:0]const u8,
    region: []const u8,
    credentials: signing.Credentials,
    allowlist: []const destinations.Endpoint = &.{},
    retry: policy.RetryPolicy = .{},
    connect_timeout_ms: u32 = 5000,
    request_timeout_ms: u32 = 15_000,
    max_part_bytes: u64 = 64 * 1024 * 1024,
};

pub const Error = destinations.Error || signing.Error || error{InvalidConfiguration};

/// Validate all policy before opening a socket. Loading trust roots belongs to startup.
pub fn validate_config(config: Config) Error!void {
    try destinations.validate_endpoint(config.endpoint, config.allowlist);
    try signing.validate_credentials(config.credentials);
    try signing.validate_region(config.region);
    if (config.ca_path.len == 0 or config.ca_path.len > tls.max_ca_path_bytes) return error.InvalidConfiguration;
    if (std.mem.findScalar(u8, config.ca_path, 0) != null) return error.InvalidConfiguration;
    if (config.max_part_bytes == 0 or config.max_part_bytes > max_upload_bytes) return error.InvalidConfiguration;
    if (config.connect_timeout_ms == 0 or config.request_timeout_ms == 0) return error.InvalidConfiguration;
    if (!policy.valid_retry(config.retry)) return error.InvalidConfiguration;
}

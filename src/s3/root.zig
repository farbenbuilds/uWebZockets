//! Optional worker-local access to S3-compatible object storage.

pub const Credentials = @import("credentials.zig").Credentials;

/// Numeric TCP destination paired with the DNS name used for TLS and signing.
pub const Endpoint = struct {
    peer: []const u8,
    authority: []const u8,
    port: u16 = 443,
};

/// All slices must remain immutable through worker shutdown.
pub const Config = struct {
    endpoint: Endpoint,
    ca_path: [:0]const u8,
    region: []const u8,
    credentials: Credentials,
    allowlist: []const Endpoint = &.{},
};

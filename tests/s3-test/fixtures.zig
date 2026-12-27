const s3 = @import("test_support").public_api.s3;

/// Inert endpoint used by the pure request, response and retry tests.
pub const endpoint: s3.Endpoint = .{ .peer = "127.0.0.1", .authority = "localhost", .port = 9000 };
pub const config: s3.Config = .{
    .endpoint = endpoint,
    .allowlist = &.{endpoint},
    .region = "us-east-1",
    .credentials = .{
        .access_key_id = "synthetic-access",
        .secret_access_key = "synthetic-private",
        .session_token = "synthetic-session",
    },
    .ca_path = "test-trust.pem",
};
pub const object: s3.Object = .{ .bucket = "documents", .key = "a b//c?x+#%" };
pub const upload: s3.Upload = .{ .object = object, .id = "a/b+=12" };
pub const escaped = "/documents/a%20b//c%3Fx%2B%23%25";
pub const instant = 1_709_251_199;

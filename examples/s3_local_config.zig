//! Local examples use a single trusted MinIO deployment and one configured object.
const std = @import("std");
const s3 = @import("uWebZockets").s3;

/// Keep the explicit loopback pin at a stable address.
pub const Local = struct {
    endpoints: [1]s3.Endpoint,
    config: s3.Config,
    object: s3.Object,
};

pub fn load(local: *Local, init: std.process.Init) !void {
    const env = init.environ_map;
    const port = try std.fmt.parseUnsigned(u16, env.get("UWZ_MINIO_PORT") orelse "9000", 10);
    const ca = env.get("UWZ_MINIO_CA") orelse return error.CaPathRequired;
    local.endpoints = .{.{ .peer = "127.0.0.1", .authority = "localhost", .port = port }};
    local.config = .{
        .endpoint = local.endpoints[0],
        .allowlist = &local.endpoints,
        .ca_path = try init.arena.allocator().dupeSentinel(u8, ca, 0),
        .region = env.get("UWZ_MINIO_REGION") orelse "us-east-1",
        .credentials = .{
            .access_key_id = env.get("UWZ_MINIO_ACCESS_KEY") orelse return error.AccessKeyRequired,
            .secret_access_key = env.get("UWZ_MINIO_SECRET_KEY") orelse return error.SecretKeyRequired,
            .session_token = env.get("UWZ_MINIO_SESSION_TOKEN"),
        },
    };
    local.object = .{
        .bucket = env.get("UWZ_MINIO_BUCKET") orelse return error.BucketRequired,
        .key = env.get("UWZ_MINIO_KEY") orelse return error.KeyRequired,
    };
}

const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const s3 = support.public_api.s3;
const client = support.public_api.client;
const request = support.s3_request;
const fixtures = @import("fixtures.zig");
const config = fixtures.config;
const object = fixtures.object;
const upload = fixtures.upload;

fn unused_read(context: *anyopaque, _: []u8) error{SourceFailed}!usize {
    const called: *bool = @ptrCast(@alignCast(context));
    called.* = true;
    return error.SourceFailed;
}

fn header(value: client.Request, name: []const u8) ![]const u8 {
    for (value.headers) |field| {
        if (std.mem.eql(u8, field.name, name)) return field.value;
    }
    return error.HeaderMissing;
}

test "s3: request configuration requires a CA and bounds all timing and body parameters" {
    try s3.validate_config(config);
    var invalid = config;
    invalid.ca_path = "";
    try testing.expectError(error.InvalidConfiguration, s3.validate_config(invalid));
    invalid.ca_path = "a\x00b";
    try testing.expectError(error.InvalidConfiguration, s3.validate_config(invalid));
    invalid = config;
    invalid.retry.deadline_ms = 0;
    try testing.expectError(error.InvalidConfiguration, s3.validate_config(invalid));
    invalid = config;
    invalid.connect_timeout_ms = 0;
    try testing.expectError(error.InvalidConfiguration, s3.validate_config(invalid));
    invalid = config;
    invalid.request_timeout_ms = 0;
    try testing.expectError(error.InvalidConfiguration, s3.validate_config(invalid));
    invalid = config;
    invalid.max_part_bytes = 5 * 1024 * 1024 * 1024 + 1;
    try testing.expectError(error.InvalidConfiguration, s3.validate_config(invalid));
    invalid = config;
    invalid.region = "../bucket";
    try testing.expectError(error.InvalidRegion, s3.validate_config(invalid));
    invalid = config;
    invalid.credentials.secret_access_key = "";
    try testing.expectError(error.InvalidCredentials, s3.validate_config(invalid));
    invalid = config;
    invalid.allowlist = &.{};
    try testing.expectError(error.EndpointDenied, s3.validate_config(invalid));
}

test "s3: request signing binds the TLS authority and an exact escaped path" {
    var storage: s3.signing.Storage = .{};
    defer s3.signing.clear(&storage);
    var output: [80]u8 = undefined;
    const get: s3.Request = .{ .get_object = .{ .object = object, .destination = .{ .buffer = &output } } };
    const wire = try request.prepare(&storage, config, get, fixtures.instant);
    try testing.expectEqual(.get, wire.method);
    try testing.expectEqualStrings("127.0.0.1", wire.host);
    try testing.expectEqualStrings("localhost", wire.authority.?);
    try testing.expectEqualStrings(fixtures.escaped, wire.path);
    try testing.expectEqualStrings("20240229T235959Z", try header(wire, "x-amz-date"));
    try testing.expectEqualStrings("synthetic-session", try header(wire, "x-amz-security-token"));
    try testing.expect(std.mem.find(u8, try header(wire, "authorization"), "20240229/us-east-1/s3/aws4_request") != null);
    var head: [client.max_request_head_bytes]u8 = undefined;
    const serialized = try client.request_writer.write_head(wire, .{ .port = config.endpoint.port, .tls = true }, &head);
    try testing.expect(std.mem.find(u8, serialized, "Host: localhost:9000\r\n") != null);
    try testing.expect(std.mem.find(u8, serialized, "synthetic-private") == null);

    const put = try request.prepare(&storage, config, .{ .put_object = .{ .object = object, .body = .{ .bytes = "abc" } } }, fixtures.instant);
    try testing.expectEqual(.put, put.method);
    try testing.expectEqualStrings("abc", put.body);
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", try header(put, "x-amz-content-sha256"));
    const copy = try request.prepare(&storage, config, .{ .copy_object = .{ .source = object, .destination = .{ .bucket = "archive", .key = "copy" } } }, fixtures.instant);
    try testing.expectEqualStrings("/archive/copy", copy.path);
    try testing.expectEqualStrings(fixtures.escaped, try header(copy, "x-amz-copy-source"));
    try testing.expect(std.mem.find(u8, try header(copy, "authorization"), "x-amz-copy-source") != null);
    try testing.expectEqual(.head, (try request.prepare(&storage, config, .{ .head_object = object }, fixtures.instant)).method);
    try testing.expectEqual(.delete, (try request.prepare(&storage, config, .{ .delete_object = object }, fixtures.instant)).method);
}

test "s3: request listing binds opaque continuation tokens and a bounded page" {
    var storage: s3.signing.Storage = .{};
    defer s3.signing.clear(&storage);
    var entries: [2]s3.xml.Entry = undefined;
    var text: [512]u8 = undefined;
    var list: s3.List = .{
        .bucket = object.bucket,
        .max_keys = 2,
        .prefix = "dir/a b",
        .continuation_token = "a/b+=",
        .entries = &entries,
        .text = &text,
    };
    const wire = try request.prepare(&storage, config, .{ .list_objects_v2 = list }, fixtures.instant);
    try testing.expectEqualStrings("/documents?continuation-token=a%2Fb%2B%3D&list-type=2&max-keys=2&prefix=dir%2Fa%20b", wire.path);
    list.max_keys = 3;
    try testing.expectError(error.BufferTooSmall, request.prepare(&storage, config, .{ .list_objects_v2 = list }, fixtures.instant));
    list.max_keys = 1001;
    try testing.expectError(error.InvalidPage, request.prepare(&storage, config, .{ .list_objects_v2 = list }, fixtures.instant));
    list.max_keys = 0;
    try testing.expectError(error.InvalidPage, request.prepare(&storage, config, .{ .list_objects_v2 = list }, fixtures.instant));
    list.max_keys = 1;
    list.continuation_token = "";
    try testing.expectError(error.InvalidPage, request.prepare(&storage, config, .{ .list_objects_v2 = list }, fixtures.instant));
}

test "s3: request multipart signs upload IDs, parts and bounded completion bodies" {
    var storage: s3.signing.Storage = .{};
    defer s3.signing.clear(&storage);
    const created = try request.prepare(&storage, config, .{ .create_multipart_upload = object }, fixtures.instant);
    try testing.expectEqual(.post, created.method);
    try testing.expectEqualStrings(fixtures.escaped ++ "?uploads=", created.path);
    var part: s3.UploadPart = .{ .upload = upload, .number = 10_000, .body = .{ .bytes = "abc" } };
    const wire = try request.prepare(&storage, config, .{ .upload_part = part }, fixtures.instant);
    try testing.expectEqualStrings(fixtures.escaped ++ "?partNumber=10000&uploadId=a%2Fb%2B%3D12", wire.path);
    try testing.expectEqual(.put, wire.method);
    var limited = config;
    limited.max_part_bytes = 2;
    try testing.expectError(error.EntityTooLarge, request.prepare(&storage, limited, .{ .upload_part = part }, fixtures.instant));
    part.number = 0;
    try testing.expectError(error.InvalidPart, request.prepare(&storage, config, .{ .upload_part = part }, fixtures.instant));
    part.number = 10_001;
    try testing.expectError(error.InvalidPart, request.prepare(&storage, config, .{ .upload_part = part }, fixtures.instant));
    var buffer: [512]u8 = undefined;
    const completed = try request.prepare(&storage, config, .{ .complete_multipart_upload = .{
        .upload = upload,
        .parts = &.{.{ .number = 1, .etag = "\"value\"" }},
        .buffer = &buffer,
    } }, fixtures.instant);
    try testing.expectEqual(.post, completed.method);
    try testing.expectEqualStrings("application/xml", try header(completed, "content-type"));
    try testing.expect(std.mem.find(u8, completed.body, "<PartNumber>1</PartNumber>") != null);
    const aborted = try request.prepare(&storage, config, .{ .abort_multipart_upload = upload }, fixtures.instant);
    try testing.expectEqual(.delete, aborted.method);
    try testing.expectEqualStrings(fixtures.escaped ++ "?uploadId=a%2Fb%2B%3D12", aborted.path);
    try testing.expectError(error.InvalidUploadId, request.prepare(&storage, config, .{ .abort_multipart_upload = .{ .object = object, .id = "" } }, fixtures.instant));
}

test "s3: request producer is bounded without reading or hashing the stream" {
    var storage: s3.signing.Storage = .{};
    defer s3.signing.clear(&storage);
    var called = false;
    var source: client.BodySource = .{ .read = unused_read, .context = &called, .length = 5 * 1024 * 1024 * 1024 };
    const wire = try request.prepare(&storage, config, .{ .put_object = .{ .object = object, .body = .{ .producer = source } } }, fixtures.instant);
    try testing.expectEqualStrings("UNSIGNED-PAYLOAD", try header(wire, "x-amz-content-sha256"));
    try testing.expectEqual(source.length, wire.source.?.length);
    try testing.expectEqualStrings("", wire.body);
    source.length += 1;
    try testing.expectError(error.EntityTooLarge, request.prepare(&storage, config, .{ .put_object = .{ .object = object, .body = .{ .producer = source } } }, fixtures.instant));
    try testing.expect(!called);
}

test "s3: request presigning rejects ambiguous keys, invalid buckets and unrepresentable dates" {
    var output: [4096]u8 = undefined;
    const options: s3.Presign = .{ .object = object, .method = .put, .expires_seconds = 60, .unix_seconds = fixtures.instant };
    const url = try s3.presign(&output, config, options);
    try testing.expect(std.mem.startsWith(u8, url, "https://localhost:9000" ++ fixtures.escaped ++ "?"));
    try testing.expect(std.mem.find(u8, url, "X-Amz-Date=20240229T235959Z") != null);
    try testing.expect(std.mem.find(u8, url, "synthetic-private") == null);
    var other = options;
    other.method = .get;
    other.unix_seconds = 0;
    var defaults = config;
    defaults.endpoint = .{ .peer = "52.216.1.2", .authority = "s3.amazonaws.com" };
    defaults.allowlist = &.{};
    try testing.expect(std.mem.startsWith(u8, try s3.presign(&output, defaults, other), "https://s3.amazonaws.com/"));
    other.unix_seconds = std.math.maxInt(u64);
    try testing.expectError(error.InvalidTimestamp, s3.presign(&output, config, other));
    other = options;
    for ([_][]const u8{ "", "xy", "x/abc", "a..a", "ABC", "-abc", "a_b", "192.0.2.1" }) |bucket| {
        other.object.bucket = bucket;
        try testing.expectError(error.InvalidBucket, s3.presign(&output, config, other));
    }
    other = options;
    for ([_][]const u8{ "", "\r\n", "bad\x00key", "../key", "a/./b", "dir/..", "bad\xff", &@as([1025]u8, @splat(97)) }) |key| {
        other.object.key = key;
        try testing.expectError(error.InvalidKey, s3.presign(&output, config, other));
    }
}

const std = @import("std");
const uz = @import("test_support").public_api;
const signing = uz.s3.signing;
const expect = std.testing.expect;
const expect_error = std.testing.expectError;
const expect_equal = std.testing.expectEqualStrings;

// AWS's public, non-functional SigV4 example credentials and signatures.
// https://docs.aws.amazon.com/AmazonS3/latest/developerguide/sig-v4-header-based-auth.html
const example: signing.Credentials = .{
    .access_key_id = "AKIAIOSFODNN7EXAMPLE",
    .secret_access_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
};
const request: signing.SignInput = .{
    .credentials = example,
    .region = "us-east-1",
    .host = "examplebucket.s3.amazonaws.com",
    .method = .get,
    .path = "/test.txt",
    .timestamp = "20130524T000000Z",
};
const auth_prefix = "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/" ++
    "20130524/us-east-1/s3/aws4_request,SignedHeaders=";
const query_request: signing.PresignInput = .{
    .credentials = example,
    .region = request.region,
    .host = request.host,
    .method = .get,
    .path = request.path,
    .timestamp = request.timestamp,
    .expires_seconds = 86400,
};
const query_prefix = "?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=" ++
    "AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" ++
    "&X-Amz-Date=20130524T000000Z&X-Amz-Expires=";

fn find(signed: signing.Signed, name: []const u8) ![]const u8 {
    for (signed.headers) |field| {
        if (std.ascii.eqlIgnoreCase(name, field.name)) return field.value;
    }
    return error.MissingHeader;
}

test "s3 signing: AWS GET Range signs the headers actually emitted" {
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    var input = request;
    input.headers = &.{.{ .name = "Range", .value = " \tbytes=0-9  " }};
    const signed = try signing.sign(&storage, input);
    try expect_equal("/test.txt", signed.path);
    try expect_equal("bytes=0-9", try find(signed, "range"));
    try expect_equal(request.timestamp, try find(signed, "x-amz-date"));
    try expect_error(error.MissingHeader, find(signed, "host"));
    try expect_equal(auth_prefix ++ "host;range;x-amz-content-sha256;x-amz-date," ++
        "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41", try find(signed, "authorization"));
}

test "s3 signing: AWS PUT normalizes whitespace and signs payload and storage class" {
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    var input = request;
    input.method = .put;
    input.path = "/test$file.text";
    input.payload = .{ .bytes = "Welcome to Amazon S3." };
    input.headers = &.{
        .{ .name = "X-Amz-Storage-Class", .value = "REDUCED_REDUNDANCY" },
        .{ .name = "Date", .value = " Fri,   24 May\t 2013 00:00:00 GMT" },
    };
    const signed = try signing.sign(&storage, input);
    try expect_equal("/test%24file.text", signed.path);
    try expect_equal("Fri, 24 May 2013 00:00:00 GMT", try find(signed, "date"));
    try expect_equal("44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072", try find(signed, "x-amz-content-sha256"));
    try expect_equal(auth_prefix ++ "date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class," ++
        "Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd", try find(signed, "authorization"));
}

test "s3 signing: AWS subresource and sorted list query vectors" {
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    var input = request;
    input.path = "/";
    input.query = &.{.{ .name = "lifecycle", .value = "" }};
    const lifecycle = try signing.sign(&storage, input);
    try expect_equal("/?lifecycle=", lifecycle.path);
    try expect_equal(auth_prefix ++ "host;x-amz-content-sha256;x-amz-date," ++
        "Signature=fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543", try find(lifecycle, "authorization"));

    input.query = &.{ .{ .name = "prefix", .value = "J" }, .{ .name = "max-keys", .value = "2" } };
    const list = try signing.sign(&storage, input);
    try expect_equal("/?max-keys=2&prefix=J", list.path);
    try expect_equal(auth_prefix ++ "host;x-amz-content-sha256;x-amz-date," ++
        "Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7", try find(list, "authorization"));
}

test "s3 signing: object path remains byte exact and query sort follows escaping" {
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    var input = request;
    input.path = "/a//./../~_-.+%20? /é";
    input.query = &.{
        .{ .name = "a", .value = "x" },
        .{ .name = "a", .value = "/" },
        .{ .name = "{", .value = "=#%+" },
    };
    const signed = try signing.sign(&storage, input);
    const path = "/a//./../~_-.%2B%2520%3F%20/%C3%A9";
    try expect_equal(path ++ "?%7B=%3D%23%25%2B&a=%2F&a=x", signed.path);
    var exact: [path.len]u8 = undefined;
    try expect_equal(path, try signing.encode_path(&exact, input.path));
    try expect_error(error.BufferTooSmall, signing.encode_path(exact[0 .. exact.len - 1], input.path));
    try expect_error(error.InvalidPath, signing.encode_path(&exact, "relative"));
    try expect_error(error.InvalidPath, signing.encode_path(&exact, ""));
}

test "s3 signing: session token stays in signed headers and unsigned payload requires verified TLS" {
    var storage: signing.Storage = .{};
    var input = request;
    input.method = .put;
    input.credentials.session_token = "token+/=";
    input.payload = .unsigned_payload;
    try expect_error(error.UnverifiedTls, signing.sign(&storage, input));
    input.verified_tls = true;
    const signed = try signing.sign(&storage, input);
    try expect_equal("UNSIGNED-PAYLOAD", try find(signed, "x-amz-content-sha256"));
    try expect_equal("token+/=", try find(signed, "x-amz-security-token"));
    try expect(std.mem.indexOf(u8, try find(signed, "authorization"), ";x-amz-security-token,Signature=") != null);
    try expect_equal(request.path, signed.path);
    for (signed.headers) |field| try expect(std.mem.indexOf(u8, field.value, example.secret_access_key) == null);
    signing.clear(&storage);
    try expect(std.mem.allEqual(u8, std.mem.asBytes(&storage), 0));
}

// https://docs.aws.amazon.com/AmazonS3/latest/developerguide/sigv4-query-string-auth.html
test "s3 signing: AWS presigned GET vector and exact buffer sizing" {
    const expected = "https://examplebucket.s3.amazonaws.com/test.txt" ++ query_prefix ++
        "86400&X-Amz-SignedHeaders=host&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404";
    var output: [expected.len]u8 = undefined;
    try expect_equal(expected, try signing.presign(&output, query_request));
    @memset(&output, 0);
    try expect_error(error.BufferTooSmall, signing.presign(output[0 .. output.len - 1], query_request));
    try expect(std.mem.allEqual(u8, &output, 0));
}

test "s3 signing: presigned PUT with port, temporary credentials and query" {
    // Independent SHA-256/HMAC fixture using the same public AWS credentials.
    const expected = "https://minio.local:9000/bucket/a/%2520%20b%3F%2B" ++ query_prefix ++
        "604800&X-Amz-Security-Token=token%2B%3D%2F&X-Amz-SignedHeaders=host&partNumber=2&uploadId=ah%2F%2B%3D" ++
        "&X-Amz-Signature=2c01ed027c0c9fcc0f0f768078633df21070687877a62744065c5bea74c98741";
    var input = query_request;
    input.host = "minio.local:9000";
    input.method = .put;
    input.path = "/bucket/a/%20 b?+";
    input.credentials.session_token = "token+=/";
    input.expires_seconds = 604800;
    input.query = &.{ .{ .name = "uploadId", .value = "ah/+=" }, .{ .name = "partNumber", .value = "2" } };
    var output: [expected.len]u8 = undefined;
    try expect_equal(expected, try signing.presign(&output, input));
}

const noncanonical_hosts = [_][]const u8{
    "bucket.example:443", "bucket.example:0443", "bucket.example:09000",
    "bucket.example:+80", "bucket.example:8_0",  "bucket.example:",
};

test "s3 signing: sign accepts only ports emitted verbatim by the HTTPS client" {
    var input = request;
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    for (noncanonical_hosts) |host| {
        input.host = host;
        try expect_error(error.InvalidHost, signing.sign(&storage, input));
    }
    input.host = "bucket.example:80";
    _ = try signing.sign(&storage, input);
}

test "s3 signing: presign rejects explicit HTTPS default and noncanonical ports" {
    var input = query_request;
    var output: [1024]u8 = undefined;
    for (noncanonical_hosts) |host| {
        input.host = host;
        try expect_error(error.InvalidHost, signing.presign(&output, input));
    }
    input.host = "bucket.example:65535";
    const url = try signing.presign(&output, input);
    try expect(std.mem.startsWith(u8, url, "https://bucket.example:65535/test.txt?"));
}

test "s3 signing: invalid credentials, host, region and malformed UTC dates fail closed" {
    var input = request;
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    for ([_][]const u8{ "", "with/region", "with space", "a\nb", "a,b", "name=" }) |id| {
        input.credentials.access_key_id = id;
        try expect_error(error.InvalidCredentials, signing.sign(&storage, input));
    }
    input = request;
    input.credentials.secret_access_key = "";
    try expect_error(error.InvalidCredentials, signing.sign(&storage, input));
    input = request;
    const too_long: [4097]u8 = @splat('a');
    for ([_][]const u8{ "", "x\r\ny", "space here", &too_long }) |token| {
        input.credentials.session_token = token;
        try expect_error(error.InvalidCredentials, signing.sign(&storage, input));
    }
    input = request;
    for ([_][]const u8{ "", "i..o", "host/", "X", "x:0", "x:65536", "u@host", "a:1:2", "a:1_0", "a\n", "x:+1" }) |host| {
        input.host = host;
        try expect_error(error.InvalidHost, signing.sign(&storage, input));
    }
    input = request;
    for ([_][]const u8{ "", "a/us-east-1", "us-east\n", "US", "-a", "a-" }) |region| {
        input.region = region;
        try expect_error(error.InvalidRegion, signing.sign(&storage, input));
    }
    input = request;
    for ([_][]const u8{
        "",                 "20130524T000000",   "20130524X000000Z", "20130524T00000_Z", "20130524T000000A",
        "20130229T000000Z", "20131301T000000Z",  "20240431T000000Z", "20240229T240000Z", "20130524T006000Z",
        "20130524T000060Z", "20130524T00000\nZ",
    }) |timestamp| {
        input.timestamp = timestamp;
        try expect_error(error.InvalidTimestamp, signing.sign(&storage, input));
    }
    input.timestamp = "20240229T235959Z";
    _ = try signing.sign(&storage, input);
}

test "s3 signing: reject reserved or duplicate fields, unsupported verbs and capacity overflow" {
    var input = request;
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    for ([_][]const u8{
        "bad name",             "Authorization",     "host",           "X-Amz-Date", "x-amz-content-sha256",
        "x-amz-security-token", "Transfer-Encoding", "content-length", "connection",
    }) |name| {
        input.headers = &.{.{ .name = name, .value = "x" }};
        try expect_error(error.InvalidHeader, signing.sign(&storage, input));
    }
    input.headers = &.{.{ .name = "foo", .value = "bar\r\ninjected: " }};
    try expect_error(error.InvalidHeader, signing.sign(&storage, input));
    input.headers = &.{ .{ .name = "Foo", .value = "one" }, .{ .name = "foo", .value = "two" } };
    try expect_error(error.InvalidHeader, signing.sign(&storage, input));
    const repeated: [9]uz.client.Header = @splat(.{ .name = "x", .value = "x" });
    input.headers = &repeated;
    try expect_error(error.BufferTooSmall, signing.sign(&storage, input));
    input = request;
    input.method = .trace;
    try expect_error(error.InvalidMethod, signing.sign(&storage, input));
    input = request;
    const duplicate: [17]signing.Query = @splat(.{ .name = "q", .value = "v" });
    input.query = &duplicate;
    try expect_error(error.BufferTooSmall, signing.sign(&storage, input));
    const too_long: [8192]u8 = @splat('&');
    input.query = &.{.{ .name = "x", .value = &too_long }};
    try expect_error(error.BufferTooSmall, signing.sign(&storage, input));
    input.query = &.{.{ .name = "X-aMz-Signature", .value = "invalid" }};
    try expect_error(error.InvalidQuery, signing.sign(&storage, input));
    try expect(std.mem.allEqual(u8, std.mem.asBytes(&storage), 0));
}

test "s3 signing: presign rejects invalid expiry, verb, host or conflicting auth query" {
    var output: [1024]u8 = undefined;
    var input = query_request;
    input.expires_seconds = 1;
    _ = try signing.presign(&output, input);
    input.expires_seconds = 0;
    try expect_error(error.InvalidExpiry, signing.presign(&output, input));
    input.expires_seconds = 604801;
    try expect_error(error.InvalidExpiry, signing.presign(&output, input));
    input = query_request;
    input.method = .delete;
    try expect_error(error.InvalidMethod, signing.presign(&output, input));
    input = query_request;
    input.host = "examplebucket.s3.amazonaws.com#fragment";
    try expect_error(error.InvalidHost, signing.presign(&output, input));
    input = query_request;
    input.query = &.{.{ .name = "X-Amz-Credential", .value = "other" }};
    try expect_error(error.InvalidQuery, signing.presign(&output, input));
}

test "s3 signing: maximum header and query counts retain only caller storage" {
    var input = request;
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    const id: [128]u8 = @splat('a');
    const secret: [256]u8 = @splat('b');
    const region: [63]u8 = @splat('r');
    var token: [4096]u8 = @splat('T');
    var path = "/example".*;
    var value = "content".*;
    input.path = &path;
    input.region = &region;
    input.credentials = .{ .access_key_id = &id, .secret_access_key = &secret, .session_token = &token };
    const query: [16]signing.Query = @splat(.{ .name = "k", .value = "v" });
    input.query = &query;
    var headers: [8]uz.client.Header = undefined;
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    for (&headers, names) |*field, name| field.* = .{ .name = name, .value = &value };
    input.headers = &headers;
    const signed = try signing.sign(&storage, input);
    @memset(&path, 0);
    @memset(&token, 0);
    @memset(&value, 0);
    try expect(std.mem.startsWith(u8, signed.path, "/example?k=v&k=v"));
    try expect(std.mem.allEqual(u8, try find(signed, "x-amz-security-token"), 'T'));
    try expect_equal("content", try find(signed, "h"));
    try std.testing.expectEqual(12, signed.headers.len);
}

test "s3 signing: reject oversized fields and tokens that overflow encoded URL storage" {
    var storage: signing.Storage = .{};
    defer signing.clear(&storage);
    var input = request;
    const long_name: [129]u8 = @splat('x');
    input.headers = &.{.{ .name = &long_name, .value = "" }};
    try expect_error(error.BufferTooSmall, signing.sign(&storage, input));
    const long_value: [8192]u8 = @splat('a');
    input.headers = &.{.{ .name = "x", .value = &long_value }};
    try expect_error(error.BufferTooSmall, signing.sign(&storage, input));
    const escaped: [4096]u8 = @splat('/');
    var temporary = query_request;
    temporary.credentials.session_token = &escaped;
    var output: [8192]u8 = @splat(0);
    try expect_error(error.BufferTooSmall, signing.presign(&output, temporary));
    try expect(std.mem.allEqual(u8, &output, 0));
}

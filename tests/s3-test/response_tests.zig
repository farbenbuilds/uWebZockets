const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const s3 = support.public_api.s3;
const client = support.public_api.client;
const response = support.s3_response;
const fixtures = @import("fixtures.zig");
const object = fixtures.object;
const config = fixtures.config;
const head: s3.Request = .{ .head_object = object };
const copy: s3.Request = .{ .copy_object = .{ .source = object, .destination = object } };

fn view(status: u16, headers: []const client.Header, body: []const u8) client.ResponseView {
    return .{ .status = status, .headers = headers, .body = body };
}

test "s3: response carries only the bounded request id and a typed error" {
    var storage: response.Storage = .{};
    const forbidden = view(403, &.{}, "<Error><Code>RequestTimeTooSkewed</Code><Message>synthetic-private</Message><RequestId>request-1</RequestId></Error>");
    const result = response.parse(&storage, config, head, forbidden);
    try testing.expectEqual(error.RequestTimeTooSkewed, result.outcome.failure);
    try testing.expectEqualStrings("request-1", result.request_id);
    try testing.expectEqual(403, result.status);
    const missing = view(404, &.{.{ .name = "X-AmZ-ReQuEsT-id", .value = "request-2" }}, "");
    const missing_result = response.parse(&storage, config, head, missing);
    try testing.expectEqual(error.NotFound, missing_result.outcome.failure);
    try testing.expectEqualStrings("request-2", missing_result.request_id);
    const bad = view(403, &.{.{ .name = "x-amz-request-id", .value = "synthetic-session" }}, "<Error><Code>Unknown</Code><RequestId>synthetic-access</RequestId></Error>");
    const rejected = response.parse(&storage, config, head, bad);
    try testing.expectEqual(error.AccessDenied, rejected.outcome.failure);
    try testing.expectEqualStrings("", rejected.request_id);
    const redirect = view(301, &.{ .{ .name = "Location", .value = "https://untrusted.test" }, .{ .name = "X-Amz-Bucket-Region", .value = "other" } }, "");
    try testing.expectEqual(error.RegionMismatch, response.parse(&storage, config, head, redirect).outcome.failure);
    try testing.expectEqual(error.Redirect, response.parse(&storage, config, head, view(307, &.{}, "")).outcome.failure);
}

test "s3: response retains exact ETags, lengths and upload identifiers" {
    var storage: response.Storage = .{};
    const fields = [_]client.Header{
        .{ .name = "ETag", .value = "\"xyz\"" },
        .{ .name = "Content-Length", .value = "8589934592" },
        .{ .name = "Content-Type", .value = "application/pdf" },
    };
    const result = response.parse(&storage, config, head, view(200, &fields, ""));
    try testing.expectEqualStrings("\"xyz\"", result.outcome.object.etag);
    try testing.expectEqual(@as(?u64, 8589934592), result.outcome.object.content_length);
    try testing.expectEqualStrings("application/pdf", result.outcome.object.content_type);
    const part: s3.Request = .{ .upload_part = .{ .upload = fixtures.upload, .number = 1, .body = .{ .bytes = "test" } } };
    const uploaded = response.parse(&storage, config, part, view(200, &fields, ""));
    try testing.expectEqualStrings("\"xyz\"", uploaded.outcome.object.etag);
    try testing.expectEqual(null, uploaded.outcome.object.content_length);
    try testing.expectEqual(error.InvalidResponse, response.parse(&storage, config, part, view(200, &.{}, "")).outcome.failure);
    try testing.expectEqual(error.InvalidResponse, response.parse(&storage, config, part, view(200, &.{ fields[0], fields[0] }, "")).outcome.failure);
    const created = response.parse(&storage, config, .{ .create_multipart_upload = object }, view(200, &.{}, "<InitiateMultipartUploadResult><UploadId>A+/=</UploadId></InitiateMultipartUploadResult>"));
    try testing.expectEqualStrings("A+/=", created.outcome.upload_id);
    try testing.expect(response.parse(&storage, config, .{ .delete_object = object }, view(204, &.{}, "")).outcome == .done);
    try testing.expect(response.parse(&storage, config, .{ .abort_multipart_upload = fixtures.upload }, view(204, &.{}, "")).outcome == .done);
    try testing.expectEqual(error.InvalidResponse, response.parse(&storage, config, head, view(206, &.{}, "")).outcome.failure);
}

test "s3: response rejects embedded copy and multipart errors even after HTTP 200" {
    var storage: response.Storage = .{};
    var scratch: [512]u8 = undefined;
    const complete: s3.Request = .{ .complete_multipart_upload = .{ .upload = fixtures.upload, .parts = &.{}, .buffer = &scratch } };
    const aborted = view(200, &.{}, " \n<Error><Code>InvalidPartOrder</Code><RequestId>ri-1</RequestId></Error>");
    for ([_]s3.Request{ copy, complete }) |operation| {
        const result = response.parse(&storage, config, operation, aborted);
        try testing.expectEqual(error.InvalidPartOrder, result.outcome.failure);
        try testing.expectEqualStrings("ri-1", result.request_id);
        try testing.expectEqual(error.InvalidResponse, response.parse(&storage, config, operation, view(200, &.{}, "not an XML body")).outcome.failure);
    }
    const copied = response.parse(&storage, config, copy, view(200, &.{}, "<CopyObjectResult><ETag>&quot;ok&quot;</ETag></CopyObjectResult>"));
    try testing.expectEqualStrings("\"ok\"", copied.outcome.object.etag);
    const completed = response.parse(&storage, config, complete, view(200, &.{}, "\r\n<CompleteMultipartUploadResult><ETag>\"ok-3\"</ETag></CompleteMultipartUploadResult>"));
    try testing.expectEqualStrings("\"ok-3\"", completed.outcome.object.etag);
}

test "s3: response listing uses only the caller page and text arrays" {
    var storage: response.Storage = .{};
    var text: [32]u8 = undefined;
    var entries: [1]s3.xml.Entry = undefined;
    var request: s3.Request = .{ .list_objects_v2 = .{ .bucket = object.bucket, .max_keys = 1, .entries = &entries, .text = &text } };
    const page = view(200, &.{}, "<ListBucketResult><Contents><Key>key</Key><Size>3</Size></Contents><IsTruncated>true</IsTruncated><NextContinuationToken>two</NextContinuationToken></ListBucketResult>");
    const result = response.parse(&storage, config, request, page);
    try testing.expectEqualStrings("key", entries[0].key);
    try testing.expectEqualStrings("two", result.outcome.page.next_continuation_token.?);
    try testing.expectEqual(&entries[0], &result.outcome.page.entries[0]);
    request.list_objects_v2.text = text[0..1];
    try testing.expectEqual(error.BufferTooSmall, response.parse(&storage, config, request, page).outcome.failure);
}

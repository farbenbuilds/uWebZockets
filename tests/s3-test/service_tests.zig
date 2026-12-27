const std = @import("std");
const c = @import("c");
const testing = std.testing;
const uz = @import("test_support").public_api;
const s3 = uz.s3;
const peer = @import("../transport-test/client_tests.zig");
const fixtures = @import("fixtures.zig");
const runner = @import("worker.zig");
const object = fixtures.object;
const head: s3.Request = .{ .head_object = object };
const ok = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nETag: \"abc\"\r\nx-amz-request-id: request-1\r\n\r\n";
const empty = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
const deleted = "HTTP/1.1 204 No Content\r\n\r\n";
const missing = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nx-amz-request-id: missing-1\r\n\r\n";
const throttled = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 0\r\nContent-Length: 0\r\n\r\n";
const unavailable = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";

const Options = struct {
    checks: []const peer.ExpectedRequest = &.{},
    authority: []const u8 = "localhost",
    retry: s3.RetryPolicy = .{ .max_attempts = 3, .initial_delay_ms = 5, .max_delay_ms = 20, .deadline_ms = 6000 },
    connect_timeout_ms: u32 = fixtures.config.connect_timeout_ms,
    request_timeout_ms: u32 = 2000,
};

const Harness = struct {
    directory: testing.TmpDir = undefined,
    ca: [128]u8 = undefined,
    context: *c.SSL_CTX = undefined,
    server: peer.Peer = undefined,
    endpoints: [1]s3.Endpoint = .{fixtures.endpoint},
    worker: runner.Worker = .{},
};

fn start(harness: *Harness, responses: []const []const u8, options: Options) !void {
    harness.directory = testing.tmpDir(.{});
    errdefer harness.directory.cleanup();
    const path = try std.fmt.bufPrintSentinel(&harness.ca, ".zig-cache/tmp/{s}/ca.pem", .{harness.directory.sub_path}, 0);
    var pki = try peer.generate_test_pki();
    defer pki.deinit();
    harness.context = try peer.prepare_tls(&pki, path, .default);
    errdefer c.SSL_CTX_free(harness.context);
    harness.server = try peer.start_peer(.{ .tls = .{
        .context = harness.context,
        .responses = responses,
        .expected_host = "localhost",
        .checks = options.checks,
    } });
    errdefer peer.stop_peer(&harness.server);
    harness.endpoints[0].port = harness.server.listener.socket.address.getPort();
    harness.endpoints[0].authority = options.authority;
    var config = fixtures.config;
    config.endpoint = harness.endpoints[0];
    config.allowlist = &harness.endpoints;
    config.ca_path = path;
    config.retry = options.retry;
    config.connect_timeout_ms = options.connect_timeout_ms;
    config.request_timeout_ms = options.request_timeout_ms;
    try runner.start(&harness.worker, config);
}

fn stop(harness: *Harness) void {
    runner.stop(&harness.worker);
    peer.stop_peer(&harness.server);
    c.SSL_CTX_free(harness.context);
    harness.directory.cleanup();
}

test "s3: worker rejects invalid setup and work outside a worker lifetime" {
    var idle: s3.S3 = .{ .config = fixtures.config };
    var output: runner.Capture = .{};
    try testing.expectError(error.NotRunning, s3.submit(&idle, head, .{ .context = &output, .callback = runner.capture }));
    try testing.expect(!s3.cancel(&idle));
    var worker: runner.Worker = .{};
    var config = fixtures.config;
    config.allowlist = &.{};
    try testing.expectError(error.InvalidConfiguration, runner.start(&worker, config));
    var no_ca: runner.Worker = .{};
    try testing.expectError(error.TlsFailed, runner.start(&no_ca, fixtures.config));
    try testing.expectEqual(0, output.calls);
}

test "s3: worker owns one slot, delivers metadata and releases it before reuse" {
    var harness: Harness = .{};
    try start(&harness, &.{ ok, ok ++ "abc", missing, deleted }, .{});
    defer stop(&harness);
    var output: runner.Capture = .{};
    const worker = &harness.worker;
    const call: s3.Completion = .{ .context = &output, .callback = runner.capture };
    try testing.expectError(error.InvalidKey, s3.submit(&worker.service, .{ .head_object = .{ .bucket = "valid", .key = "" } }, call));
    try s3.submit(&worker.service, head, call);
    try testing.expectError(error.Busy, s3.submit(&worker.service, head, call));
    try runner.drive(worker, &output);
    try testing.expectEqual(200, output.result.status);
    try testing.expectEqual(@as(?u64, 3), output.result.outcome.object.content_length);
    try testing.expectEqualStrings("request-1", output.result.request_id);
    try testing.expectEqualStrings("\"abc\"", output.result.outcome.object.etag);
    try testing.expect(!s3.cancel(&worker.service));
    var out: [3]u8 = undefined;
    const get: s3.Request = .{ .get_object = .{ .object = object, .destination = .{ .buffer = &out } } };
    const result = try runner.run(worker, get, &output);
    try testing.expect(result.outcome == .object);
    try testing.expectEqualStrings("abc", &out);
    try testing.expectEqual(3, result.bytes_received);
    const absent = try runner.run(worker, head, &output);
    try testing.expectEqual(error.NotFound, absent.outcome.failure);
    try testing.expectEqualStrings("missing-1", absent.request_id);
    try testing.expectEqual(1, absent.attempts);
    try testing.expect((try runner.run(worker, .{ .delete_object = object }, &output)).outcome == .done);
}

test "s3: worker retries a transient read with fresh TLS connections" {
    var harness: Harness = .{};
    try start(&harness, &.{ unavailable, throttled, ok }, .{});
    defer stop(&harness);
    var output: runner.Capture = .{};
    const result = try runner.run(&harness.worker, head, &output);
    try testing.expect(result.outcome == .object);
    try testing.expectEqual(3, result.attempts);
}

test "s3: worker rejects a certificate for another DNS name and never retries it" {
    var harness: Harness = .{};
    try start(&harness, &.{empty}, .{ .authority = "elsewhere.example" });
    defer stop(&harness);
    var output: runner.Capture = .{};
    const result = try runner.run(&harness.worker, head, &output);
    try testing.expectEqual(error.TlsFailed, result.outcome.failure);
    try testing.expectEqual(1, result.attempts);
}

test "s3: worker cancels once and stops accepting operations during drain" {
    var harness: Harness = .{};
    try start(&harness, &.{empty}, .{});
    defer stop(&harness);
    var output: runner.Capture = .{};
    const worker = &harness.worker;
    const call: s3.Completion = .{ .context = &output, .callback = runner.capture };
    try s3.submit(&worker.service, head, call);
    try testing.expect(s3.cancel(&worker.service));
    try testing.expect(!s3.cancel(&worker.service));
    worker.modules.stop(&worker.context);
    try testing.expectError(error.NotRunning, s3.submit(&worker.service, head, call));
    try runner.drive(worker, &output);
    try testing.expectEqual(error.Canceled, output.result.outcome.failure);
}

fn response(comptime status: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body });
}

const auth = "\r\nauthorization: AWS4-HMAC-SHA256 Credential=synthetic-access/";
const sent_token = "\r\nx-amz-security-token: synthetic-session\r\n";
const signed = [_][]const u8{ auth, sent_token, "\r\nx-amz-date: ", "\r\nx-amz-content-sha256: " };
const put_line = "PUT " ++ fixtures.escaped ++ " HTTP/1.1";
const get_line = "GET " ++ fixtures.escaped ++ " HTTP/1.1";
const create_line = "POST " ++ fixtures.escaped ++ "?uploads= HTTP/1.1";
const part_line = "PUT " ++ fixtures.escaped ++ "?partNumber=1&uploadId=a%2Fb%2B%3D12 HTTP/1.1";
const complete_line = "POST " ++ fixtures.escaped ++ "?uploadId=a%2Fb%2B%3D12 HTTP/1.1";
const abort_line = "DELETE " ++ fixtures.escaped ++ "?uploadId=a%2Fb%2B%3D12 HTTP/1.1";
const create_xml = "<InitiateMultipartUploadResult><UploadId>a/b+=12</UploadId></InitiateMultipartUploadResult>";
const completion_xml = "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>&quot;part&quot;</ETag></Part></CompleteMultipartUpload>";
const slow_down = response("503 Unavailable", "<Error><Code>SlowDown</Code></Error>");
const part_success = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nETag: \"part\"\r\n\r\n";

test "s3: worker retries a buffered multipart part, completes, then aborts a separate upload" {
    var harness: Harness = .{};
    const part: peer.ExpectedRequest = .{ .line = part_line, .fields = &signed, .body = "part bytes" };
    const create: peer.ExpectedRequest = .{ .line = create_line, .fields = &signed };
    const checks = [_]peer.ExpectedRequest{ create, part, part, .{ .line = complete_line, .fields = &signed, .body = completion_xml }, create, .{ .line = abort_line, .fields = &signed } };
    try start(&harness, &.{
        response("200 OK", create_xml),                                                                                    slow_down,                      part_success,
        response("200 OK", " \n<CompleteMultipartUploadResult><ETag>\"result-1\"</ETag></CompleteMultipartUploadResult>"), response("200 OK", create_xml), deleted,
    }, .{ .checks = &checks });
    defer stop(&harness);
    const worker = &harness.worker;
    var created: runner.Capture = .{};
    const start_request: s3.Request = .{ .create_multipart_upload = object };
    const initial = try runner.run(worker, start_request, &created);
    try testing.expectEqualStrings(fixtures.upload.id, initial.outcome.upload_id);
    const upload: s3.Upload = .{ .object = object, .id = initial.outcome.upload_id };
    var output: runner.Capture = .{};
    const uploaded = try runner.run(worker, .{ .upload_part = .{
        .upload = upload,
        .number = 1,
        .body = .{ .bytes = "part bytes" },
    } }, &output);
    try testing.expectEqual(2, uploaded.attempts);
    try testing.expectEqual(2 * "part bytes".len, uploaded.bytes_sent);
    try testing.expectEqualStrings("\"part\"", uploaded.outcome.object.etag);
    var completion: runner.Capture = .{};
    var buffer: [512]u8 = undefined;
    const result = try runner.run(worker, .{ .complete_multipart_upload = .{
        .upload = upload,
        .parts = &.{.{ .number = 1, .etag = uploaded.outcome.object.etag }},
        .buffer = &buffer,
    } }, &completion);
    try testing.expectEqualStrings("\"result-1\"", result.outcome.object.etag);
    const next = try runner.run(worker, start_request, &created);
    const aborted = try runner.run(worker, .{ .abort_multipart_upload = .{ .object = object, .id = next.outcome.upload_id } }, &output);
    try testing.expect(aborted.outcome == .done);
}

test "s3: worker signs copy and page requests and rejects an embedded success error" {
    var harness: Harness = .{};
    const copied = response("200 OK", "<CopyObjectResult><ETag>copy-etag</ETag></CopyObjectResult>");
    const conflict = response("200 OK", "<Error><Code>InternalError</Code></Error>");
    const page1 = response("200 OK", "<ListBucketResult><Contents><Key>a</Key><Size>0</Size></Contents><IsTruncated>true</IsTruncated><NextContinuationToken>+/=</NextContinuationToken></ListBucketResult>");
    const page2 = response("200 OK", "<ListBucketResult><Contents><Key>b</Key><Size>8</Size></Contents><IsTruncated>false</IsTruncated></ListBucketResult>");
    const copy: peer.ExpectedRequest = .{ .line = "PUT /archive/item HTTP/1.1", .fields = &.{ auth, "\r\nx-amz-copy-source: " ++ fixtures.escaped ++ "\r\n" } };
    try start(&harness, &.{ copied, conflict, page1, page2 }, .{ .checks = &.{
        copy,                                                                                       copy, .{ .line = "GET /documents?list-type=2&max-keys=1 HTTP/1.1" },
        .{ .line = "GET /documents?continuation-token=%2B%2F%3D&list-type=2&max-keys=1 HTTP/1.1" },
    } });
    defer stop(&harness);
    const worker = &harness.worker;
    var output: runner.Capture = .{};
    const request: s3.Request = .{ .copy_object = .{ .source = object, .destination = .{ .bucket = "archive", .key = "item" } } };
    try testing.expectEqualStrings("copy-etag", (try runner.run(worker, request, &output)).outcome.object.etag);
    const embedded = try runner.run(worker, request, &output);
    try testing.expectEqual(error.InternalError, embedded.outcome.failure);
    try testing.expectEqual(1, embedded.attempts);
    var text: [128]u8 = undefined;
    var second: [128]u8 = undefined;
    var entries: [1]s3.xml.Entry = undefined;
    var list: s3.Request = .{ .list_objects_v2 = .{ .bucket = object.bucket, .max_keys = 1, .entries = &entries, .text = &text } };
    const first = (try runner.run(worker, list, &output)).outcome.page;
    try testing.expectEqualStrings("a", first.entries[0].key);
    list.list_objects_v2.continuation_token = first.next_continuation_token;
    list.list_objects_v2.text = &second;
    const final = (try runner.run(worker, list, &output)).outcome.page;
    try testing.expectEqualStrings("b", final.entries[0].key);
    try testing.expect(!final.is_truncated);
}

test "s3: worker streams a large upload and download outside the buffered HTTP limit" {
    var payload: [81921]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i);
    var wire: [82500]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&wire, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ payload.len, &payload });
    var harness: Harness = .{};
    const put: peer.ExpectedRequest = .{ .line = put_line, .body = &payload, .fields = &.{ auth, "\r\nx-amz-content-sha256: UNSIGNED-PAYLOAD\r\n" } };
    try start(&harness, &.{ part_success, bytes, empty }, .{ .checks = &.{ put, .{ .line = get_line, .fields = &signed }, .{ .line = put_line, .fields = &signed, .body = "abc" } } });
    defer stop(&harness);
    var source: peer.Transfer = .{ .bytes = &payload };
    var sink: peer.Transfer = .{ .bytes = &payload };
    var output: runner.Capture = .{};
    const sent = try runner.run(&harness.worker, .{ .put_object = .{ .object = object, .body = .{ .producer = source.source() } } }, &output);
    try testing.expect(sent.outcome == .object);
    try testing.expectEqual(payload.len, sent.bytes_sent);
    try testing.expect(!source.dirty);
    try testing.expect(source.calls > 1);
    const got = try runner.run(&harness.worker, .{ .get_object = .{ .object = object, .destination = .{ .sink = sink.sink() } } }, &output);
    try testing.expect(got.outcome == .object);
    try testing.expectEqual(payload.len, got.bytes_received);
    try testing.expectEqual(payload.len, sink.offset);
    try testing.expect(sink.calls > 1);
    const buffered = try runner.run(&harness.worker, .{ .put_object = .{ .object = object, .body = .{ .bytes = "abc" } } }, &output);
    try testing.expect(buffered.outcome == .object);
    try testing.expectEqual(3, buffered.bytes_sent);
}

test "s3: worker rejects an early acknowledgement of a buffered upload" {
    // The peer reads only the head. Exceed the send window so the body cannot drain.
    const bytes = try testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer testing.allocator.free(bytes);
    @memset(bytes, 'x');
    const put: s3.Put = .{ .object = object, .body = .{ .bytes = bytes } };
    const early: peer.ExpectedRequest = .{ .line = put_line, .hold_ms = 1000 };
    for ([_][]const u8{ empty, response("403 Forbidden", "denied") }, 0..) |wire, index| {
        var harness: Harness = .{};
        try start(&harness, &.{wire}, .{ .checks = &.{early} });
        defer stop(&harness);
        var output: runner.Capture = .{};
        const result = try runner.run(&harness.worker, .{ .put_object = put }, &output);
        try testing.expect(result.bytes_sent < bytes.len);
        try testing.expect(result.outcome == .failure);
        try testing.expectEqual(if (index == 0) @as(s3.Failure, error.InvalidResponse) else error.AccessDenied, result.outcome.failure);
        try testing.expectEqual(1, result.attempts);
    }
}

test "s3: worker maps errors without forwarding redirects, XML or tokens to the GET sink" {
    const denied = response("403 Forbidden", "<Error><Code>AccessDenied</Code><Message>synthetic-private</Message><RequestId>req-403</RequestId></Error>");
    const conflict = response("409 Conflict", "<Error><Code>BucketAlreadyExists</Code></Error>");
    const moved = "HTTP/1.1 307 Redirect\r\nLocation: https://elsewhere.invalid/object\r\nContent-Length: 0\r\n\r\n";
    const pause = "HTTP/1.1 429 Throttled\r\nRetry-After: 600\r\nContent-Length: 0\r\n\r\n";
    var harness: Harness = .{};
    try start(&harness, &.{ denied, conflict, moved, pause, ok ++ "abc" }, .{});
    defer stop(&harness);
    var sink: peer.Transfer = .{ .bytes = "abc" };
    const get: s3.Request = .{ .get_object = .{ .object = object, .destination = .{ .sink = sink.sink() } } };
    var output: runner.Capture = .{};
    const reasons = [_]s3.Failure{ error.AccessDenied, error.Conflict, error.Redirect, error.Throttled };
    for (reasons, [_]u16{ 403, 409, 307, 429 }) |reason, status| {
        const result = try runner.run(&harness.worker, get, &output);
        try testing.expectEqual(reason, result.outcome.failure);
        try testing.expectEqual(status, result.status);
        if (status == 403) try testing.expectEqualStrings("req-403", result.request_id);
        try testing.expectEqual(1, result.attempts);
        try testing.expectEqual(0, sink.calls);
    }
    try testing.expect((try runner.run(&harness.worker, get, &output)).outcome == .object);
    try testing.expectEqual(3, sink.offset);
}

test "s3: worker distinguishes retry overhead from the successfully delivered body" {
    var harness: Harness = .{};
    try start(&harness, &.{ slow_down, ok ++ "abc" }, .{});
    defer stop(&harness);
    var bytes: [32]u8 = @splat(0);
    var output: runner.Capture = .{};
    const result = try runner.run(&harness.worker, .{ .get_object = .{ .object = object, .destination = .{ .buffer = &bytes } } }, &output);
    try testing.expectEqual(2, result.attempts);
    try testing.expect(result.bytes_received > 3);
    try testing.expectEqual(3, result.delivered_bytes);
    try testing.expectEqualStrings("abc", bytes[0..@intCast(result.delivered_bytes)]);
}

test "s3: worker preserves retry instructions when the error body is interrupted" {
    const partial = "HTTP/1.1 503 Busy\r\nContent-Length: 400\r\nRetry-After: 600\r\n" ++
        "x-amz-request-id: busy-1\r\n\r\n<Error>";
    var harness: Harness = .{};
    try start(&harness, &.{ partial, ok ++ "abc" }, .{});
    defer stop(&harness);
    var bytes: [3]u8 = @splat(0);
    var output: runner.Capture = .{};
    const get: s3.Get = .{ .object = object, .destination = .{ .buffer = &bytes } };
    const result = try runner.run(&harness.worker, .{ .get_object = get }, &output);
    try testing.expectEqual(1, result.attempts);
    try testing.expectEqual(503, result.status);
    try testing.expectEqual(error.ServiceUnavailable, result.outcome.failure);
    try testing.expectEqualStrings("busy-1", result.request_id);
    try testing.expectEqual(7, result.bytes_received);
    try testing.expectEqual(0, result.delivered_bytes);
    try testing.expect(std.mem.allEqual(u8, &bytes, 0));
}

test "s3: worker counts decoded retry bytes and ignores incomplete XML" {
    // A complete-looking envelope is untrusted until HTTP framing is complete.
    const prefix = "<Error><Code>AccessDenied</Code></Error>";
    const partial = "HTTP/1.1 503 Busy\r\nContent-Length: 400\r\n\r\n" ++ prefix;
    const denied = "HTTP/1.1 403 Forbidden\r\nContent-Length: 50\r\nx-amz-request-id: synthetic-private\r\n\r\nx";
    var harness: Harness = .{};
    try start(&harness, &.{ partial, ok ++ "abc", denied, ok ++ "def" }, .{});
    defer stop(&harness);
    var bytes: [3]u8 = undefined;
    var output: runner.Capture = .{};
    const get: s3.Request = .{ .get_object = .{ .object = object, .destination = .{ .buffer = &bytes } } };
    const result = try runner.run(&harness.worker, get, &output);
    try testing.expectEqual(2, result.attempts);
    try testing.expect(result.outcome == .object);
    try testing.expectEqual(prefix.len + 3, result.bytes_received);
    try testing.expectEqual(3, result.delivered_bytes);
    try testing.expectEqualStrings("abc", &bytes);
    const rejected = try runner.run(&harness.worker, get, &output);
    try testing.expectEqual(1, rejected.attempts);
    try testing.expectEqual(403, rejected.status);
    try testing.expectEqual(error.AccessDenied, rejected.outcome.failure);
    try testing.expectEqual(0, rejected.request_id.len);
    try testing.expectEqual(1, rejected.bytes_received);
}

test "s3: worker never replays a truncated transfer, failed sink or consumed producer" {
    var harness: Harness = .{};
    const check: peer.ExpectedRequest = .{ .line = get_line };
    const producer: peer.ExpectedRequest = .{ .line = part_line, .body = "abc", .fields = &.{ "\r\nx-amz-content-sha256: UNSIGNED-PAYLOAD\r\n", auth } };
    try start(&harness, &.{ ok ++ "ab", ok ++ "abc", ok ++ "abc", unavailable }, .{ .checks = &.{ check, check, check, producer } });
    defer stop(&harness);
    var output: runner.Capture = .{};
    var sink: peer.Transfer = .{ .bytes = "abc" };
    const get: s3.Request = .{ .get_object = .{ .object = object, .destination = .{ .sink = sink.sink() } } };
    const truncated = try runner.run(&harness.worker, get, &output);
    try testing.expectEqual(error.Closed, truncated.outcome.failure);
    try testing.expectEqual(200, truncated.status);
    try testing.expectEqual(2, truncated.bytes_received);
    try testing.expectEqual(1, truncated.attempts);
    try testing.expectEqual(2, sink.offset);
    sink.fail = true;
    const failed = try runner.run(&harness.worker, get, &output);
    try testing.expectEqual(error.SinkFailed, failed.outcome.failure);
    try testing.expectEqual(1, failed.attempts);
    var small: [2]u8 = @splat(0);
    const full = try runner.run(&harness.worker, .{ .get_object = .{ .object = object, .destination = .{ .buffer = &small } } }, &output);
    try testing.expectEqual(error.BufferTooSmall, full.outcome.failure);
    try testing.expectEqual(0, full.bytes_received);
    var source: peer.Transfer = .{ .bytes = "abc" };
    const result = try runner.run(&harness.worker, .{ .upload_part = .{
        .upload = fixtures.upload,
        .number = 1,
        .body = .{ .producer = source.source() },
    } }, &output);
    try testing.expectEqual(error.ServiceUnavailable, result.outcome.failure);
    try testing.expectEqual(1, result.attempts);
    try testing.expectEqual(1, source.calls);
}

test "s3: worker reports a failed source exactly once" {
    var harness: Harness = .{};
    try start(&harness, &.{empty}, .{ .checks = &.{.{ .line = put_line, .body = "abc" }} });
    defer stop(&harness);
    var output: runner.Capture = .{};
    var source: peer.Transfer = .{ .bytes = "abc", .fail = true };
    const result = try runner.run(&harness.worker, .{ .put_object = .{ .object = object, .body = .{ .producer = source.source() } } }, &output);
    try testing.expectEqual(error.SourceFailed, result.outcome.failure);
    try testing.expectEqual(1, result.attempts);
    try testing.expectEqual(1, source.calls);
}

test "s3: worker accepts the longest configured deadlines on every loop backend" {
    const longest = std.math.maxInt(u32);
    var harness: Harness = .{};
    try start(&harness, &.{ok}, .{
        .connect_timeout_ms = longest,
        .request_timeout_ms = longest,
        .retry = .{ .deadline_ms = longest },
    });
    defer stop(&harness);
    var output: runner.Capture = .{};
    const result = try runner.run(&harness.worker, head, &output);
    try testing.expectEqual(200, result.status);
    try testing.expect(result.outcome == .object);
}

test "s3: worker bounds slow bodies by the attempt timeout and total deadline" {
    for ([_]bool{ false, true }) |deadline_first| {
        var harness: Harness = .{};
        try start(&harness, &.{ok ++ "ab"}, .{
            .checks = &.{.{ .line = get_line, .hold_ms = 4000 }},
            .retry = .{ .deadline_ms = if (deadline_first) 500 else 6000 },
            .request_timeout_ms = if (deadline_first) 5000 else 500,
        });
        defer stop(&harness);
        var sink: peer.Transfer = .{ .bytes = "abc" };
        var output: runner.Capture = .{};
        const result = try runner.run(&harness.worker, .{ .get_object = .{ .object = object, .destination = .{ .sink = sink.sink() } } }, &output);
        const expected: s3.Failure = if (deadline_first) error.DeadlineExceeded else error.Timeout;
        try testing.expectEqual(expected, result.outcome.failure);
        try testing.expectEqual(1, result.attempts);
        try testing.expectEqual(2, sink.offset);
    }
}

fn cancel_from_sink(context: *anyopaque, _: []const u8) error{SinkFailed}!void {
    const service: *s3.S3 = @ptrCast(@alignCast(context));
    if (!s3.cancel(service)) return error.SinkFailed;
}

test "s3: worker keeps validated headers when the GET sink cancels" {
    var harness: Harness = .{};
    try start(&harness, &.{ok ++ "ab"}, .{});
    defer stop(&harness);
    const worker = &harness.worker;
    var output: runner.Capture = .{};
    const result = try runner.run(worker, .{ .get_object = .{
        .object = object,
        .destination = .{ .sink = .{ .context = &worker.service, .write = cancel_from_sink, .limit = 3 } },
    } }, &output);
    try testing.expectEqual(error.Canceled, result.outcome.failure);
    try testing.expectEqual(200, result.status);
    try testing.expectEqualStrings("request-1", result.request_id);
    try testing.expectEqual(2, result.delivered_bytes);
    try testing.expectEqual(2, result.bytes_received);
    try testing.expectEqual(1, result.attempts);
}

const busy = "HTTP/1.1 503 Busy\r\nRetry-After: 4\r\nContent-Length: 0\r\nx-amz-request-id: busy-2\r\n\r\n";

test "s3: worker cancels a parked retry without opening another socket" {
    var harness: Harness = .{};
    try start(&harness, &.{busy}, .{});
    defer stop(&harness);
    const worker = &harness.worker;
    var output: runner.Capture = .{};
    try s3.submit(&worker.service, head, .{ .context = &output, .callback = runner.capture });
    while (worker.service.connection.is_active()) try worker.loop.xev_loop.run(.once);
    try testing.expectEqual(0, output.calls);
    worker.modules.stop(&worker.context);
    try testing.expectEqual(1, output.calls);
    try testing.expectEqual(error.Canceled, output.result.outcome.failure);
    try testing.expectEqual(1, output.result.attempts);
    try testing.expectEqual(503, output.result.status);
    try testing.expectEqualStrings("busy-2", output.result.request_id);
    try testing.expect(!s3.cancel(&worker.service));
    try testing.expect(worker.scheduler.wheel.next_deadline() == null);
}

test "s3: worker keeps validated headers when a parked retry misses its deadline" {
    var harness: Harness = .{};
    try start(&harness, &.{busy}, .{});
    defer stop(&harness);
    const worker = &harness.worker;
    worker.scheduler.loop = null;
    var output: runner.Capture = .{};
    try s3.submit(&worker.service, head, .{ .context = &output, .callback = runner.capture });
    while (worker.service.connection.is_active()) try worker.loop.xev_loop.run(.once);
    try testing.expectEqual(0, output.calls);
    worker.service.pending.?.deadline_ms = 0;
    worker.scheduler.wheel.advance(worker.service.timer.deadline_ms);
    try testing.expectEqual(1, output.calls);
    try testing.expectEqual(error.DeadlineExceeded, output.result.outcome.failure);
    try testing.expectEqual(1, output.result.attempts);
    try testing.expectEqual(503, output.result.status);
    try testing.expectEqualStrings("busy-2", output.result.request_id);
    try testing.expect(worker.scheduler.wheel.next_deadline() == null);
}

test "s3: worker releases a parked retry when its scheduler fails" {
    for ([_]bool{ false, true }) |expired| {
        var harness: Harness = .{};
        try start(&harness, &.{ busy, ok }, .{});
        defer stop(&harness);
        const worker = &harness.worker;
        // Inject the driver's terminal callback without arming a second real tick.
        worker.scheduler.loop = null;
        var output: runner.Capture = .{};
        try s3.submit(&worker.service, head, .{ .context = &output, .callback = runner.capture });
        while (worker.service.connection.is_active()) try worker.loop.xev_loop.run(.once);
        try testing.expectEqual(0, output.calls);
        try testing.expect(worker.scheduler.wheel.next_deadline() != null);
        if (expired) worker.service.pending.?.deadline_ms = 0;
        worker.scheduler.record_tick_error(error.Unexpected);
        try testing.expectEqual(1, output.calls);
        const expected: s3.Failure = if (expired) error.DeadlineExceeded else error.ServiceUnavailable;
        try testing.expectEqual(expected, output.result.outcome.failure);
        try testing.expectEqual(1, output.result.attempts);
        try testing.expectEqual(503, output.result.status);
        try testing.expectEqualStrings("busy-2", output.result.request_id);
        try testing.expect(worker.scheduler.wheel.next_deadline() == null);
        try testing.expect(!s3.cancel(&worker.service));
        worker.scheduler.record_tick_error(error.Unexpected);
        try testing.expectEqual(1, output.calls);
        const next = try runner.run(worker, head, &output);
        try testing.expect(next.outcome == .object);
        worker.modules.stop(&worker.context);
        try testing.expectEqual(1, output.calls);
    }
}

const Chain = struct {
    service: *s3.S3,
    received: u8 = 0,
    accepted: bool = true,
    clean: bool = true,
    drained: bool = true,
};

fn on_head(context: *anyopaque, result: s3.Result) void {
    const chain: *Chain = @ptrCast(@alignCast(context));
    const service = chain.service;
    chain.received += 1;
    if (result.outcome != .object or result.attempts != 1) chain.accepted = false;
    if (service.connection.timer_completion.state() != .dead) chain.drained = false;
    if (!std.mem.allEqual(u8, std.mem.asBytes(&service.signed), 0)) chain.clean = false;
    if (!std.mem.allEqual(u8, &service.connection.request_head, 0)) chain.clean = false;
    if (chain.received == 4 or !chain.accepted or !chain.drained) return;
    s3.submit(service, head, .{ .context = chain, .callback = on_head }) catch {
        chain.accepted = false;
    };
}

test "s3: worker reuses exhausted caller storage and clears signatures before chaining callbacks" {
    try testing.expect(@sizeOf(s3.S3) < 160 * 1024);
    var slab: [@sizeOf(Harness)]u8 align(@alignOf(Harness)) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&slab);
    const harness = try fixed.allocator().create(Harness);
    harness.* = .{};
    try testing.expectError(error.OutOfMemory, fixed.allocator().alloc(u8, 1));
    try start(harness, &.{ ok, ok, ok, ok }, .{});
    defer stop(harness);
    var chain: Chain = .{ .service = &harness.worker.service };
    try s3.submit(chain.service, head, .{ .context = &chain, .callback = on_head });
    while (chain.received < 4 and chain.accepted and chain.drained) try harness.worker.loop.xev_loop.run(.once);
    try testing.expect(chain.drained);
    try testing.expectEqual(4, chain.received);
    try testing.expect(chain.accepted);
    try testing.expect(chain.clean);
    try testing.expect(!chain.service.connection.is_active());
    try testing.expect(!s3.cancel(chain.service));
    try testing.expectEqual(slab.len, fixed.end_index);
}

fn fill_entropy(_: ?*anyopaque, output: []u8) error{EntropyFailed}!void {
    @memset(output, 0x42);
}

test "s3: worker counts one logical operation and excludes object data from diagnostics" {
    const options = @import("module_options");
    if (!options.metrics or !options.trace) return;
    const trace = uz.trace;
    var metrics: uz.metrics.Registry = .{};
    var slots: [1]trace.Slot = @splat(.{});
    var spans: [2]trace.Span = undefined;
    var tracer: trace.Worker = .{ .slots = &slots, .queue = .{ .storage = &spans }, .entropy = .{ .fill = fill_entropy } };
    var harness: Harness = .{};
    try start(&harness, &.{ unavailable, response("200 OK", "private-body") }, .{});
    defer stop(&harness);
    const worker = &harness.worker;
    var bytes: [32]u8 = undefined;
    var output: runner.Capture = .{};
    const get: s3.Get = .{ .object = object, .destination = .{ .buffer = &bytes } };
    try s3.submit(&worker.service, .{ .get_object = get }, .{
        .context = &output,
        .callback = runner.capture,
        .diagnostics = .{ .metrics = &metrics, .tracer = &tracer },
    });
    try testing.expectEqual(1, uz.metrics.diagnostics(&metrics, .s3).active);
    try runner.drive(worker, &output);
    try testing.expectEqual(0, uz.metrics.diagnostics(&metrics, .s3).active);
    try testing.expectEqual(1, uz.metrics.get(&metrics, .s3_calls));
    try testing.expectEqual(0, uz.metrics.get(&metrics, .s3_errors));
    try testing.expectEqual(2, uz.metrics.get(&metrics, .client_calls));
    var scrape: [uz.metrics.render_capacity]u8 = undefined;
    const text = try uz.metrics.render(&metrics, .prometheus, null, &scrape);
    try testing.expect(std.mem.find(u8, text, "uwz_s3_retries_total 1\n") != null);
    try testing.expect(std.mem.find(u8, text, "uwz_s3_bytes_received_total 12\n") != null);
    for ([_][]const u8{ "synthetic-", "private-body", object.bucket, object.key, "authorization" }) |sensitive| {
        try testing.expect(std.mem.find(u8, text, sensitive) == null);
    }
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&tracer.queue, &span));
    try testing.expectEqualStrings("s3.GetObject", span.name[0..span.name_len]);
    try testing.expectEqual(.ok, span.status);
    try testing.expectEqual(5, span.attribute_count);
    for (span.attributes[0..span.attribute_count]) |attribute| {
        try testing.expect(attribute.integer != null);
        try testing.expectEqual(0, attribute.value_len);
    }
    try testing.expectEqual(0, trace.pending(&tracer.queue));
}

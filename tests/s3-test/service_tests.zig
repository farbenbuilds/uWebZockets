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
    authority: []const u8 = "localhost",
    retry: s3.RetryPolicy = .{ .max_attempts = 3, .initial_delay_ms = 5, .max_delay_ms = 20, .deadline_ms = 6000 },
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
    } });
    errdefer peer.stop_peer(&harness.server);
    harness.endpoints[0].port = harness.server.listener.socket.address.getPort();
    harness.endpoints[0].authority = options.authority;
    var config = fixtures.config;
    config.endpoint = harness.endpoints[0];
    config.allowlist = &harness.endpoints;
    config.ca_path = path;
    config.retry = options.retry;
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

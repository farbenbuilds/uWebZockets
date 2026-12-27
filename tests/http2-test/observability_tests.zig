//! Exercise the stream lifecycle through the same frame and profile fixtures as HTTP/2.
const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const options = @import("module_options");
const fixture = @import("http2_server_tests.zig");
const Session = fixture.TestSession;
const receive = fixture.profile_receive_frame;
const Callbacks = support.http2_server.Callbacks;
const observe = support.observe_http;
const metrics = support.metrics;
const logging = support.public_api.logging;
const trace = support.public_api.trace;

/// Worker-local counters and bounded access lines with no I/O sink.
const Observations = struct {
    lines: [8]logging.Line = undefined,
    ring: logging.Ring = undefined,
    registry: metrics.Registry = .{},
    worker: observe.Worker = undefined,
};

fn initialize(
    session: *Session,
    events: *Observations,
    callbacks: Callbacks,
    settings: []const u8,
) !Callbacks {
    try logging.init(&events.ring, &events.lines, .{});
    events.worker = .{
        .io = testing.io,
        .registry = &events.registry,
        .access_log = &events.ring,
    };
    var observed = callbacks;
    observed.observer = &events.worker;
    observed.peer_ip = "192.0.2.1";
    try session.receive(support.http2.client_preface, observed);
    try receive(session, observed, .settings, 0, 0, settings);
    return observed;
}

fn expect_counts(events: *Observations, streams: u64, active: u64) !void {
    if (!options.metrics) return;
    try testing.expectEqual(streams, events.registry.get(.http_requests));
    try testing.expectEqual(streams, metrics.get(&events.registry, .http2_streams));
    try testing.expectEqual(active, metrics.get(&events.registry, .http2_streams_active));
}

fn expect_line(events: *Observations, path: []const u8, status: u16, bytes: u64) !void {
    var line: logging.Line = undefined;
    const text = logging.read(&events.ring, &line) orelse return error.MissingAccessLine;
    var scratch: [128]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &scratch,
        "\"path\":\"{s}\",\"status\":{d},\"bytes_sent\":{d},",
        .{ path, status, bytes },
    );
    try testing.expect(std.mem.find(u8, text, expected) != null);
    try testing.expect(std.mem.find(u8, text, "\"client_ip\":\"192.0.2.1\"") != null);
}

fn expect_empty(events: *Observations) !void {
    var line: logging.Line = undefined;
    try testing.expect(logging.read(&events.ring, &line) == null);
    try testing.expectEqual(0, logging.dropped(&events.ring));
}

const get_a = "\x82\x86\x04\x02/a";
const head_b = "\x02\x04HEAD\x86\x04\x02/b";
const post_c = "\x83\x86\x04\x02/c";
const ordinary_connect = "\x02\x07CONNECT\x01\x0fprivate.invalid\x0f\x08\x06secret";
const cancelled = "\x00\x00\x00\x08";

test "http2 observation counts only committed DATA while a parallel HEAD completes" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{ .behavior = .block_data };
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), &.{ 0, 4, 0, 0, 0, 2 });
    try receive(&session, callbacks, .headers, 5, 1, get_a);
    try receive(&session, callbacks, .headers, 5, 3, head_b);
    try expect_counts(&events, 2, 2);
    try session.send_response(1, "201 Created", "", "hello", callbacks);
    try expect_empty(&events);
    try session.send_response(3, "200 OK", "", "suppressed", callbacks);
    try expect_line(&events, "/b", 200, 0);
    try expect_counts(&events, 2, 1);
    flow.behavior = .accept;
    try session.flush_pending(callbacks);
    try expect_empty(&events);
    try receive(&session, callbacks, .window_update, 0, 1, &.{ 0, 0, 0, 3 });
    try session.flush_pending(callbacks);
    try expect_line(&events, "/a", 201, 5);
    try expect_counts(&events, 2, 0);
    try expect_empty(&events);
}

test "http2 observation aborts before dispatch, during queued HEADERS and on transport close" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    try receive(&session, callbacks, .headers, 4, 1, post_c);
    try expect_counts(&events, 1, 1);
    try testing.expectEqual(0, flow.dispatch_count);
    try receive(&session, callbacks, .rst_stream, 0, 1, cancelled);
    try expect_line(&events, "/c", 499, 0);
    try receive(&session, callbacks, .headers, 5, 3, get_a);
    flow.write_capacity = 0;
    try session.send_response(3, "200 OK", "", "uncommitted", callbacks);
    try session.reset_stream(3, .cancel, callbacks);
    try expect_line(&events, "/a", 499, 0);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try receive(&session, callbacks, .headers, 5, 5, get_a);
    try session.begin_response(5, "202 Accepted", "", callbacks);
    try session.write_response_data(5, "abc", callbacks);
    session.abort_observations(callbacks.peer_ip);
    session.abort_observations(callbacks.peer_ip);
    try session.reset();
    try expect_line(&events, "/a", 202, 3);
    try expect_empty(&events);
    try expect_counts(&events, 3, 0);
}

test "http2 graceful drain records only the admitted request after its body finishes" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    try receive(&session, callbacks, .headers, 4, 1, post_c);
    try session.begin_drain(callbacks);
    try receive(&session, callbacks, .headers, 5, 3, get_a);
    try expect_counts(&events, 1, 1);
    try expect_empty(&events);
    try receive(&session, callbacks, .data, 1, 1, "request");
    try testing.expectEqual(1, flow.dispatch_count);
    try session.send_response(1, "200 OK", "", "ok", callbacks);
    try expect_line(&events, "/c", 200, 2);
    try expect_counts(&events, 1, 0);
    try expect_empty(&events);
    try testing.expect(session.drain_complete());
}

test "http2 observation drains active streams on fatal GOAWAY and session reuse" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    try receive(&session, callbacks, .headers, 4, 1, post_c);
    try receive(&session, callbacks, .ping, 0, 0, "invalid");
    try testing.expect(session.closed);
    try expect_line(&events, "/c", 499, 0);
    try expect_counts(&events, 1, 0);
    try session.reset();
    try session.receive(support.http2.client_preface, callbacks);
    try receive(&session, callbacks, .settings, 0, 0, "");
    try receive(&session, callbacks, .headers, 4, 1, post_c);
    try expect_counts(&events, 2, 1);
    try session.reset();
    try expect_counts(&events, 2, 0);
    var line: logging.Line = undefined;
    const text = logging.read(&events.ring, &line) orelse return error.MissingAccessLine;
    try testing.expect(std.mem.find(u8, text, "\"status\":499") != null);
    try expect_empty(&events);
}

test "http2 observation waits for streaming END_STREAM and commits file HEAD once" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    try receive(&session, callbacks, .headers, 5, 1, get_a);
    try session.begin_response(1, "206 Partial Content", "", callbacks);
    flow.behavior = .block_data;
    try testing.expectError(error.WouldBlock, session.write_response_data(1, "chunk", callbacks));
    flow.behavior = .accept;
    try session.write_response_data(1, "chunk", callbacks);
    flow.behavior = .block_data;
    try session.finish_response(1, callbacks);
    try expect_empty(&events);
    flow.behavior = .accept;
    try session.flush_pending(callbacks);
    try expect_line(&events, "/a", 206, 5);
    try receive(&session, callbacks, .headers, 5, 3, head_b);
    try session.begin_file_response(3, "200 OK", "", 4096, callbacks);
    try expect_line(&events, "/b", 200, 0);
    try expect_counts(&events, 2, 0);
    try expect_empty(&events);
}

test "http2 observation keeps profile status across blocked trailers and deferred close" {
    var bundle: fixture.ProfileBundle = .{};
    var session = try Session.init(bundle.storage());
    var probe: fixture.ProfileProbe = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, probe.callbacks(), "");
    var scratch: [128]u8 = undefined;
    const block = try fixture.profile_request_block(&scratch);
    try receive(&session, callbacks, .headers, 5, 1, block);
    const stream = probe.token.?;
    try testing.expectEqual(3, try stream.write("abc"));
    probe.flow.write_capacity = 0;
    try testing.expectError(error.WouldBlock, stream.finish(&.{}));
    try expect_empty(&events);
    probe.flow.write_capacity = 4096;
    probe.terminal_on_writable = true;
    try session.pump_profiles(callbacks);
    try expect_line(&events, "/profile", 200, 3);
    probe.terminal_at_open = true;
    try receive(&session, callbacks, .headers, 4, 3, block);
    try expect_line(&events, "/profile", 200, 0);
    try receive(&session, callbacks, .data, 1, 3, "");
    try testing.expectError(error.StreamClosed, stream.write("late"));
    try expect_counts(&events, 2, 0);
    probe.terminal_at_open = false;
    try receive(&session, callbacks, .headers, 4, 5, block);
    session.close_profiles();
    try expect_line(&events, "/profile", 200, 0);
    try expect_counts(&events, 3, 0);
    try expect_empty(&events);
}

test "http2 observation ends an extended CONNECT on acceptance before tunnel DATA" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    var scratch: [128]u8 = undefined;
    const block = try fixture.connect_ws_header_block(&scratch, &.{"13"}, &.{});
    try receive(&session, callbacks, .headers, 4, 1, block);
    try session.begin_response(1, "200 OK", "", callbacks);
    try expect_line(&events, "/chat", 200, 0);
    try session.write_response_data(1, "tunnel", callbacks);
    try session.reset_stream(1, .cancel, callbacks);
    try expect_counts(&events, 1, 0);
    try expect_empty(&events);
}

test "http2 observation records an ordinary CONNECT refusal after queued HEADERS commit" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    flow.write_capacity = 0;
    try receive(&session, callbacks, .headers, 5, 1, ordinary_connect);
    try expect_counts(&events, 1, 1);
    try expect_empty(&events);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.flush_pending(callbacks);
    try expect_counts(&events, 1, 0);
    if (options.metrics) try testing.expectEqual(1, events.registry.responses[4]);
    var line: logging.Line = undefined;
    const text = logging.read(&events.ring, &line) orelse return error.MissingAccessLine;
    try testing.expect(std.mem.find(u8, text, "\"method\":\"CONNECT\",\"path\":\"\",\"status\":501,\"bytes_sent\":24,") != null);
    try testing.expect(std.mem.find(u8, text, "private.invalid") == null);
    try testing.expect(std.mem.find(u8, text, "secret") == null);
    try testing.expectEqual(0, flow.dispatch_count);
    try expect_empty(&events);
}

test "http2 observation aborts ordinary CONNECT before HEADERS on reset or transport close" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    flow.write_capacity = 0;
    try receive(&session, callbacks, .headers, 5, 1, ordinary_connect);
    try receive(&session, callbacks, .rst_stream, 0, 1, cancelled);
    try expect_line(&events, "", 499, 0);
    try receive(&session, callbacks, .headers, 5, 3, ordinary_connect);
    session.abort_observations(callbacks.peer_ip);
    try session.reset();
    try expect_line(&events, "", 499, 0);
    try expect_counts(&events, 2, 0);
    try expect_empty(&events);
}

fn entropy(_: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    @memset(bytes, 0x33);
}

test "http2 observation emits one failed server span for an ordinary CONNECT refusal" {
    if (!options.trace) return;
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    var slots: [1]trace.Slot = @splat(.{});
    var spans: [1]trace.Span = undefined;
    var tracer = trace.Worker{
        .slots = &slots,
        .queue = .{ .storage = &spans },
        .entropy = .{ .fill = entropy },
    };
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    events.worker.tracer = &tracer;
    const block = ordinary_connect ++ "\x00\x0btraceparent\x37" ++
        "00-11111111111111111111111111111111-2222222222222222-01";
    try receive(&session, callbacks, .headers, 5, 1, block);
    try expect_counts(&events, 1, 0);
    try expect_line(&events, "", 501, "CONNECT is not supported".len);
    try expect_empty(&events);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&tracer.queue, &span));
    try testing.expectEqual(trace.Kind.server, span.kind);
    try testing.expectEqual(trace.Status.failed, span.status);
    try testing.expectEqualStrings("CONNECT", span.name[0..span.name_len]);
    try testing.expectEqual(@as([8]u8, @splat(0x22)), span.parent_span_id.?);
    var status: ?i64 = null;
    var size: ?i64 = null;
    for (span.attributes[0..span.attribute_count]) |*attribute| {
        const key = attribute.key[0..attribute.key_len];
        const value = attribute.value[0..attribute.value_len];
        if (std.mem.eql(u8, key, "http.response.status_code")) status = attribute.integer;
        if (std.mem.eql(u8, key, "http.response.body.size")) size = attribute.integer;
        try testing.expect(std.mem.find(u8, value, "private.invalid") == null);
        try testing.expect(std.mem.find(u8, value, "secret") == null);
    }
    try testing.expectEqual(@as(?i64, 501), status);
    try testing.expectEqual(@as(?i64, "CONNECT is not supported".len), size);
    try testing.expectEqual(0, span.event_count);
    try testing.expect(!trace.pop(&tracer.queue, &span));
    try testing.expectEqual(0, trace.dropped(&tracer));
}

test "http2 observation links the incoming trace before dispatch and closes on peer reset" {
    if (!options.trace) return;
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    var events: Observations = .{};
    var slots: [1]trace.Slot = @splat(.{});
    var spans: [1]trace.Span = undefined;
    var tracer = trace.Worker{
        .slots = &slots,
        .queue = .{ .storage = &spans },
        .entropy = .{ .fill = entropy },
    };
    const callbacks = try initialize(&session, &events, flow.callbacks(), "");
    events.worker.tracer = &tracer;
    const block = post_c ++ "\x00\x0btraceparent\x37" ++
        "00-11111111111111111111111111111111-2222222222222222-01";
    try receive(&session, callbacks, .headers, 4, 1, block);
    const index = session.connection.streams.find(1).?;
    try testing.expect(session.requests[index].trace_span() != null);
    try receive(&session, callbacks, .rst_stream, 0, 1, cancelled);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&tracer.queue, &span));
    try testing.expectEqual(@as([16]u8, @splat(0x11)), span.context.trace_id);
    try testing.expectEqual(@as([8]u8, @splat(0x22)), span.parent_span_id.?);
    try testing.expectEqual(trace.Status.failed, span.status);
    try testing.expectEqual(1, span.event_count);
    try testing.expect(!trace.pop(&tracer.queue, &span));
    try testing.expectEqual(0, trace.dropped(&tracer));
}

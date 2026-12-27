//! RFC 9113 section 6.8 graceful shutdown over a bounded transport.
const std = @import("std");
const testing = std.testing;
const support = @import("test_support");
const fixture = @import("http2_server_tests.zig");
const Session = fixture.TestSession;
const receive = fixture.profile_receive_frame;
const ping_ack = "\x00\x00\x08\x06\x01\x00\x00\x00\x00";
const settings_ack = "\x00\x00\x00\x04\x01\x00\x00\x00\x00";

fn expect_goaway(output: []const u8, last_id: u32, code: support.http2_server.ErrorCode) !void {
    try testing.expect(output.len >= 17);
    const header = try support.http2.FrameHeader.parse(output[0..9]);
    try testing.expectEqual(@backingInt(support.http2.FrameType.goaway), header.frame_type);
    try testing.expectEqual(0, header.flags);
    try testing.expectEqual(0, header.stream_id);
    try testing.expectEqual(8, header.payload_length);
    try testing.expectEqual(last_id, std.mem.readInt(u32, output[9..13], .big));
    try testing.expectEqual(@backingInt(code), std.mem.readInt(u32, output[13..17], .big));
}

test "http2 graceful drain ACK order survives blocked GOAWAY and split transport capacity" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{});
    const callbacks = flow.callbacks();
    try receive(&session, callbacks, .headers, 4, 1, "\x83\x86\x84");
    flow.write_capacity = 0;
    try testing.expectError(error.WouldBlock, session.begin_drain(callbacks));
    try receive(&session, callbacks, .ping, 0, 0, "first123");
    flow.write_capacity = 13;
    try receive(&session, callbacks, .settings, 0, 0, "\x00\x04\x00\x00\xff\xfe");
    try receive(&session, callbacks, .ping, 0, 0, "\xff\x00second");
    try receive(&session, callbacks, .settings, 0, 0, "");
    try receive(&session, callbacks, .ping, 1, 0, "ignoreme");
    try receive(&session, callbacks, .data, 0, 1, "abc");
    try testing.expectEqual(0, flow.output_length);
    try testing.expectEqual(65_532, session.connection.connection_receive_window);
    try testing.expectEqual(65_534, session.connection.streams.send_windows[0]);
    try testing.expect(!session.is_closed());

    // Nine bytes remain after GOAWAY. A later SETTINGS ACK must not jump
    // ahead of the blocked 17-byte PING ACK.
    flow.write_capacity = 26;
    try session.flush_pending(callbacks);
    try testing.expectEqual(17, flow.output_length);
    try expect_goaway(flow.output[0..flow.output_length], 1, .no_error);
    flow.write_capacity = 43;
    try session.flush_pending(callbacks);
    try testing.expectEqualStrings(ping_ack ++ "first123" ++ settings_ack, flow.output[17..flow.output_length]);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.flush_pending(callbacks);
    const replies = ping_ack ++ "first123" ++ settings_ack ++ ping_ack ++ "\xff\x00second" ++ settings_ack;
    try testing.expectEqualStrings(replies, flow.output[17..][0..replies.len]);
    const updates = flow.output[17 + replies.len .. flow.output_length];
    try testing.expectEqual(26, updates.len);
    try testing.expectEqual(1, try fixture.frame_count(updates, .window_update, 0));
    try testing.expectEqual(1, try fixture.frame_count(updates, .window_update, 1));
    try testing.expectEqual(65_535, session.connection.connection_receive_window);
    try receive(&session, callbacks, .data, 1, 1, "");
    try testing.expectEqual(1, flow.dispatch_count);
    try testing.expectEqualStrings("abc", session.requests[0].body);
    try session.send_response(1, "200 OK", "", "done", callbacks);
    try testing.expect(session.drain_complete());
}

test "http2 graceful drain ACK for SETTINGS keeps an otherwise empty session alive" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{});
    const callbacks = flow.callbacks();
    try receive(&session, callbacks, .headers, 4, 1, "\x83\x86\x84");
    flow.write_capacity = 0;
    try testing.expectError(error.WouldBlock, session.begin_drain(callbacks));
    try receive(&session, callbacks, .settings, 0, 0, "");
    try receive(&session, callbacks, .rst_stream, 0, 1, "\x00\x00\x00\x08");
    flow.write_capacity = 17;
    try session.flush_pending(callbacks);
    try expect_goaway(flow.output[0..flow.output_length], 1, .no_error);
    try testing.expect(!session.drain_complete());
    flow.write_capacity = 26;
    try session.begin_drain(callbacks);
    try session.flush_pending(callbacks);
    try testing.expectEqualStrings(settings_ack, flow.output[17..flow.output_length]);
    try testing.expect(session.drain_complete());
}

test "http2 graceful drain ACK backlog blocks smaller tunnel controls without spending credit" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{});
    const callbacks = flow.callbacks();
    var scratch: [128]u8 = undefined;
    const block = try fixture.connect_ws_header_block(&scratch, &.{"13"}, &.{});
    try receive(&session, callbacks, .headers, 4, 1, block);
    try session.begin_response(1, "200 OK", "", callbacks);
    try session.begin_drain(callbacks);
    const offset = flow.output_length;
    flow.write_capacity = offset + 13;
    try receive(&session, callbacks, .ping, 0, 0, "abcdefgh");
    const close = "\x88\x02\x03\xe9";
    try testing.expectError(error.WouldBlock, session.write_response_data(1, close, callbacks));
    try testing.expectEqual(65_535, session.connection.connection_send_window);
    try testing.expectEqual(65_535, session.connection.streams.send_windows[0]);
    try testing.expectEqual(offset, flow.output_length);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.write_response_data(1, close, callbacks);
    const data = "\x00\x00\x04\x00\x00\x00\x00\x00\x01" ++ close;
    try testing.expectEqualStrings(ping_ack ++ "abcdefgh" ++ data, flow.output[offset..flow.output_length]);
}

test "http2 graceful drain ACK saturation is explicit and session reuse drops pending controls" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{1});
    const callbacks = flow.callbacks();
    try session.begin_drain(callbacks);
    flow.write_capacity = 0;
    for (0..8) |_| try receive(&session, callbacks, .ping, 0, 0, "abcdefgh");
    try testing.expectError(error.PendingAckCapacityReached, receive(&session, callbacks, .settings, 0, 0, ""));
    flow.write_capacity = 4096;
    try session.reset();
    try fixture.prime_flow_streams(&session, &flow, &.{});
    try session.begin_drain(callbacks);
    try session.flush_pending(callbacks);
    try expect_goaway(flow.output[0..flow.output_length], 0, .no_error);
    try testing.expectEqual(17, flow.output_length);
    try testing.expect(session.drain_complete());
}

test "http2 graceful drain freezes admission before GOAWAY can be written" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{1});
    const callbacks = flow.callbacks();
    flow.write_capacity = 0;
    try testing.expectError(error.WouldBlock, session.begin_drain(callbacks));
    try testing.expect(!session.drain_complete());

    try receive(&session, callbacks, .headers, 0, 3, "\x82\x86\x84\x40\x01x");
    try testing.expectEqual(0, session.dynamic_table.?.count());
    try receive(&session, callbacks, .continuation, 4, 3, "\x01y");
    try testing.expectEqual(1, session.dynamic_table.?.count());
    try testing.expectEqual(1, flow.dispatch_count);
    try testing.expectEqual(1, session.connection.streams.active_count);
    try testing.expectEqual(0, flow.output_length);

    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.begin_drain(callbacks);
    const output = flow.output[0..flow.output_length];
    try expect_goaway(output, 1, .no_error);
    try testing.expectEqual(1, try fixture.frame_count(output, .goaway, 0));
    try testing.expectEqual(1, try fixture.reset_count(output, 3, .refused_stream));
    try testing.expect(!session.is_closed());
    try testing.expect(!session.drain_complete());

    const credit = session.connection.connection_receive_window;
    try receive(&session, callbacks, .data, 9, 3, "\x01abc\x00");
    try testing.expectEqual(credit, session.connection.connection_receive_window);
    const updates = flow.output[output.len..flow.output_length];
    try testing.expectEqual(1, try fixture.frame_count(updates, .window_update, 0));
    try testing.expectEqual(5, std.mem.readInt(u32, updates[9..13], .big));

    flow.behavior = .block_data;
    try session.send_response(1, "200 OK", "", "done", callbacks);
    try testing.expect(!session.drain_complete());
    flow.behavior = .accept;
    try session.flush_pending(callbacks);
    try testing.expect(session.drain_complete());
    try testing.expectEqual(1, flow.closed_stream_count);
    try testing.expectEqual(1, try fixture.frame_count(flow.output[0..flow.output_length], .data, 1));
}

test "http2 graceful drain excludes refused IDs even on a later fatal GOAWAY" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{ 1, 3, 5, 7, 9 });
    const callbacks = flow.callbacks();
    try session.begin_drain(callbacks);
    try expect_goaway(flow.output[0..flow.output_length], 7, .no_error);

    try receive(&session, callbacks, .headers, 5, 11, "\x80");
    try testing.expect(session.is_closed());
    try testing.expect(session.drain_complete());
    try session.begin_drain(callbacks);
    try expect_goaway(flow.output[17..flow.output_length], 7, .compression_error);
    try testing.expectEqual(34, flow.output_length);
}

test "http2 graceful drain returns discarded DATA credit only after the update is accepted" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{1});
    const callbacks = flow.callbacks();
    try session.begin_drain(callbacks);
    try receive(&session, callbacks, .headers, 4, 3, "\x82\x86\x84");

    const offset = flow.output_length;
    const credit = session.connection.connection_receive_window;
    flow.write_capacity = 0;
    try receive(&session, callbacks, .data, 8, 3, "\x01abc\x00");
    try receive(&session, callbacks, .data, 1, 3, "de");
    try testing.expectEqual(credit - 7, session.connection.connection_receive_window);
    try testing.expectEqual(offset, flow.output_length);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.flush_pending(callbacks);
    try testing.expectEqual(credit, session.connection.connection_receive_window);
    const output = flow.output[offset..flow.output_length];
    try testing.expectEqual(1, try fixture.frame_count(output, .window_update, 0));
    try testing.expectEqual(7, std.mem.readInt(u32, output[9..13], .big));
}

test "http2 graceful drain retries only the blocked request stream update" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{});
    const callbacks = flow.callbacks();
    try receive(&session, callbacks, .headers, 4, 1, "\x83\x86\x84");
    try session.begin_drain(callbacks);
    const index = session.connection.streams.find(1).?;
    flow.write_capacity = flow.queued_length + 13;
    try receive(&session, callbacks, .data, 0, 1, "abc");
    try testing.expectEqual(65_535, session.connection.connection_receive_window);
    try testing.expectEqual(65_532, session.connection.streams.receive_windows[index]);
    try testing.expectEqual(0, flow.dispatch_count);

    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.flush_pending(callbacks);
    try testing.expectEqual(65_535, session.connection.streams.receive_windows[index]);
    const output = flow.output[0..flow.output_length];
    try testing.expectEqual(1, try fixture.frame_count(output, .window_update, 0));
    try testing.expectEqual(1, try fixture.frame_count(output, .window_update, 1));
    try receive(&session, callbacks, .data, 1, 1, "");
    try testing.expectEqual(1, flow.dispatch_count);
    try testing.expectEqualStrings("abc", session.requests[index].body);
}

test "http2 graceful drain returns connection credit for DATA rejected at stream scope" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{ 1, 3 });
    const callbacks = flow.callbacks();
    try session.send_response(1, "200 OK", "", "", callbacks);
    const unsupported_connect = "\x02\x07CONNECT\x01\x0bexample.com";
    try receive(&session, callbacks, .headers, 4, 5, unsupported_connect);
    try session.begin_drain(callbacks);

    flow.write_capacity = 0;
    try receive(&session, callbacks, .data, 1, 1, "late");
    try receive(&session, callbacks, .data, 1, 5, "more");
    try testing.expectEqual(65_527, session.connection.connection_receive_window);
    try testing.expect(session.connection.streams.find(3) != null);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try testing.expectEqual(65_535, session.connection.connection_receive_window);
    const output = flow.output[0..flow.output_length];
    try testing.expectEqual(1, try fixture.reset_count(output, 1, .stream_closed));
    try testing.expectEqual(1, try fixture.reset_count(output, 5, .protocol_error));
    try testing.expectEqual(1, try fixture.frame_count(output, .window_update, 0));
    try testing.expectEqual(0, try fixture.frame_count(output, .window_update, 1));
    try testing.expectEqual(0, try fixture.frame_count(output, .window_update, 5));
}

fn streaming_head(_: *anyopaque, _: *support.http_request.Request, _: u32, _: ?u64) !support.http2_server.RequestHeadDisposition {
    return .streaming;
}

fn pause_chunk(_: *anyopaque, _: u32, bytes: []const u8, _: bool) !support.http2_server.BodyChunkResult {
    return .{ .consumed = bytes.len, .paused = bytes.len != 0 };
}

test "http2 graceful drain holds paused stream credit across a blocked resume" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{});
    var callbacks = flow.callbacks();
    callbacks.request_head_fn = streaming_head;
    callbacks.body_chunk_fn = pause_chunk;
    try receive(&session, callbacks, .headers, 4, 1, "\x83\x86\x84");
    try session.begin_drain(callbacks);
    const index = session.connection.streams.find(1).?;
    try receive(&session, callbacks, .data, 0, 1, "abc");
    try session.flush_pending(callbacks);
    try testing.expectEqual(65_535, session.connection.connection_receive_window);
    try testing.expectEqual(65_532, session.connection.streams.receive_windows[index]);
    flow.write_capacity = 0;
    try session.resume_stream_body(1, callbacks);
    try testing.expectEqual(65_532, session.connection.streams.receive_windows[index]);
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try session.flush_pending(callbacks);
    try testing.expectEqual(65_535, session.connection.streams.receive_windows[index]);
    const output = flow.output[0..flow.output_length];
    try testing.expectEqual(1, try fixture.frame_count(output, .window_update, 0));
    try testing.expectEqual(1, try fixture.frame_count(output, .window_update, 1));
}

test "http2 graceful drain preserves credit when late DATA outlives the reset ring" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{1});
    const callbacks = flow.callbacks();
    try session.begin_drain(callbacks);
    for ([_]u32{ 3, 5, 7, 9, 11 }) |id| {
        try receive(&session, callbacks, .headers, 4, id, "\x82\x86\x84");
    }
    const credit = session.connection.connection_receive_window;
    try receive(&session, callbacks, .data, 1, 3, "late");
    try testing.expectEqual(credit, session.connection.connection_receive_window);
    try testing.expectEqual(1, try fixture.frame_count(flow.output[0..flow.output_length], .rst_stream, 3));
    try testing.expectEqual(1, flow.dispatch_count);
    try testing.expect(!session.is_closed());
}

test "http2 graceful drain protects admitted work from a burst of refused streams" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{ 1, 3 });
    const callbacks = flow.callbacks();
    try session.begin_drain(callbacks);
    flow.write_capacity = 0;
    for ([_]u32{ 5, 7, 9, 11, 13, 15 }) |id| {
        try receive(&session, callbacks, .headers, 4, id, "\x82\x86\x84\x40\x01x\x01y");
    }
    try testing.expectEqual(6, session.dynamic_table.?.count());
    try testing.expectEqual(2, flow.dispatch_count);
    try session.reset_stream(3, .cancel, callbacks);
    try session.send_response(1, "200 OK", "", "finished", callbacks);
    try testing.expect(!session.drain_complete());
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try testing.expect(session.drain_complete());
    try testing.expectEqual(1, try fixture.frame_count(flow.output[0..flow.output_length], .data, 1));
    try testing.expectEqual(1, try fixture.reset_count(flow.output[0..flow.output_length], 3, .cancel));
}

test "http2 graceful drain decodes late trailers beyond both stream history bounds" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{1});
    const callbacks = flow.callbacks();
    try session.begin_drain(callbacks);
    for (0..33) |offset| {
        const id: u32 = @intCast(3 + 2 * offset);
        try receive(&session, callbacks, .headers, 4, id, "\x82\x86\x84");
    }
    try receive(&session, callbacks, .headers, 5, 3, "\x40\x01x\x01y");
    try testing.expect(!session.is_closed());
    try testing.expectEqual(1, session.dynamic_table.?.count());
    try testing.expectEqual(1, flow.dispatch_count);
}

test "http2 graceful drain retains both sides of an existing CONNECT tunnel" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{};
    try fixture.prime_flow_streams(&session, &flow, &.{});
    var callbacks = flow.callbacks();
    callbacks.ws_data_fn = accept_tunnel_end;
    var scratch: [128]u8 = undefined;
    const block = try fixture.connect_ws_header_block(&scratch, &.{"13"}, &.{});
    try receive(&session, callbacks, .headers, 4, 1, block);
    try session.begin_response(1, "200 OK", "", callbacks);
    try session.begin_drain(callbacks);
    try session.write_response_data(1, "\x88\x02\x03\xe9", callbacks);
    try session.finish_response(1, callbacks);
    try testing.expect(!session.drain_complete());
    try receive(&session, callbacks, .data, 1, 1, "");
    try testing.expect(session.drain_complete());
    try testing.expectEqual(1, flow.closed_stream_count);
    try testing.expectEqual(0, try fixture.frame_count(flow.output[0..flow.output_length], .rst_stream, 1));
}

fn accept_tunnel_end(_: *anyopaque, id: u32, bytes: []u8, end: bool) bool {
    return id == 1 and bytes.len == 0 and end;
}

test "http2 graceful drain sends the server preface once and resets cleanly on reuse" {
    var bundle: fixture.TestBundle = .{};
    var session = try Session.init(bundle.storage());
    var flow: fixture.FlowState = .{ .write_capacity = 45 };
    const callbacks = flow.callbacks();
    try testing.expect(!session.drain_complete());
    try testing.expectError(error.WouldBlock, session.begin_drain(callbacks));
    try testing.expectEqual(1, try fixture.frame_count(flow.output[0..flow.output_length], .settings, 0));
    try testing.expect(!session.drain_complete());
    const offset = flow.output_length;
    flow.write_capacity = 4096;
    try session.begin_drain(callbacks);
    try session.begin_drain(callbacks);
    try expect_goaway(flow.output[offset..flow.output_length], 0, .no_error);
    try testing.expectEqual(offset + 17, flow.output_length);
    try testing.expect(session.drain_complete());

    try session.reset();
    try testing.expect(!session.drain_complete());
    try fixture.prime_flow_streams(&session, &flow, &.{1});
    try testing.expectEqual(1, flow.dispatch_count);
    try session.begin_drain(callbacks);
    try expect_goaway(flow.output[0..flow.output_length], 1, .no_error);
    flow.write_capacity = 0;
    try session.reset_stream(1, .cancel, callbacks);
    try testing.expect(!session.drain_complete());
    flow.write_capacity = 4096;
    try session.flush_pending(callbacks);
    try testing.expect(session.drain_complete());
}

test "http2 graceful drain keeps a fragmented profile request and blocked trailers alive" {
    var bundle: fixture.ProfileBundle = .{};
    var session = try Session.init(bundle.storage());
    var probe: fixture.ProfileProbe = .{};
    const callbacks = probe.callbacks();
    try session.receive(support.http2.client_preface, callbacks);
    try receive(&session, callbacks, .settings, 0, 0, "");
    var scratch: [128]u8 = undefined;
    const block = try fixture.profile_request_block(&scratch);
    try receive(&session, callbacks, .headers, 0, 1, block[0..3]);
    try session.begin_drain(callbacks);
    try testing.expect(!session.drain_complete());
    try receive(&session, callbacks, .continuation, 4, 1, block[3..]);
    try receive(&session, callbacks, .data, 1, 1, "payload");
    try testing.expectEqualStrings("payload", probe.observed[0..probe.observed_len]);
    const stream = probe.token orelse return error.ProfileNotOpened;
    try testing.expectEqual(2, try stream.write("ok"));
    probe.flow.write_capacity = 0;
    try testing.expectError(error.WouldBlock, stream.finish(&.{}));
    try testing.expect(!session.drain_complete());
    probe.flow.write_capacity = 4096;
    probe.terminal_on_writable = true;
    try session.pump_profiles(callbacks);
    try testing.expect(session.drain_complete());
    try testing.expectEqual(1, probe.closes);
    try testing.expectEqual(.completed, probe.reason.?);
}

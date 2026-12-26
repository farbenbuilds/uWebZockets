const std = @import("std");
const support = @import("test_support");
const tachyon = @import("tachyon");
const TcpConnection = support.tcp.TcpConnection;
const Http2Session = support.tcp.Http2Session;
const Http2Storage = Http2Session.Bundle(Http2Session.default_capacities);
const WebSocket = support.ws_socket.WebSocket;

const going_away = "\x88\x02\x03\xe9";
// Mask 01 02 03 04 and a normal closure (1000), independent of the server code.
const peer_close = "\x88\x82\x01\x02\x03\x04\x02\xea";
const peer_ping = "\x89\x81\x01\x02\x03\x04q";
const tunnel_close = "\x00\x00\x04\x00\x00\x00\x00\x00\x01" ++ going_away;
const tunnel_ack = "\x00\x00\x08\x00\x01\x00\x00\x00\x01" ++ peer_close;
const tunnel_end = "\x00\x00\x00\x00\x01\x00\x00\x00\x01";

/// Holds the write ring in flight so no socket or event loop is needed.
const Fixture = struct {
    conn: TcpConnection = .{ .socket = undefined, .is_writing = true },
    queue: [128]u8 = undefined,
    message: [128]u8 = undefined,
    messages: usize = 0,
    drains: usize = 0,
    closes: usize = 0,

    fn on_message(ws: *WebSocket, _: []const u8, _: tachyon.OpCode) void {
        const fixture: *Fixture = @fieldParentPtr("conn", ws.conn);
        fixture.messages += 1;
    }

    fn on_drain(ws: *WebSocket) void {
        const fixture: *Fixture = @fieldParentPtr("conn", ws.conn);
        fixture.drains += 1;
    }

    fn on_close(ws: *WebSocket) void {
        const fixture: *Fixture = @fieldParentPtr("conn", ws.conn);
        fixture.closes += 1;
    }
};

fn init_socket(fixture: *Fixture) !*WebSocket {
    const conn = &fixture.conn;
    conn.write_queue = &fixture.queue;
    conn.ws_message_buffer = &fixture.message;
    conn.last_active_ms = 1;
    conn.protocol_state = .websocket;
    conn.ws = .{
        .conn = conn,
        .initialized = true,
        .behavior = .{
            .max_frame_size = fixture.message.len,
            .max_message_size = fixture.message.len,
            .ping_interval_ms = 10,
            .pong_timeout_ms = 10,
            .message = Fixture.on_message,
            .drain = Fixture.on_drain,
            .close = Fixture.on_close,
        },
    };
    try conn.ws.init_protocol();
    return &conn.ws;
}

test "WebSocket drain waits for a masked peer Close and dispatches only control traffic" {
    var fixture = Fixture{};
    const ws = try init_socket(&fixture);
    const conn = &fixture.conn;
    // A fragmented message starts before the shutdown signal.
    var first = "\x01\x81\x01\x02\x03\x04y".*;
    ws.on_data(&first);
    ws.heartbeat_pending = true;
    ws.heartbeat_ping_ms = 1;
    try ws.begin_drain();
    try ws.begin_drain();
    try std.testing.expect(ws.close_sent and !ws.close_received);
    try std.testing.expect(!conn.closing and !conn.close_when_drained);
    try std.testing.expect(!ws.heartbeat_pending);
    try std.testing.expectError(error.ConnectionClosed, ws.send("late", .text));
    ws.notify_drain();
    ws.heartbeat_tick(100);
    try std.testing.expectEqualStrings(going_away, fixture.queue[0..conn.write_len]);

    var frames = ("\x80\x81\x01\x02\x03\x04x" ++ peer_ping ++ peer_close).*;
    for (frames[0 .. frames.len - 1]) |*byte| ws.on_data(byte[0..1]);
    try std.testing.expect(!conn.closing and !conn.close_when_drained);
    try std.testing.expectEqual(0, fixture.messages);
    try std.testing.expectEqual(0, fixture.drains);
    try std.testing.expectEqual(0, fixture.closes);
    try std.testing.expectEqualStrings(going_away ++ "\x8a\x01p", fixture.queue[0..conn.write_len]);
    ws.on_data(frames[frames.len - 1 ..]);
    try std.testing.expect(ws.close_received and !ws.failed);
    try std.testing.expect(conn.close_when_drained);
    try std.testing.expectEqual(1, fixture.closes);
    try ws.begin_drain();
    ws.deinit();
    try std.testing.expectEqual(1, fixture.closes);
}

test "WebSocket drain retains a peer Close while the local Close is blocked" {
    var fixture = Fixture{};
    const ws = try init_socket(&fixture);
    const conn = &fixture.conn;
    conn.write_len = fixture.queue.len - 3;
    @memset(&fixture.queue, 'a');
    try std.testing.expectError(error.WouldBlock, ws.begin_drain());
    try std.testing.expectError(error.ConnectionClosed, ws.send("", .binary));
    try std.testing.expect(!ws.close_sent and !conn.close_when_drained);
    try std.testing.expectEqual(fixture.queue.len - 3, conn.write_len);
    var close = peer_close.*;
    ws.on_data(&close);
    try std.testing.expect(ws.close_received and !ws.close_sent);
    try std.testing.expect(!conn.closing and !conn.close_when_drained);
    try std.testing.expectEqual(0, fixture.closes);

    conn.write_head = 1;
    conn.write_len -= 1;
    try ws.begin_drain();
    try ws.begin_drain();
    try std.testing.expectEqual(fixture.queue.len, conn.write_len);
    try std.testing.expectEqualStrings(going_away[0..3], fixture.queue[fixture.queue.len - 3 ..]);
    try std.testing.expectEqual(going_away[3], fixture.queue[0]);
    try std.testing.expect(conn.close_when_drained);
    try std.testing.expectEqual(1, fixture.closes);
}

test "WebSocket drain retries the latest Ping reply without closing a congested socket" {
    var fixture = Fixture{};
    const ws = try init_socket(&fixture);
    const conn = &fixture.conn;
    try ws.begin_drain();
    try std.testing.expect(!conn.close_when_drained);
    conn.write_len = fixture.queue.len;
    var pings = (peer_ping ++ "\x89\x81\x01\x02\x03\x04s").*;
    ws.on_data(&pings);
    try std.testing.expect(!conn.closing and !conn.close_when_drained);
    try std.testing.expectError(error.WouldBlock, ws.begin_drain());
    conn.write_len = 0;
    try ws.begin_drain();
    try ws.begin_drain();
    try std.testing.expectEqualStrings("\x8a\x01r", fixture.queue[0..conn.write_len]);
}

test "WebSocket drain blocks publication in both directions before a blocked Close can be sent" {
    var engine = support.ws_pubsub.PubSubEngine{};
    var first = Fixture{};
    const draining = try init_socket(&first);
    draining.pubsub = &engine;
    var second = Fixture{};
    const active = try init_socket(&second);
    active.pubsub = &engine;
    try draining.subscribe("topic");
    try active.subscribe("topic");
    first.conn.write_len = first.queue.len - 3;
    try std.testing.expectError(error.WouldBlock, draining.begin_drain());
    try std.testing.expectEqual(0, draining.publish("topic", "x", true));
    try std.testing.expectEqual(1, active.publish("topic", "y", true));
    try std.testing.expectEqual(first.queue.len - 3, first.conn.write_len);
    try std.testing.expectEqualStrings("\x81\x01y", second.queue[0..second.conn.write_len]);
    draining.deinit();
    try std.testing.expectEqual(1, engine.sub_count);
    active.deinit();
    try std.testing.expectEqual(0, engine.sub_count);
}

test "WebSocket drain rejects unmasked or malformed Close without sending a second Close" {
    const invalid_frames = [_][]const u8{
        going_away, // Unmasked.
        "\x88\x82\x01\x02\x03\x04\x02\xef", // Reserved status 1005.
        "\x88\x83\x01\x02\x03\x04\x02\xea\xfc", // Invalid UTF-8 reason.
    };
    for (invalid_frames) |invalid| {
        var fixture = Fixture{};
        const ws = try init_socket(&fixture);
        try ws.begin_drain();
        var frame: [16]u8 = undefined;
        @memcpy(frame[0..invalid.len], invalid);
        ws.on_data(frame[0..invalid.len]);
        try std.testing.expect(ws.failed and !ws.close_received);
        try std.testing.expect(fixture.conn.close_when_drained);
        try std.testing.expectEqualStrings(going_away, fixture.queue[0..fixture.conn.write_len]);
        ws.deinit();
        try std.testing.expectEqual(1, fixture.closes);
    }
}

/// Mirrors successful RFC 8441 dispatch on stream 1 beside an open stream 3.
fn init_tunnel(fixture: *Fixture, storage: *Http2Storage) !u16 {
    const ws = try init_socket(fixture);
    const conn = &fixture.conn;
    conn.protocol_state = .http2;
    conn.h2 = try Http2Session.init(storage.storage());
    const callbacks = conn.http2_callbacks();
    try conn.h2.receive(support.http2.client_preface ++ "\x00\x00\x00\x04\x00\x00\x00\x00\x00", callbacks);
    const streams = &conn.h2.connection.streams;
    const index = try streams.acquire(1, 65_535, 3);
    _ = try streams.acquire(3, 65_535, 65_535);
    conn.h2.requests[index] = .{ .method = "CONNECT", .protocol = "websocket", .path = "/chat" };
    conn.h2.headers_ready[index] = true;
    conn.h2.dispatched[index] = true;
    conn.h2.response_started[index] = true;
    ws.h2_stream_id = 1;
    conn.write_len = 0;
    return index;
}

test "WebSocket drain commits a complete RFC 8441 Close before END_STREAM without resetting peers" {
    var fixture = Fixture{};
    var storage = Http2Storage{};
    const index = try init_tunnel(&fixture, &storage);
    const conn = &fixture.conn;
    const ws = &conn.ws;
    const streams = &conn.h2.connection.streams;
    try std.testing.expectError(error.WouldBlock, ws.begin_drain());
    try std.testing.expectEqual(0, conn.write_len);
    try std.testing.expectEqual(3, streams.send_windows[index]);
    try std.testing.expect(!ws.close_sent);
    streams.send_windows[index] += 1;
    try ws.begin_drain();
    try ws.begin_drain();
    try std.testing.expectEqualStrings(tunnel_close, fixture.queue[0..conn.write_len]);
    try std.testing.expectEqual(.open, streams.states[index]);
    try std.testing.expectEqual(0, fixture.closes);

    conn.write_len = 0;
    try conn.h2.receive(tunnel_ack, conn.http2_callbacks());
    try std.testing.expect(std.mem.endsWith(u8, fixture.queue[0..conn.write_len], tunnel_end));
    try std.testing.expect(!ws.initialized and !conn.closing and !conn.close_when_drained);
    try std.testing.expect(streams.find(1) == null and streams.find(3) != null);
    try std.testing.expectEqual(1, fixture.closes);
}

test "WebSocket drain preserves an early RFC 8441 END_STREAM through flow and queue backpressure" {
    var fixture = Fixture{};
    var storage = Http2Storage{};
    const index = try init_tunnel(&fixture, &storage);
    const conn = &fixture.conn;
    const ws = &conn.ws;
    const streams = &conn.h2.connection.streams;
    const callbacks = conn.http2_callbacks();
    try std.testing.expectError(error.WouldBlock, ws.begin_drain());
    try conn.h2.receive(tunnel_ack, callbacks);
    try std.testing.expect(ws.initialized and ws.close_received and !ws.close_sent);
    try std.testing.expectEqual(.half_closed_remote, streams.states[index]);
    try std.testing.expectEqual(0, fixture.closes);

    // WINDOW_UPDATE grants just enough credit for Close. The ring can take
    // that DATA frame but has no space left for a separate END_STREAM.
    try conn.h2.receive("\x00\x00\x04\x08\x00\x00\x00\x00\x01\x00\x00\x00\x01", callbacks);
    const offset = fixture.queue.len - tunnel_close.len;
    conn.write_len = offset;
    try ws.begin_drain();
    try ws.begin_drain();
    try std.testing.expectEqual(fixture.queue.len, conn.write_len);
    try std.testing.expectEqualStrings(tunnel_close, fixture.queue[offset..]);
    try std.testing.expect(conn.h2.pending_stream_end[index]);
    conn.write_len = 0;
    try conn.h2.flush_pending(callbacks);
    try conn.h2.flush_pending(callbacks);
    try std.testing.expectEqualStrings(tunnel_end, fixture.queue[0..conn.write_len]);
    try std.testing.expect(!ws.initialized and !conn.closing and !conn.close_when_drained);
    try std.testing.expect(streams.find(1) == null and streams.find(3) != null);
    try std.testing.expectEqual(1, fixture.closes);
}

test "WebSocket drain accepts an RFC 8441 peer Close while WINDOW_UPDATE is blocked" {
    var fixture = Fixture{};
    var storage = Http2Storage{};
    const index = try init_tunnel(&fixture, &storage);
    const conn = &fixture.conn;
    const streams = &conn.h2.connection.streams;
    const callbacks = conn.http2_callbacks();
    streams.send_windows[index] = 4;
    conn.write_len = 90;
    support.tcp.drain_connection(conn);
    try std.testing.expectEqual(120, conn.write_len);
    try std.testing.expectEqualStrings(tunnel_close, fixture.queue[107..120]);
    try conn.h2.receive(tunnel_ack, callbacks);
    try std.testing.expect(conn.ws.close_received);
    try std.testing.expect(conn.h2.pending_stream_end[index]);
    try std.testing.expectEqual(.half_closed_remote, streams.states[index]);
    const remaining: i64 = 65_535 - peer_close.len;
    try std.testing.expectEqual(remaining, conn.h2.connection.connection_receive_window);
    try std.testing.expectEqual(remaining, streams.receive_windows[index]);
    try std.testing.expectEqual(120, conn.write_len);

    conn.write_len = 0;
    try conn.h2.flush_pending(callbacks);
    try conn.h2.flush_pending(callbacks);
    const update = "\x00\x00\x04\x08\x00\x00\x00\x00\x00\x00\x00\x00\x08";
    try std.testing.expectEqualStrings(update ++ tunnel_end, fixture.queue[0..conn.write_len]);
    try std.testing.expectEqual(65_535, conn.h2.connection.connection_receive_window);
    try std.testing.expectEqual(1, fixture.closes);
    try std.testing.expect(!conn.ws.initialized and !conn.closing and !conn.close_when_drained);
    try std.testing.expect(streams.find(1) == null and streams.find(3) != null);
    try std.testing.expect(!conn.h2.drain_complete());
    try conn.h2.reset_stream(3, .cancel, callbacks);
    try std.testing.expect(conn.h2.drain_complete());
}

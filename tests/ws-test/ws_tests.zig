const std = @import("std");
const support = @import("test_support");
const deflate = support.ws_deflate;
const handshake = support.ws_handshake;
const PubSubEngine = support.ws_pubsub.PubSubEngine;
const ws_socket = support.ws_socket;
const WebSocket = ws_socket.WebSocket;
const TcpConnection = support.tcp.TcpConnection;
const Request = support.http_request.Request;
const Response = support.http_response.Response;
const mask = support.ws_mask;
const utf8 = support.ws_utf8;
const tachyon = @import("tachyon");

comptime {
    _ = @import("drain_tests.zig");
}

test "ws: scalar and SIMD masking paths are equivalent" {
    const key: tachyon.MaskingKey = .{ 0x12, 0x34, 0x56, 0x78 };
    const input = "unaligned masking payload spanning several vectors";
    var scalar: [input.len]u8 = input.*;
    var simd: [input.len]u8 = input.*;

    mask.apply_scalar(&scalar, key, 7);
    mask.apply_simd(&simd, key, 7);
    try std.testing.expectEqualSlices(u8, &scalar, &simd);

    mask.apply_scalar(&scalar, key, 7);
    try std.testing.expectEqualStrings(input, &scalar);
}

// tests websocket accept token computation based on rfc 6455
test "ws: compute_accept_token" {
    const client_key = "dGhlIHNhbXBsZSBub25jZQ==";
    var out_buffer: [28]u8 = undefined;

    const accept_token = handshake.compute_accept_token(client_key, &out_buffer);

    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", accept_token);
}

test "ws: validates the complete upgrade handshake" {
    const key = try handshake.validate_request(
        "GET",
        "keep-alive, Upgrade",
        "websocket",
        "13",
        "dGhlIHNhbXBsZSBub25jZQ==",
    );
    try std.testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", key);

    try std.testing.expectError(
        error.InvalidKey,
        handshake.validate_request("GET", "Upgrade", "websocket", "13", "not-base64"),
    );
    try std.testing.expectError(
        error.UnsupportedVersion,
        handshake.validate_request("GET", "Upgrade", "websocket", "12", "dGhlIHNhbXBsZSBub25jZQ=="),
    );
}

test "ws: upgrade reads handshake fields past the inline header slots" {
    var write_queue: [4096]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var tcp_conn = TcpConnection{
        .socket = undefined,
        .write_queue = &write_queue,
        .ws_message_buffer = &message_buffer,
        // Keep the queued response in the ring instead of arming a socket write.
        .is_writing = true,
    };
    var req = Request{};
    req.method = "GET";
    req.header_names[0] = "Host";
    req.header_values[0] = "example.test";
    req.header_names[1] = "Connection";
    req.header_values[1] = "Upgrade";
    req.header_names[2] = "Upgrade";
    req.header_values[2] = "websocket";
    req.header_names[3] = "Sec-WebSocket-Version";
    req.header_values[3] = "13";
    req.header_count = 4;
    var extra_names = [_][]const u8{"Sec-WebSocket-Key"};
    var extra_values = [_][]const u8{"dGhlIHNhbXBsZSBub25jZQ=="};
    req.extra_header_names = &extra_names;
    req.extra_header_values = &extra_values;
    req.extra_header_count = 1;

    var res = Response{ .target = .{ .tcp = &tcp_conn } };
    var ws = WebSocket{ .conn = &tcp_conn };
    ws.upgrade(&req, &res, .{ .max_frame_size = 64, .max_message_size = 64 });

    try std.testing.expect(ws.initialized);
    try std.testing.expect(
        std.mem.indexOf(u8, &write_queue, "101 Switching Protocols") != null,
    );

    // A duplicate key in the extra slots must fail the unique-field rule.
    var duplicate_names = [_][]const u8{
        "Sec-WebSocket-Key",
        "Sec-WebSocket-Key",
    };
    var duplicate_values = [_][]const u8{
        "dGhlIHNhbXBsZSBub25jZQ==",
        "dGhlIHNhbXBsZSBub25jZQ==",
    };
    var duplicate_req = req;
    duplicate_req.extra_header_names = &duplicate_names;
    duplicate_req.extra_header_values = &duplicate_values;
    duplicate_req.extra_header_count = 2;

    var duplicate_queue: [4096]u8 = undefined;
    var duplicate_message_buffer: [64]u8 = undefined;
    var duplicate_conn = TcpConnection{
        .socket = undefined,
        .write_queue = &duplicate_queue,
        .ws_message_buffer = &duplicate_message_buffer,
        .is_writing = true,
    };
    var duplicate_res = Response{ .target = .{ .tcp = &duplicate_conn } };
    var duplicate_ws = WebSocket{ .conn = &duplicate_conn };
    duplicate_ws.upgrade(
        &duplicate_req,
        &duplicate_res,
        .{ .max_frame_size = 64, .max_message_size = 64 },
    );

    try std.testing.expect(!duplicate_ws.initialized);
    try std.testing.expect(
        std.mem.indexOf(u8, &duplicate_queue, "400 Bad Request") != null,
    );
}

test "ws: upgrade rejects compression when its buffers are unavailable" {
    var write_queue = @as([4096]u8, @splat(0));
    var message_buffer = @as([64]u8, @splat(0));
    var tcp_conn = TcpConnection{
        .socket = undefined,
        .write_queue = &write_queue,
        .ws_message_buffer = &message_buffer,
        .is_writing = true,
    };
    var req = Request{};
    req.method = "GET";
    req.header_names[0] = "Host";
    req.header_values[0] = "example.test";
    req.header_names[1] = "Connection";
    req.header_values[1] = "Upgrade";
    req.header_names[2] = "Upgrade";
    req.header_values[2] = "websocket";
    req.header_names[3] = "Sec-WebSocket-Version";
    req.header_values[3] = "13";
    req.header_names[4] = "Sec-WebSocket-Key";
    req.header_values[4] = "dGhlIHNhbXBsZSBub25jZQ==";
    req.header_count = 5;

    var res = Response{ .target = .{ .tcp = &tcp_conn } };
    var ws = WebSocket{ .conn = &tcp_conn };
    ws.upgrade(&req, &res, .{
        .compression = .permessage_deflate,
        .max_frame_size = 64,
        .max_message_size = 64,
    });

    try std.testing.expect(!ws.initialized);
    try std.testing.expect(
        std.mem.indexOf(u8, &write_queue, "500 Internal Server Error") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, &write_queue, "Compression unavailable") != null,
    );
}

test "ws: zslay server rejects unmasked client frames" {
    var nodes: [2]tachyon.zslay.FrameNode = undefined;
    var conn = try tachyon.zslay.Conn.init(&nodes, .{
        .role = .server,
        .max_frame_len = 1024,
        .max_message_len = 1024,
    });
    var header: tachyon.zslay.FrameHeaderBuffer = undefined;
    const header_len = try tachyon.zslay.encode_header(&header, .{
        .payload_len = 0,
        .mask = false,
        .opcode = @backingInt(tachyon.OpCode.text),
        .rsv3 = false,
        .rsv2 = false,
        .rsv1 = false,
        .fin = true,
    }, 0, null);

    @memcpy(conn.get_header_buffer(), header[0..header_len]);
    try conn.advance_header_read(header_len);
    try std.testing.expectError(error.PayloadNotMasked, conn.advance_rx());
}

test "ws: zslay enforces frame limits from extended headers" {
    var nodes: [2]tachyon.zslay.FrameNode = undefined;
    var conn = try tachyon.zslay.Conn.init(&nodes, .{
        .role = .server,
        .max_frame_len = 1024,
        .max_message_len = 1024,
    });
    var header: tachyon.zslay.FrameHeaderBuffer = undefined;
    const masking_key = [_]u8{ 1, 2, 3, 4 };
    const header_len = try tachyon.zslay.encode_header(&header, .{
        .payload_len = 126,
        .mask = true,
        .opcode = @backingInt(tachyon.OpCode.binary),
        .rsv3 = false,
        .rsv2 = false,
        .rsv1 = false,
        .fin = true,
    }, 2048, masking_key);

    var offset: usize = 0;
    while (offset < header_len) {
        try std.testing.expectEqual(tachyon.zslay.RxAction.need_header, try conn.advance_rx());
        const destination = conn.get_header_buffer();
        const copy_len = @min(destination.len, header_len - offset);
        @memcpy(destination[0..copy_len], header[offset .. offset + copy_len]);
        try conn.advance_header_read(copy_len);
        offset += copy_len;
    }
    try std.testing.expectError(error.PayloadTooLarge, conn.advance_rx());
}

test "ws: SIMD mask is position-aware and reversible" {
    const key = [_]u8{ 0xaa, 0xbb, 0xcc, 0xdd };
    var payload = "0123456789abcdefghijklmnopqrstuvwxyz".*;
    const original = payload;

    mask.apply(&payload, key, 0);
    try std.testing.expect(!std.mem.eql(u8, &payload, &original));
    mask.apply(&payload, key, 0);
    try std.testing.expectEqualSlices(u8, &original, &payload);
}

test "ws: SIMD mask preserves key position across chunks" {
    const key = [_]u8{ 1, 2, 3, 4 };
    var whole = "0123456789abcdefghijklmnop".*;
    var split = whole;

    mask.apply(&whole, key, 0);
    mask.apply(split[0..7], key, 0);
    mask.apply(split[7..], key, 7);
    try std.testing.expectEqualSlices(u8, &whole, &split);
}

test "ws: SIMD mask matches scalar across tails and key rotations" {
    const key = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var simd: [96]u8 = undefined;
    var scalar: [96]u8 = undefined;

    for (1..simd.len + 1) |len| {
        for (0..key.len) |position| {
            for (0..len) |index| simd[index] = @intCast(index % 251);
            scalar = simd;
            mask.apply_simd(simd[0..len], key, position);
            mask.apply_scalar(scalar[0..len], key, position);
            try std.testing.expectEqualSlices(u8, scalar[0..len], simd[0..len]);
        }
    }
}

test "ws: masking position wraps across fragmented chunks" {
    const key = [_]u8{ 1, 2, 3, 4 };
    const position = std.math.maxInt(u64) - 2;
    var whole = "0123456789abcdefghijklmnop".*;
    var split = whole;
    const split_at = 7;

    mask.apply(&whole, key, position);
    mask.apply(split[0..split_at], key, position);
    mask.apply(
        split[split_at..],
        key,
        position +% @as(u64, @intCast(split_at)),
    );
    try std.testing.expectEqualSlices(u8, &whole, &split);
}

test "ws: streaming UTF-8 validation fails at the offending byte" {
    var state = utf8.validate_chunk(.{}, &.{ 0xf0, 0x90 }) orelse unreachable;
    try std.testing.expect(!utf8.is_complete(state));
    state = utf8.validate_chunk(state, &.{ 0x80, 0x80 }) orelse unreachable;
    try std.testing.expect(utf8.is_complete(state));

    try std.testing.expect(utf8.validate_chunk(.{}, &.{ 0xf4, 0x90 }) == null);
    try std.testing.expect(utf8.validate_chunk(.{}, &.{ 0xed, 0xa0, 0x80 }) == null);
    try std.testing.expect(utf8.validate_chunk(.{}, &.{ 0xc0, 0x80 }) == null);
}

test "ws: close callback can read TCP close completion" {
    const Handler = struct {
        fn close(ws: *WebSocket) void {
            ws.close_sent = ws.conn.close_complete;
        }
    };
    var conn: TcpConnection = .{ .socket = undefined };
    var ws: WebSocket = .{
        .conn = &conn,
        .behavior = .{ .close = Handler.close },
        .close_sent = true,
        .initialized = true,
    };
    ws.deinit();
    try std.testing.expect(!ws.close_sent);
}

test "ws: pubsub owns topics and reclaims subscriptions" {
    var engine = PubSubEngine{};
    var first_socket: WebSocket = undefined;
    var second_socket: WebSocket = undefined;
    var topic = "room".*;

    try engine.subscribe(&first_socket, &topic);
    try engine.subscribe(&first_socket, &topic);
    try engine.subscribe(&second_socket, &topic);
    try std.testing.expectEqual(@as(usize, 2), engine.sub_count);

    topic[0] = 'x';
    try std.testing.expect(engine.unsubscribe(&first_socket, "room"));
    engine.unsubscribe_all(&second_socket);
    try std.testing.expectEqual(@as(usize, 0), engine.sub_count);
    try std.testing.expectEqual(@as(usize, 0), engine.topic_count);
}

test "ws: full subscription storage does not leak empty topics" {
    var engine = PubSubEngine{};
    var socket: WebSocket = undefined;
    engine.sub_count = support.ws_pubsub.max_subscriptions;

    try std.testing.expectError(
        error.SubscriptionCapacityReached,
        engine.subscribe(&socket, "unused"),
    );
    try std.testing.expectEqual(@as(usize, 0), engine.topic_count);
}

/// Initializes a send-capable socket whose encoded frames stay in `write_queue`.
fn init_pubsub_socket(socket: *WebSocket, conn: *TcpConnection, write_queue: []u8) !void {
    conn.* = .{
        .socket = undefined,
        .write_queue = write_queue,
        // Keep frames in the ring instead of arming a socket write.
        .is_writing = true,
    };
    socket.* = .{
        .conn = conn,
        .behavior = .{ .max_frame_size = 64, .max_message_size = 64 },
        .initialized = true,
    };
    try socket.init_protocol();
}

test "ws: pubsub defers reentrant removals until the publish frame ends" {
    var engine = PubSubEngine{};
    var first_conn: TcpConnection = undefined;
    var first_socket: WebSocket = undefined;
    var first_write: [64]u8 = undefined;
    try init_pubsub_socket(&first_socket, &first_conn, &first_write);
    var second_conn: TcpConnection = undefined;
    var second_socket: WebSocket = undefined;
    var second_write: [64]u8 = undefined;
    try init_pubsub_socket(&second_socket, &second_conn, &second_write);
    var third_conn: TcpConnection = undefined;
    var third_socket: WebSocket = undefined;
    var third_write: [64]u8 = undefined;
    try init_pubsub_socket(&third_socket, &third_conn, &third_write);

    try engine.subscribe(&first_socket, "alpha");
    try engine.subscribe(&second_socket, "beta");
    try engine.subscribe(&first_socket, "gamma");
    try std.testing.expectEqual(@as(usize, 3), engine.sub_count);

    // Simulate a publish frame that is still active when a failed send tears
    // down the transport's subscriptions. The production path sets the same
    // depth in `publish` and compacts through the same `end_publish` defer.
    engine.publish_depth = 1;
    try std.testing.expect(engine.unsubscribe(&first_socket, "alpha"));
    engine.unsubscribe_all(&first_socket);

    try std.testing.expectEqual(@as(usize, 3), engine.sub_count);
    try std.testing.expectEqual(@as(usize, 2), engine.retired_subscriptions);
    try std.testing.expect(engine.empty_topic_pending);
    try std.testing.expect(engine.sub_sockets[0] == null);
    try std.testing.expect(engine.sub_sockets[2] == null);
    // Empty topics stay addressable so live rows keep their topic ids.
    try std.testing.expectEqual(@as(usize, 3), engine.topic_count);
    try std.testing.expectEqual(@as(u16, 0), engine.topic_subscriber_counts[0]);
    try std.testing.expectEqual(@as(u16, 1), engine.topic_subscriber_counts[1]);
    try std.testing.expectEqual(@as(u16, 0), engine.topic_subscriber_counts[2]);
    try std.testing.expectEqual(@as(u16, 1), engine.sub_topic_ids[1]);

    // A subscription made during the frame appends at the high-water mark
    // instead of reviving a tombstone.
    try engine.subscribe(&third_socket, "alpha");
    try std.testing.expectEqual(@as(usize, 4), engine.sub_count);
    try std.testing.expect(engine.sub_sockets[0] == null);
    try std.testing.expect(engine.sub_sockets[3] == &third_socket);
    try std.testing.expectEqual(@as(u16, 0), engine.sub_topic_ids[3]);
    try std.testing.expectEqual(@as(u16, 1), engine.topic_subscriber_counts[0]);

    // The outer frame ends; the next publish skips the tombstones, then
    // compacts and sweeps the gamma topic that became empty.
    engine.publish_depth = 0;
    try std.testing.expectEqual(@as(usize, 1), engine.publish("beta", "b", true));
    try std.testing.expectEqual(@as(usize, 2), engine.sub_count);
    try std.testing.expectEqual(@as(usize, 0), engine.retired_subscriptions);
    try std.testing.expect(!engine.empty_topic_pending);
    try std.testing.expectEqual(@as(usize, 2), engine.topic_count);
    try std.testing.expect(engine.sub_sockets[0] == &second_socket);
    try std.testing.expectEqual(@as(u16, 1), engine.sub_topic_ids[0]);
    try std.testing.expect(engine.sub_sockets[1] == &third_socket);
    try std.testing.expectEqual(@as(u16, 0), engine.sub_topic_ids[1]);
    try std.testing.expect(engine.sub_sockets[2] == null);
    try std.testing.expect(engine.sub_sockets[3] == null);

    // Retired sockets saw nothing. The mid-frame alpha subscription receives
    // only the later alpha publish, and the beta subscriber never receives
    // alpha through a remapped topic id.
    try std.testing.expectEqual(@as(usize, 0), first_conn.write_len);
    try std.testing.expect(second_conn.write_len > 0);
    const beta_bytes = second_conn.write_len;
    try std.testing.expectEqual(@as(usize, 1), engine.publish("alpha", "a", true));
    try std.testing.expectEqual(@as(usize, 0), first_conn.write_len);
    try std.testing.expectEqual(beta_bytes, second_conn.write_len);
    try std.testing.expect(third_conn.write_len > 0);
}

test "ws: publish visits only the live subscribers of one topic" {
    var engine = PubSubEngine{};
    var hot_conns: [3]TcpConnection = undefined;
    var hot_sockets: [3]WebSocket = undefined;
    var hot_writes: [3][64]u8 = undefined;
    for (0..3) |index| {
        try init_pubsub_socket(&hot_sockets[index], &hot_conns[index], &hot_writes[index]);
        try engine.subscribe(&hot_sockets[index], "hot");
    }

    var cold_conn: TcpConnection = undefined;
    var cold_socket: WebSocket = undefined;
    var cold_write: [64]u8 = undefined;
    try init_pubsub_socket(&cold_socket, &cold_conn, &cold_write);
    for (0..64) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "cold-{d}", .{index});
        try engine.subscribe(&cold_socket, name);
    }

    engine.publish_visits = 0;
    try std.testing.expectEqual(@as(usize, 3), engine.publish("hot", "x", true));
    try std.testing.expectEqual(@as(usize, 3), engine.publish_visits);
    try std.testing.expectEqual(@as(usize, 0), cold_conn.write_len);

    // A failed send must advance even at the head or the captured tail.
    hot_conns[0].write_len = hot_writes[0].len;
    hot_conns[2].write_len = hot_writes[2].len;
    engine.publish_visits = 0;
    try std.testing.expectEqual(1, engine.publish("hot", "next", true));
    try std.testing.expectEqual(3, engine.publish_visits);
    try std.testing.expectEqual(0, engine.publish_depth);

    // Emptying the topic frees its id; reuse must not deliver to any old row.
    for (&hot_sockets) |*socket| {
        try std.testing.expect(engine.unsubscribe(socket, "hot"));
    }
    try std.testing.expectEqual(@as(usize, 64), engine.topic_count);
    var replacement_conn: TcpConnection = undefined;
    var replacement_socket: WebSocket = undefined;
    var replacement_write: [64]u8 = undefined;
    try init_pubsub_socket(&replacement_socket, &replacement_conn, &replacement_write);
    try engine.subscribe(&replacement_socket, "hot");
    const hot_bytes = hot_conns[1].write_len;
    try std.testing.expectEqual(@as(usize, 1), engine.publish("hot", "y", true));
    try std.testing.expectEqual(hot_bytes, hot_conns[1].write_len);
    try std.testing.expect(replacement_conn.write_len > 0);
}

test "ws: pubsub index rebuild during churn keeps subscriptions distinct" {
    var engine = PubSubEngine{};
    var first_conn: TcpConnection = undefined;
    var first_socket: WebSocket = undefined;
    var first_write: [64]u8 = undefined;
    try init_pubsub_socket(&first_socket, &first_conn, &first_write);
    var second_conn: TcpConnection = undefined;
    var second_socket: WebSocket = undefined;
    var second_write: [64]u8 = undefined;
    try init_pubsub_socket(&second_socket, &second_conn, &second_write);

    // Cross the tombstone threshold so the next insert rebuilds the index.
    var cycles: usize = 0;
    while (cycles < 4_200) : (cycles += 1) {
        try engine.subscribe(&first_socket, "churn");
        try std.testing.expect(engine.unsubscribe(&first_socket, "churn"));
    }

    try engine.subscribe(&first_socket, "shared");
    try engine.subscribe(&second_socket, "shared");
    try std.testing.expect(engine.unsubscribe(&first_socket, "shared"));
    // A stale duplicate index entry would make this subscribe look present and
    // leave the first socket silently unsubscribed.
    try engine.subscribe(&first_socket, "shared");
    try std.testing.expectEqual(@as(usize, 2), engine.publish("shared", "z", true));
    try std.testing.expect(first_conn.write_len > 0);
    try std.testing.expect(second_conn.write_len > 0);
}

test "ws: fragmented message completes with an empty continuation" {
    const Capture = struct {
        var calls: usize = 0;
        var message_len: usize = 0;
        var opcode: tachyon.OpCode = .continuation;

        fn on_message(_: *WebSocket, message: []const u8, message_opcode: tachyon.OpCode) void {
            calls += 1;
            message_len = message.len;
            opcode = message_opcode;
        }
    };

    const message_size = 4 * 1024 * 1024;
    const fragment_size = 1024;
    const masking_key = [_]u8{ 1, 2, 3, 4 };
    const message_buffer = try std.testing.allocator.alloc(u8, message_size);
    defer std.testing.allocator.free(message_buffer);

    var tcp_conn = TcpConnection{
        .socket = undefined,
        .ws_message_buffer = message_buffer,
    };
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{
            .message = Capture.on_message,
            .max_frame_size = message_size,
            .max_message_size = message_size,
        },
        .initialized = true,
    };
    try ws.init_protocol();

    var wire: [tachyon.MaxHeadSize + fragment_size]u8 = undefined;
    for (0..message_size / fragment_size) |fragment_index| {
        const opcode: tachyon.OpCode = if (fragment_index == 0) .text else .continuation;
        const header_len = try tachyon.zslay.encode_header(
            &wire,
            .{
                .payload_len = 126,
                .mask = true,
                .opcode = @backingInt(opcode),
                .rsv3 = false,
                .rsv2 = false,
                .rsv1 = false,
                .fin = false,
            },
            fragment_size,
            masking_key,
        );
        @memset(wire[header_len .. header_len + fragment_size], '*');
        mask.apply(wire[header_len .. header_len + fragment_size], masking_key, 0);
        ws.on_data(wire[0 .. header_len + fragment_size]);
    }

    const final_header_len = try tachyon.zslay.encode_header(
        &wire,
        .{
            .payload_len = 0,
            .mask = true,
            .opcode = @backingInt(tachyon.OpCode.continuation),
            .rsv3 = false,
            .rsv2 = false,
            .rsv1 = false,
            .fin = true,
        },
        0,
        masking_key,
    );
    ws.on_data(wire[0..final_header_len]);

    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
    try std.testing.expectEqual(message_size, Capture.message_len);
    try std.testing.expectEqual(tachyon.OpCode.text, Capture.opcode);
}

test "ws: invalid UTF-8 is terminal and suppresses later dispatch" {
    const Capture = struct {
        var calls: usize = 0;

        fn on_message(_: *WebSocket, _: []const u8, _: tachyon.OpCode) void {
            calls += 1;
        }
    };

    var message_buffer: [64]u8 = undefined;
    var write_queue: [128]u8 = undefined;
    var tcp_conn = TcpConnection{
        .socket = undefined,
        .ws_message_buffer = &message_buffer,
        .write_queue = &write_queue,
        // Keep the close frame in the ring instead of arming a socket write.
        .is_writing = true,
    };
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{
            .message = Capture.on_message,
            .max_frame_size = 64,
            .max_message_size = 64,
        },
        .initialized = true,
    };
    try ws.init_protocol();

    const masking_key = [_]u8{ 1, 2, 3, 4 };
    var wire: [16]u8 = undefined;

    // A complete masked text frame whose payload is invalid UTF-8.
    const invalid_len = try tachyon.zslay.encode_header(
        &wire,
        .{
            .payload_len = 1,
            .mask = true,
            .opcode = @backingInt(tachyon.OpCode.text),
            .rsv3 = false,
            .rsv2 = false,
            .rsv1 = false,
            .fin = true,
        },
        1,
        masking_key,
    );
    wire[invalid_len] = 0xff ^ masking_key[0];

    Capture.calls = 0;
    ws.on_data(wire[0 .. invalid_len + 1]);
    try std.testing.expect(ws.failed);
    try std.testing.expect(ws.close_sent);
    try std.testing.expectEqual(@as(usize, 0), Capture.calls);

    // A valid frame after the failure must never reach the application.
    const valid_len = try tachyon.zslay.encode_header(
        &wire,
        .{
            .payload_len = 1,
            .mask = true,
            .opcode = @backingInt(tachyon.OpCode.text),
            .rsv3 = false,
            .rsv2 = false,
            .rsv1 = false,
            .fin = true,
        },
        1,
        masking_key,
    );
    wire[valid_len] = 'a' ^ masking_key[0];
    ws.on_data(wire[0 .. valid_len + 1]);
    try std.testing.expectEqual(@as(usize, 0), Capture.calls);
}

test "handshake: negotiates bounded no-context permessage-deflate" {
    const negotiated = handshake.negotiate_permessage_deflate(
        "foo, permessage-deflate; client_max_window_bits=12; server_max_window_bits=15",
    ) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(?u4, 15), negotiated.server_max_window_bits);
    try std.testing.expectEqual(@as(?u4, 12), negotiated.client_max_window_bits);

    var output: [192]u8 = undefined;
    const response = try handshake.format_permessage_deflate_response(negotiated, &output);
    try std.testing.expectEqualStrings(
        "Sec-WebSocket-Extensions: permessage-deflate" ++
            "; server_no_context_takeover" ++
            "; client_no_context_takeover" ++
            "; server_max_window_bits=15" ++
            "; client_max_window_bits=12\r\n",
        response,
    );
}

test "handshake: ignores malformed permessage-deflate offers" {
    try std.testing.expectEqual(
        null,
        handshake.negotiate_permessage_deflate("permessage-deflate; client_max_window_bits=7"),
    );
    try std.testing.expectEqual(
        null,
        handshake.negotiate_permessage_deflate(
            "permessage-deflate; client_no_context_takeover; client_no_context_takeover",
        ),
    );
    try std.testing.expectEqual(
        null,
        handshake.negotiate_permessage_deflate("permessage-deflate; unknown=value"),
    );
}

test "handshake: declines an 8-bit server compression window" {
    try std.testing.expectEqual(
        null,
        handshake.negotiate_permessage_deflate(
            "permessage-deflate; server_max_window_bits=8",
        ),
    );

    const fallback = handshake.negotiate_permessage_deflate(
        "permessage-deflate; server_max_window_bits=8, permessage-deflate",
    );
    try std.testing.expect(fallback != null);
}

test "deflate: accepts client window 8 and bounds decoded output" {
    const negotiated = handshake.negotiate_permessage_deflate(
        "permessage-deflate; client_max_window_bits=8",
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u4, 8), negotiated.client_max_window_bits);

    const expected = @import("test_support").repeat_fixture("client-window-eight-", 8);
    const compressed = [_]u8{
        0x4a, 0xce, 0xc9, 0x4c, 0xcd, 0x2b, 0xd1, 0x2d, 0xcf,
        0xcc, 0x4b, 0xc9, 0x2f, 0xd7, 0x4d, 0xcd, 0x4c, 0xcf,
        0x28, 0xd1, 0x4d, 0x1e, 0x44, 0x62, 0x00, 0x00,
    };

    var context = try deflate.Context.init();
    defer context.deinit();
    var scratch: [compressed.len]u8 = undefined;
    @memcpy(scratch[0..compressed.len], &compressed);
    var output: [expected.len]u8 = undefined;
    const restored = try context.decompress_message_window(scratch[0..compressed.len], &output, 8);
    try std.testing.expectEqualStrings(expected, restored);

    @memcpy(scratch[0..compressed.len], &compressed);
    var bounded_output: [expected.len - 1]u8 = undefined;
    try std.testing.expectError(
        error.OutputTooLarge,
        context.decompress_message_window(scratch[0..compressed.len], &bounded_output, 8),
    );
}

test "deflate: per-message round trip uses caller-owned storage" {
    var context = try deflate.Context.init();
    defer context.deinit();

    const input = @import("test_support").repeat_fixture("bounded per-message deflate payload", 8);
    const bound = try deflate.worst_case_scratch_bound(input.len);
    const scratch = try std.testing.allocator.alloc(u8, bound);
    defer std.testing.allocator.free(scratch);
    const output = try std.testing.allocator.alloc(u8, input.len);
    defer std.testing.allocator.free(output);

    const compressed = try context.compress_message_window(input, scratch, 15);
    const restored = try context.decompress_message_window(compressed, output, 15);
    try std.testing.expectEqualStrings(input, restored);
}

test "deflate: negotiated small windows round trip" {
    var context = try deflate.Context.init();
    defer context.deinit();

    const input = @import("test_support").repeat_fixture("small-window payload", 32);
    const bound = try deflate.worst_case_scratch_bound(input.len);
    const scratch = try std.testing.allocator.alloc(u8, bound);
    defer std.testing.allocator.free(scratch);
    const output = try std.testing.allocator.alloc(u8, input.len);
    defer std.testing.allocator.free(output);

    var window_bits: u4 = 9;
    while (window_bits <= 14) : (window_bits += 1) {
        const compressed = try context.compress_message_window(input, scratch, window_bits);
        const restored = try context.decompress_message_window(compressed, output, 15);
        try std.testing.expectEqualStrings(input, restored);
    }
}

test "deflate: expansion is bounded by output capacity" {
    var context = try deflate.Context.init();
    defer context.deinit();

    const input = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const bound = try deflate.worst_case_scratch_bound(input.len);
    const scratch = try std.testing.allocator.alloc(u8, bound);
    defer std.testing.allocator.free(scratch);

    const compressed = try context.compress_message_window(input, scratch, 15);
    var output: [4]u8 = undefined;
    try std.testing.expectError(
        error.OutputTooLarge,
        context.decompress_message_window(compressed, &output, 15),
    );
}

test "deflate: malformed input is rejected" {
    var context = try deflate.Context.init();
    defer context.deinit();

    var scratch: [64]u8 = undefined;
    @memcpy(scratch[0..4], &[_]u8{ 0xff, 0xff, 0xff, 0xff });
    var output: [64]u8 = undefined;
    try std.testing.expectError(
        error.InvalidCompressedData,
        context.decompress_message_window(scratch[0..4], &output, 15),
    );
}

test "websocket validates outgoing application frames" {
    try ws_socket.validate_outgoing_payload("valid", .text);
    try ws_socket.validate_outgoing_payload("", .close);
    try std.testing.expectError(
        error.InvalidUtf8,
        ws_socket.validate_outgoing_payload(&.{ 0xc0, 0x80 }, .text),
    );
    try std.testing.expectError(
        error.InvalidOpcode,
        ws_socket.validate_outgoing_payload("", .continuation),
    );
    try std.testing.expectError(
        error.InvalidCloseFrame,
        ws_socket.validate_outgoing_payload(&.{0x03}, .close),
    );
    try std.testing.expectError(
        error.InvalidUtf8,
        ws_socket.validate_outgoing_payload(&.{ 0x03, 0xe8, 0xc0, 0x80 }, .close),
    );
    // 1005 is reserved and must never appear on the wire.
    try std.testing.expectError(
        error.InvalidCloseFrame,
        ws_socket.validate_outgoing_payload(&.{ 0x03, 0xed }, .close),
    );
    // 1012 service_restart is IANA-registered and accepted.
    try ws_socket.validate_outgoing_payload(&.{ 0x03, 0xf4 }, .close);
    // Close control frames stay bounded even though zslay has no length limit.
    // Use valid code 1012 and ASCII reason so only the bound can reject it.
    try std.testing.expectError(
        error.InvalidCloseFrame,
        ws_socket.validate_outgoing_payload(&([_]u8{ 0x03, 0xf4 } ++ (@as([124]u8, @splat('a')))), .close),
    );
    try std.testing.expectError(
        error.ControlFrameTooLarge,
        ws_socket.validate_outgoing_payload(&(@as([126]u8, @splat(0))), .ping),
    );
}

test "handshake: validates RFC 8441 extended connect version" {
    try handshake.validate_extended_connect("13");
    try handshake.validate_extended_connect(" 13 ");
    try std.testing.expectError(
        error.MissingVersion,
        handshake.validate_extended_connect(null),
    );
    try std.testing.expectError(
        error.UnsupportedVersion,
        handshake.validate_extended_connect("8"),
    );
}

test "ws: terminate is a no-op once the socket is deinitialized" {
    var tcp_conn = TcpConnection{ .socket = undefined };
    var ws = WebSocket{ .conn = &tcp_conn, .initialized = true };

    ws.deinit();
    try std.testing.expect(!ws.initialized);

    // The transport already closed during deinit; a second terminate must not
    // fall through to the HTTP/1 TCP close path.
    ws.terminate();
    try std.testing.expect(!tcp_conn.closing);
}

test "ws: peer close completes the HTTP/1 close handshake after flush" {
    var write_queue: [128]u8 = undefined;
    var tcp_conn = TcpConnection{
        .socket = undefined,
        .write_queue = &write_queue,
        .is_writing = true,
    };
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{ .max_frame_size = 64, .max_message_size = 64 },
        .initialized = true,
    };
    try ws.init_protocol();

    const masking_key = [_]u8{ 1, 2, 3, 4 };
    var wire: [16]u8 = undefined;
    const header_len = try tachyon.zslay.encode_header(
        &wire,
        .{
            .payload_len = 2,
            .mask = true,
            .opcode = @backingInt(tachyon.OpCode.close),
            .rsv3 = false,
            .rsv2 = false,
            .rsv1 = false,
            .fin = true,
        },
        2,
        masking_key,
    );
    wire[header_len] = 0x03 ^ masking_key[0];
    wire[header_len + 1] = 0xe8 ^ masking_key[1];

    ws.on_data(wire[0 .. header_len + 2]);

    try std.testing.expect(ws.close_received);
    try std.testing.expect(ws.close_sent);
    try std.testing.expect(tcp_conn.close_when_drained);
    try std.testing.expect(!tcp_conn.closing);
}

/// Fills `destination` with deterministic high-entropy bytes so DEFLATE has no
/// choice but to expand them.
fn fill_incompressible(destination: []u8) void {
    var counter: u64 = 0;
    var offset: usize = 0;
    while (offset < destination.len) : (counter += 1) {
        var seed: [8]u8 = undefined;
        std.mem.writeInt(u64, &seed, counter, .little);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&seed, &digest, .{});
        const take = @min(digest.len, destination.len - offset);
        @memcpy(destination[offset .. offset + take], digest[0..take]);
        offset += take;
    }
}

/// Connection stub with compression scratch and a write ring as the only sink.
fn compression_connection(
    write_queue: []u8,
    message_buffer: []u8,
    compression_buffer: []u8,
    compression_output: []u8,
    context: *deflate.Context,
) TcpConnection {
    return .{
        .socket = undefined,
        .write_queue = write_queue,
        .ws_message_buffer = message_buffer,
        .ws_compression_buffer = compression_buffer,
        .ws_compression_output_buffer = compression_output,
        .ws_deflate = context,
        .is_writing = true,
    };
}

/// Serializes one masked client frame, optionally with the negotiated RSV1 bit.
fn write_masked_client_frame(
    wire: []u8,
    opcode: tachyon.OpCode,
    payload: []const u8,
    fin: bool,
    rsv1: bool,
    masking_key: tachyon.MaskingKey,
) !usize {
    std.debug.assert(payload.len < 126);
    const header_len = try tachyon.zslay.encode_header_with_options(
        wire,
        .{
            .payload_len = @intCast(payload.len),
            .mask = true,
            .opcode = @backingInt(opcode),
            .rsv3 = false,
            .rsv2 = false,
            .rsv1 = rsv1,
            .fin = fin,
        },
        payload.len,
        masking_key,
        .{ .allow_rsv1 = rsv1 },
    );
    @memcpy(wire[header_len .. header_len + payload.len], payload);
    mask.apply(wire[header_len .. header_len + payload.len], masking_key, 0);
    return header_len + payload.len;
}

/// Loads one encoded masked header through zslay's staged header read.
fn load_masked_header(conn: *tachyon.zslay.Conn, header: []const u8) !void {
    std.debug.assert(header.len >= 2);
    try std.testing.expectEqual(tachyon.zslay.RxAction.need_header, try conn.advance_rx());
    @memcpy(conn.get_header_buffer(), header[0..2]);
    try conn.advance_header_read(2);
    if (header.len == 2) return;
    try std.testing.expectEqual(tachyon.zslay.RxAction.need_header, try conn.advance_rx());
    @memcpy(conn.get_header_buffer(), header[2..]);
    try conn.advance_header_read(header.len - 2);
}

test "ws: compressed send falls back to the raw payload at the frame limit" {
    var write_queue: [512]u8 = undefined;
    var message_buffer: [256]u8 = undefined;
    var compression_buffer: [256]u8 = undefined;
    var compression_output: [try deflate.worst_case_scratch_bound(256)]u8 = undefined;
    var context = try deflate.Context.init();
    defer context.deinit();

    var tcp_conn = compression_connection(
        &write_queue,
        &message_buffer,
        &compression_buffer,
        &compression_output,
        &context,
    );
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{ .max_frame_size = 64, .max_message_size = 256 },
        .initialized = true,
        .permessage_deflate = .{},
    };
    try ws.init_protocol();

    var payload: [64]u8 = undefined;
    fill_incompressible(&payload);
    const compressed = try context.compress_message_window(&payload, &compression_output, 15);
    try std.testing.expect(compressed.len > ws.behavior.max_frame_size);

    try ws.send(&payload, .binary);

    try std.testing.expectEqual(@as(usize, 2 + payload.len), tcp_conn.write_len);
    // FIN + binary without RSV1: the raw payload was sent in place.
    try std.testing.expectEqual(@as(u8, 0x82), write_queue[0]);
    try std.testing.expectEqual(@as(u8, payload.len), write_queue[1]);
    try std.testing.expectEqualSlices(
        u8,
        &payload,
        write_queue[2 .. 2 + payload.len],
    );
}

test "ws: compressed send rejects a payload no frame can carry" {
    var write_queue: [512]u8 = undefined;
    var message_buffer: [256]u8 = undefined;
    var compression_buffer: [256]u8 = undefined;
    var compression_output: [try deflate.worst_case_scratch_bound(256)]u8 = undefined;
    var context = try deflate.Context.init();
    defer context.deinit();

    var tcp_conn = compression_connection(
        &write_queue,
        &message_buffer,
        &compression_buffer,
        &compression_output,
        &context,
    );
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{ .max_frame_size = 64, .max_message_size = 256 },
        .initialized = true,
        .permessage_deflate = .{},
    };
    try ws.init_protocol();

    var payload: [65]u8 = undefined;
    fill_incompressible(&payload);

    try std.testing.expectError(error.PayloadTooLarge, ws.send(&payload, .binary));
    try std.testing.expectEqual(@as(usize, 0), tcp_conn.write_len);
}

test "ws: compressed send still marks RSV1 when the compressed form fits" {
    var write_queue: [512]u8 = undefined;
    var message_buffer: [256]u8 = undefined;
    var compression_buffer: [256]u8 = undefined;
    var compression_output: [try deflate.worst_case_scratch_bound(256)]u8 = undefined;
    var context = try deflate.Context.init();
    defer context.deinit();

    var tcp_conn = compression_connection(
        &write_queue,
        &message_buffer,
        &compression_buffer,
        &compression_output,
        &context,
    );
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{ .max_frame_size = 256, .max_message_size = 256 },
        .initialized = true,
        .permessage_deflate = .{},
    };
    try ws.init_protocol();

    const payload = @import("test_support").repeat_fixture("compressible payload ", 4);
    try ws.send(payload, .binary);

    try std.testing.expect(write_queue[0] & 0x40 != 0);
}

test "ws: zslay RSV1 stays strict unless the connection negotiates it" {
    var header: tachyon.zslay.FrameHeaderBuffer = undefined;
    const masking_key = [_]u8{ 1, 2, 3, 4 };
    const header_len = try tachyon.zslay.encode_header_with_options(
        &header,
        .{
            .payload_len = 0,
            .mask = true,
            .opcode = @backingInt(tachyon.OpCode.text),
            .rsv3 = false,
            .rsv2 = false,
            .rsv1 = true,
            .fin = true,
        },
        0,
        masking_key,
        .{ .allow_rsv1 = true },
    );

    var strict_nodes: [1]tachyon.zslay.FrameNode = undefined;
    var strict = try tachyon.zslay.Conn.init(&strict_nodes, .{
        .role = .server,
        .max_frame_len = 64,
        .max_message_len = 64,
    });
    try load_masked_header(&strict, header[0..header_len]);
    try std.testing.expectError(error.ProtocolError, strict.advance_rx());

    var negotiated_nodes: [1]tachyon.zslay.FrameNode = undefined;
    var negotiated = try tachyon.zslay.Conn.init(&negotiated_nodes, .{
        .role = .server,
        .max_frame_len = 64,
        .max_message_len = 64,
        .allow_rsv1 = true,
    });
    try load_masked_header(&negotiated, header[0..header_len]);
    try std.testing.expectEqual(tachyon.zslay.RxAction.emit_frame, try negotiated.advance_rx());
}

test "ws: compressed RSV1 frames require negotiated permessage-deflate" {
    const Capture = struct {
        var calls: usize = 0;
        var message_len: usize = 0;
        var message: [64]u8 = undefined;

        fn reset() void {
            calls = 0;
            message_len = 0;
        }

        fn on_message(_: *WebSocket, payload: []const u8, _: tachyon.OpCode) void {
            calls += 1;
            message_len = payload.len;
            @memcpy(message[0..payload.len], payload);
        }
    };

    var context = try deflate.Context.init();
    defer context.deinit();

    const payload = "negotiated RSV1 compressed payload";
    var compression_output: [try deflate.worst_case_scratch_bound(256)]u8 = undefined;
    const compressed = try context.compress_message_window(payload, &compression_output, 15);

    const masking_key = [_]u8{ 1, 2, 3, 4 };
    var wire: [tachyon.MaxHeadSize + 128]u8 = undefined;

    var write_queue: [512]u8 = undefined;
    var message_buffer: [256]u8 = undefined;
    var compression_buffer: [256]u8 = undefined;
    var deflate_output: [256]u8 = undefined;
    var tcp_conn = compression_connection(
        &write_queue,
        &message_buffer,
        &compression_buffer,
        &deflate_output,
        &context,
    );
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{
            .message = Capture.on_message,
            .max_frame_size = 256,
            .max_message_size = 256,
        },
        .initialized = true,
        .permessage_deflate = .{},
    };
    try ws.init_protocol();

    Capture.reset();
    const accepted_len = try write_masked_client_frame(
        &wire,
        .text,
        compressed,
        true,
        true,
        masking_key,
    );
    ws.on_data(wire[0..accepted_len]);
    try std.testing.expect(!ws.failed);
    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
    try std.testing.expectEqualStrings(payload, Capture.message[0..Capture.message_len]);

    // The parser permits RSV1, but without a negotiated extension the
    // application-level check remains the authority and fails the connection.
    var rejected_queue: [512]u8 = undefined;
    var rejected_message_buffer: [256]u8 = undefined;
    var rejected_compression_buffer: [256]u8 = undefined;
    var rejected_deflate_output: [256]u8 = undefined;
    var rejected_conn = compression_connection(
        &rejected_queue,
        &rejected_message_buffer,
        &rejected_compression_buffer,
        &rejected_deflate_output,
        &context,
    );
    var rejected = WebSocket{
        .conn = &rejected_conn,
        .behavior = .{
            .message = Capture.on_message,
            .max_frame_size = 256,
            .max_message_size = 256,
        },
        .initialized = true,
    };
    rejected.z_conn = try tachyon.zslay.Conn.init(&rejected.tx_nodes, .{
        .role = .server,
        .max_frame_len = 256,
        .max_message_len = 256,
        .allow_rsv1 = true,
    });

    Capture.reset();
    const rejected_len = try write_masked_client_frame(
        &wire,
        .text,
        compressed,
        true,
        true,
        masking_key,
    );
    rejected.on_data(wire[0..rejected_len]);
    try std.testing.expect(rejected.failed);
    try std.testing.expect(rejected.close_sent);
    try std.testing.expectEqual(@as(usize, 0), Capture.calls);
    try std.testing.expectEqual(
        @as(u16, 1002),
        std.mem.readInt(u16, rejected_queue[2..4], .big),
    );
}

test "ws: RSV1 continuation frames are rejected after negotiation" {
    const Capture = struct {
        var calls: usize = 0;

        fn on_message(_: *WebSocket, _: []const u8, _: tachyon.OpCode) void {
            calls += 1;
        }
    };

    var write_queue: [512]u8 = undefined;
    var message_buffer: [256]u8 = undefined;
    var compression_buffer: [256]u8 = undefined;
    var compression_output: [try deflate.worst_case_scratch_bound(256)]u8 = undefined;
    var context = try deflate.Context.init();
    defer context.deinit();

    var tcp_conn = compression_connection(
        &write_queue,
        &message_buffer,
        &compression_buffer,
        &compression_output,
        &context,
    );
    var ws = WebSocket{
        .conn = &tcp_conn,
        .behavior = .{
            .message = Capture.on_message,
            .max_frame_size = 256,
            .max_message_size = 256,
        },
        .initialized = true,
        .permessage_deflate = .{},
    };
    try ws.init_protocol();

    const masking_key = [_]u8{ 1, 2, 3, 4 };
    var wire: [tachyon.MaxHeadSize + 128]u8 = undefined;

    // A fragmented compressed message may set RSV1 only on the first frame.
    const start_len = try write_masked_client_frame(
        &wire,
        .text,
        "",
        false,
        true,
        masking_key,
    );
    ws.on_data(wire[0..start_len]);
    try std.testing.expect(!ws.failed);

    const continuation_len = try write_masked_client_frame(
        &wire,
        .continuation,
        "",
        true,
        true,
        masking_key,
    );
    ws.on_data(wire[0..continuation_len]);
    try std.testing.expect(ws.failed);
    try std.testing.expect(ws.close_sent);
    try std.testing.expectEqual(@as(usize, 0), Capture.calls);
    try std.testing.expectEqual(
        @as(u16, 1002),
        std.mem.readInt(u16, write_queue[2..4], .big),
    );
}

test "opcode_abi_consumer" {
    const api = support.public_api;
    const wire = @import("tachyon");
    try std.testing.expect(api.Opcode == wire.OpCode);
    for ([_]api.Opcode{ .continuation, .text, .binary, .close, .ping, .pong }, [_]u8{ 0, 1, 2, 8, 9, 10 }) |op, value| {
        try std.testing.expectEqual(value, wire.opcode_to_u8(op));
    }
}

test "fragmented_masked_ping_utf8" {
    const Capture = struct {
        var delivered = false;
        fn receive(_: *WebSocket, payload: []const u8, op: @import("tachyon").OpCode) void {
            delivered = op == .text and std.mem.eql(u8, payload, "\xe2\x82\xac");
        }
    };
    var queue: [128]u8 = undefined;
    var message: [64]u8 = undefined;
    var conn: TcpConnection = undefined;
    var ws: WebSocket = undefined;
    try init_pubsub_socket(&ws, &conn, &queue);
    conn.ws_message_buffer = &message;
    ws.behavior.message = Capture.receive;
    var wire: [64]u8 = undefined;
    const key = [4]u8{ 1, 2, 3, 4 };
    var len = try write_masked_client_frame(&wire, .text, "\xe2", false, false, key);
    len += try write_masked_client_frame(wire[len..], .ping, "p", true, false, key);
    len += try write_masked_client_frame(wire[len..], .continuation, "\x82\xac", true, false, key);
    for (wire[0..len]) |*byte| ws.on_data(byte[0..1]);
    try std.testing.expectEqualStrings("\x8a\x01p", queue[0..3]);
    try std.testing.expect(Capture.delivered);
}

test "pmd_windows_caps_alias" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    var scratch: [2048]u8 = undefined;
    var out: [32]u8 = undefined;
    const msg = "stored block";
    for (9..16) |bits| {
        const compressed = try ctx.compress_message_window(msg, &scratch, @intCast(bits));
        try std.testing.expectError(error.AliasedBuffer, ctx.decompress_message_window(compressed, &scratch, 8));
        try std.testing.expectError(error.OutputTooLarge, ctx.decompress_message_window(compressed, out[0 .. msg.len - 1], 8));
        try std.testing.expectEqualStrings(msg, try ctx.decompress_message_window(compressed, out[0..msg.len], 8));
    }
}

test "pmd_windows_caps_alias RFC 7692 section 7.2.3.4 final block" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    const hello = "\xf3\x48\xcd\xc9\xc9\x07\x00\x00";
    var out: [5]u8 = undefined;
    try std.testing.expectEqualStrings("Hello", try ctx.decompress_message_window(hello, &out, 15));
    try std.testing.expectError(error.OutputTooLarge, ctx.decompress_message_window(hello, out[0..4], 15));
    try std.testing.expectError(error.InvalidCompressedData, ctx.decompress_message_window(hello ++ "\x01", &out, 15));
    try std.testing.expectError(error.InvalidCompressedData, ctx.decompress_message_window(hello ++ "\x00", &out, 15));
}

test "pmd_windows_caps_alias narrow expansion keeps data and control independent" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    var queue: [256]u8 = undefined;
    var message: [64]u8 = undefined;
    var incoming: [128]u8 = undefined;
    var outgoing: [try deflate.worst_case_scratch_bound(64)]u8 = undefined;
    var conn = compression_connection(&queue, &message, &incoming, &outgoing, &ctx);
    var ws = WebSocket{
        .conn = &conn,
        .behavior = .{ .max_frame_size = 64, .max_message_size = 64 },
        .initialized = true,
        .permessage_deflate = .{ .server_max_window_bits = 9, .client_max_window_bits = 8 },
    };
    try ws.init_protocol();
    // Distinct ASCII bytes force expansion even with distance-limited compression.
    for (&message, 32..) |*byte, value| byte.* = @intCast(value);
    try ws.send(&message, .text);
    try std.testing.expectEqualStrings("\x81\x40", queue[0..2]);
    try std.testing.expectEqualStrings(&message, queue[2..66]);
    try ws.send("ping", .ping);
    try std.testing.expectEqualStrings("\x89\x04ping", queue[66..72]);
    try std.testing.expectError(error.AliasedBuffer, ctx.compress_message_window(outgoing[0..2], &outgoing, 9));
    try std.testing.expectError(error.InvalidCompressedData, ctx.compress_message_window("x", &outgoing, 8));
}

test "pmd_windows_caps_alias inflated UTF-8 and message caps precede delivery" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    const oversized = support.repeat_fixture("a", 128);
    for ([_][]const u8{ "\xc0\x80", oversized }, [_]u16{ 1007, 1009 }) |invalid, code| {
        var queue: [128]u8 = undefined;
        var message: [64]u8 = undefined;
        var incoming: [128]u8 = undefined;
        var outgoing: [try deflate.worst_case_scratch_bound(128)]u8 = undefined;
        var conn = compression_connection(&queue, &message, &incoming, &outgoing, &ctx);
        var ws = WebSocket{
            .conn = &conn,
            .behavior = .{ .max_frame_size = 64, .max_message_size = 64 },
            .initialized = true,
            .permessage_deflate = .{},
        };
        try ws.init_protocol();
        const compressed = try ctx.compress_message_window(invalid, &outgoing, 15);
        try std.testing.expect(compressed.len < 64);
        var wire: [128]u8 = undefined;
        const len = try write_masked_client_frame(&wire, .text, compressed, true, true, .{ 1, 2, 3, 4 });
        ws.on_data(wire[0..len]);
        try std.testing.expect(ws.failed and ws.close_sent);
        try std.testing.expectEqual(code, std.mem.readInt(u16, queue[2..4], .big));
    }
}

test "handshake: overlong window parameters are ignored" {
    try std.testing.expect(handshake.negotiate_permessage_deflate("permessage-deflate; server_max_window_bits=015") == null);
}

test "fragmented_masked_ping_utf8 partial compressed data survives a ping" {
    const Capture = struct {
        var delivered = false;
        fn receive(ws: *WebSocket, payload: []const u8, op: tachyon.OpCode) void {
            ws.send(payload, op) catch return;
            delivered = op == .text and std.mem.eql(u8, payload, "Hello");
        }
    };
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    var queue: [256]u8 = undefined;
    var message: [64]u8 = undefined;
    var incoming: [128]u8 = undefined;
    var outgoing: [try deflate.worst_case_scratch_bound(64)]u8 = undefined;
    var conn = compression_connection(&queue, &message, &incoming, &outgoing, &ctx);
    var ws = WebSocket{
        .conn = &conn,
        .behavior = .{ .message = Capture.receive, .max_frame_size = 64, .max_message_size = 64 },
        .initialized = true,
        .permessage_deflate = .{},
    };
    try ws.init_protocol();
    const key = [4]u8{ 1, 2, 3, 4 };
    var wire: [128]u8 = undefined;
    var len = try write_masked_client_frame(&wire, .text, "\xf3\x48", false, true, key);
    len += try write_masked_client_frame(wire[len..], .ping, "p", true, false, key);
    for (wire[0..len]) |*byte| ws.on_data(byte[0..1]);
    try std.testing.expect(ws.reader.is_compressed());
    try std.testing.expectEqualStrings("\x8a\x01p", queue[0..3]);
    len = try write_masked_client_frame(&wire, .continuation, "\xcd\xc9\xc9\x07\x00\x00", true, false, key);
    for (wire[0..len]) |*byte| ws.on_data(byte[0..1]);
    try std.testing.expect(ws.reader.is_idle());
    try std.testing.expect(Capture.delivered);
    try std.testing.expectEqual(@as(u8, 0xc1), queue[3]);
}

test "ws review: compressible messages cross the frame cap with every negotiated server window" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    var message: [128]u8 = @splat('a');
    var incoming: [128]u8 = undefined;
    var outgoing: [try deflate.worst_case_scratch_bound(128)]u8 = undefined;
    var queue: [256]u8 = undefined;
    for (9..16) |bits| {
        var conn = compression_connection(&queue, &message, &incoming, &outgoing, &ctx);
        var ws = WebSocket{
            .conn = &conn,
            .behavior = .{ .max_frame_size = 64, .max_message_size = 128 },
            .initialized = true,
            .permessage_deflate = .{ .server_max_window_bits = @intCast(bits) },
        };
        try ws.init_protocol();
        try ws.send(&message, .text);
        try std.testing.expectEqual(@as(u8, 0xc1), queue[0]);
        try std.testing.expect(queue[1] <= 64);
        try std.testing.expectEqual(@as(usize, queue[1]) + 2, conn.write_len);
        const decoded = try ctx.decompress_message_window(queue[2..conn.write_len], &incoming, @intCast(bits));
        try std.testing.expectEqualStrings(&message, decoded);
        const first = conn.write_len;
        try ws.send(&message, .text);
        try std.testing.expectEqualStrings(queue[0..first], queue[first..conn.write_len]);
    }
}

test "ws review: impossible nonfinal text prefixes immediately close with 1007" {
    for ([_]u8{ 0xc0, 0xc1, 0xf5, 0xf6, 0xf7, 0xf8, 0xff, 0x80 }) |lead| {
        var queue: [128]u8 = undefined;
        var message: [64]u8 = undefined;
        var conn: TcpConnection = undefined;
        var ws: WebSocket = undefined;
        try init_pubsub_socket(&ws, &conn, &queue);
        conn.ws_message_buffer = &message;
        var wire = [_]u8{ 0x01, 0x81, 0, 0, 0, 0, lead };
        ws.on_data(&wire);
        try std.testing.expect(ws.failed and ws.close_sent);
        try std.testing.expectEqual(@as(u16, 1007), std.mem.readInt(u16, queue[2..4], .big));
    }
}

test "ws review: valid incomplete UTF-8 boundaries can finish in later reads" {
    for ([_][]const u8{ "\xc2\x80", "\xdf\xbf", "\xe0\xa0\x80", "\xed\x9f\xbf", "\xf0\x90\x80\x80", "\xf4\x8f\xbf\xbf" }) |bytes| {
        var state: utf8.State = .{};
        for (bytes) |*byte| state = utf8.validate_chunk(state, byte[0..1]) orelse return error.TestUnexpectedResult;
        try std.testing.expect(utf8.is_complete(state));
    }
}

test "ws review: exact fit selects RSV1 and overflow leaves the queue unchanged" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    var message: [128]u8 = @splat('a');
    var noise: [128]u8 = undefined;
    fill_incompressible(&noise);
    var incoming: [128]u8 = undefined;
    var outgoing: [try deflate.worst_case_scratch_bound(128)]u8 = undefined;
    var queue: [256]u8 = undefined;
    for (9..16) |bits| {
        const window: u4 = @intCast(bits);
        try std.testing.expectError(error.BufferTooSmall, ctx.compress_message_window(&message, outgoing[0 .. outgoing.len - 1], window));
        try std.testing.expectEqualStrings("\x00", try ctx.compress_message_window("", outgoing[0..1], window));
        const compressed = try ctx.compress_message_window(&message, &outgoing, window);
        try std.testing.expect(compressed.len > 1 and compressed.len < 64);
        if (window == 9) try std.testing.expectEqual(@as(usize, 6), compressed.len);
        var conn = compression_connection(&queue, &message, &incoming, &outgoing, &ctx);
        var ws = WebSocket{
            .conn = &conn,
            .behavior = .{ .max_frame_size = compressed.len, .max_message_size = 128 },
            .initialized = true,
            .permessage_deflate = .{ .server_max_window_bits = window },
        };
        try ws.init_protocol();
        try ws.send(&message, .binary);
        try std.testing.expectEqual(@as(u8, 0xc2), queue[0]);
        try std.testing.expectEqual(compressed.len + 2, conn.write_len);
        const written = conn.write_len;
        try std.testing.expectError(error.PayloadTooLarge, ws.send(&noise, .binary));
        ws.behavior.max_frame_size -= 1;
        try ws.init_protocol();
        try std.testing.expectError(error.PayloadTooLarge, ws.send(&message, .binary));
        try std.testing.expectEqual(written, conn.write_len);
        try std.testing.expectError(error.AliasedBuffer, ctx.compress_message_window(outgoing[0..128], &outgoing, window));
    }
}

test "ws review: reject restricted second bytes even on a split frame" {
    for ([_][2]u8{ .{ 0xe0, 0x9f }, .{ 0xed, 0xa0 }, .{ 0xf0, 0x8f }, .{ 0xf4, 0x90 } }) |prefix| {
        var queue: [128]u8 = undefined;
        var message: [64]u8 = undefined;
        var conn: TcpConnection = undefined;
        var ws: WebSocket = undefined;
        try init_pubsub_socket(&ws, &conn, &queue);
        conn.ws_message_buffer = &message;
        var wire = [_]u8{ 0x01, 0x83, 0, 0, 0, 0, prefix[0], prefix[1] };
        ws.on_data(wire[0..7]);
        try std.testing.expect(!ws.failed);
        ws.on_data(wire[7..]);
        try std.testing.expect(ws.failed and ws.close_sent);
        try std.testing.expectEqual(@as(u16, 1007), std.mem.readInt(u16, queue[2..4], .big));
    }
}

test "ws review: native masking handles misaligned vector tails at position wrap" {
    var direct: [130]u8 = @splat(0x55);
    var reference = direct;
    const key = [4]u8{ 7, 9, 11, 13 };
    for ([_]usize{ 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129 }) |len| {
        const pos = std.math.maxInt(u64) - @as(u64, @intCast(len % 4));
        mask.apply(direct[1..][0..len], key, pos);
        mask.apply_scalar(reference[1..][0..len], key, pos);
        try std.testing.expectEqualSlices(u8, &reference, &direct);
    }
}

test "ws review: narrow and full window chat message fits the ring including its frame header" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    for ([_]u4{ 9, 15 }) |window| {
        var message: [32768]u8 = @splat('a');
        var incoming: [message.len]u8 = undefined;
        var outgoing: [try deflate.worst_case_scratch_bound(message.len)]u8 = undefined;
        var queue: [message.len]u8 = undefined;
        var conn = compression_connection(&queue, &message, &incoming, &outgoing, &ctx);
        var ws = WebSocket{
            .conn = &conn,
            .behavior = .{ .max_frame_size = message.len, .max_message_size = message.len },
            .initialized = true,
            .permessage_deflate = .{ .server_max_window_bits = window },
        };
        try ws.init_protocol();
        try ws.send(&message, .text);
        try std.testing.expectEqualStrings("\xc1\x2f", queue[0..2]);
        try std.testing.expectEqual(@as(usize, 49), conn.write_len);
        try std.testing.expectEqualStrings(&message, try ctx.decompress_message_window(queue[2..49], &incoming, window));
        conn.write_len = queue.len - 48;
        try std.testing.expectError(error.WouldBlock, ws.send(&message, .text));
        try std.testing.expectEqual(queue.len - 48, conn.write_len);
        conn.write_len -= 1;
        try ws.send(&message, .text);
        try std.testing.expectEqual(queue.len, conn.write_len);
        try std.testing.expectEqualStrings(queue[0..49], queue[queue.len - 49 ..]);
    }
}

test "deflate: full window rejects cross-codec storage aliases before writing" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    var scratch: [try deflate.worst_case_scratch_bound(1)]u8 = undefined;
    const shared = std.mem.asBytes(&ctx.storage.decoder);
    shared[0] = 'a';
    try std.testing.expectError(error.AliasedBuffer, ctx.compress_message_window(shared[0..1], &scratch, 15));
    try std.testing.expectError(error.AliasedBuffer, ctx.compress_message_window("b", shared, 15));
    try std.testing.expectEqual(@as(u8, 'a'), shared[0]);
}

test "deflate: full window fits exact scratch and resets for a fresh peer after errors" {
    var ctx = try deflate.Context.init();
    defer ctx.deinit();
    const size = 4 * 1024 * 1024;
    const message = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(message);
    const output = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(output);
    const scratch = try std.testing.allocator.alloc(u8, try deflate.worst_case_scratch_bound(size));
    defer std.testing.allocator.free(scratch);
    fill_incompressible(message);
    for ([_]usize{ size, 1024, 1024, 128, 1 }) |len| {
        const bound = try deflate.worst_case_scratch_bound(len);
        try std.testing.expectError(error.BufferTooSmall, ctx.compress_message_window(message[0..len], scratch[0 .. bound - 1], 15));
        const encoded = try ctx.compress_message_window(message[0..len], scratch[0..bound], 15);
        var peer = try deflate.Context.init();
        defer peer.deinit();
        try std.testing.expectError(error.OutputTooLarge, peer.decompress_message_window(encoded, output[0 .. len - 1], 15));
        const decoded = try peer.decompress_message_window(encoded, output[0..len], 15);
        try std.testing.expectEqualSlices(u8, message[0..len], decoded);
    }
}

test "deflate: teardown accepts released streams and rejects inconsistent state" {
    const c = @import("c");
    var stream = std.mem.zeroes(c.z_stream);
    try std.testing.expectEqual(c.Z_OK, c.deflateInit2(&stream, 6, c.Z_DEFLATED, -15, 5, c.Z_DEFAULT_STRATEGY));
    const unused = c.deflateEnd(&stream);
    try std.testing.expectEqual(c.Z_OK, unused);
    try std.testing.expect(deflate.encoder_released(unused));

    try std.testing.expectEqual(c.Z_OK, c.deflateInit2(&stream, 6, c.Z_DEFLATED, -15, 5, c.Z_DEFAULT_STRATEGY));
    var output: [32]u8 = undefined;
    stream.next_out = &output;
    stream.avail_out = output.len;
    const flushed = c.deflate(&stream, c.Z_SYNC_FLUSH);
    const unfinished = c.deflateEnd(&stream);
    try std.testing.expectEqual(c.Z_OK, flushed);
    try std.testing.expectEqual(c.Z_DATA_ERROR, unfinished);
    try std.testing.expect(deflate.encoder_released(unfinished));

    const invalid = c.deflateEnd(&stream);
    try std.testing.expectEqual(c.Z_STREAM_ERROR, invalid);
    try std.testing.expect(!deflate.encoder_released(invalid));
}

const std = @import("std");
const tcp = @import("../core/tcp.zig");
const tcp_file = @import("../core/tcp_file.zig");
const TcpConnection = tcp.TcpConnection;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const Http2Callbacks = @import("../http2/server.zig").Callbacks;
const radix = @import("../router/radix.zig");
const WsBehavior = radix.WsBehavior;
const tachyon = @import("tachyon");
const dev_log = @import("../observability/dev_log.zig");
const handshake = @import("handshake.zig");
const mask = @import("mask.zig");
const utf8 = @import("utf8.zig");
const PubSubEngine = @import("pubsub.zig").PubSubEngine;

/// Fixed buffer for one RFC 6455 control-frame payload.
pub const ControlFrameBuffer = [125]u8;

/// Event-loop-confined server WebSocket borrowing its TCP connection.
pub const WebSocket = struct {
    conn: *TcpConnection = undefined,
    pubsub: ?*PubSubEngine = null,
    h2_stream_id: ?u32 = null,
    behavior: WsBehavior = .{},
    // Use Tachyon's exposed incremental connection for libxev reads. Its
    // blocking read_frame interface requires a complete frame buffer.
    z_conn: tachyon.zslay.Conn = undefined,
    // TCP and HTTP/2 own queued frames. One zslay staging slot suffices
    // alongside the pending Pong.
    tx_nodes: [1]tachyon.zslay.FrameNode = undefined,
    reader: tachyon.stream.ReaderState = .{},
    message_len: usize = 0,
    compressed_len: usize = 0,
    permessage_deflate: ?handshake.PerMessageDeflate = null,
    close_sent: bool = false,
    close_received: bool = false,
    close_notified: bool = false,
    /// Stops application traffic even while the shutdown Close lacks write credit.
    draining: bool = false,
    pending_pong_len: ?u8 = null,
    /// Terminal parser failure; no further bytes may be dispatched.
    failed: bool = false,
    initialized: bool = false,
    heartbeat_ping_ms: i64 = 0,
    heartbeat_pending: bool = false,
    control_buffer: ControlFrameBuffer = undefined,
    // The next inbound control frame can arrive before write credit returns.
    pending_pong: ControlFrameBuffer = undefined,

    /// Initialize in place after HTTP/1 or extended CONNECT negotiation.
    /// The incremental connection borrows this socket's node array.
    pub fn init_protocol(self: *WebSocket) !void {
        self.z_conn = try tachyon.zslay.Conn.init(&self.tx_nodes, .{
            .role = .server,
            .max_frame_len = self.behavior.max_frame_size,
            .max_message_len = self.behavior.max_message_size,
            .allow_rsv1 = self.permessage_deflate != null,
        });
        self.draining = false;
        self.pending_pong_len = null;
        self.reset_message();
    }

    /// Validates and performs an HTTP/1.1 upgrade using `behavior` callbacks.
    pub fn upgrade(self: *WebSocket, req: *const Request, res: *Response, behavior: WsBehavior) void {
        self.behavior = behavior;

        if (!radix.valid_ws_limits(behavior, self.conn.ws_message_buffer.len)) {
            reject_upgrade(res, self.conn, "500 Internal Server Error", "Invalid WebSocket limits", false);
            return;
        }
        if (behavior.compression == .permessage_deflate) {
            if (self.conn.ws_deflate == null or
                self.conn.ws_compression_buffer.len == 0 or
                self.conn.ws_compression_output_buffer.len == 0)
            {
                reject_upgrade(res, self.conn, "500 Internal Server Error", "Compression unavailable", false);
                return;
            }
        }

        const client_key = handshake.validate_request(
            req.method,
            req.get_unique_header("Connection"),
            req.get_unique_header("Upgrade"),
            req.get_unique_header("Sec-WebSocket-Version"),
            req.get_unique_header("Sec-WebSocket-Key"),
        ) catch |err| {
            const unsupported_version = err == error.MissingVersion or err == error.UnsupportedVersion;
            const status = if (unsupported_version) "426 Upgrade Required" else "400 Bad Request";
            reject_upgrade(res, self.conn, status, "Invalid WebSocket handshake", unsupported_version);
            return;
        };

        if (behavior.upgrade) |authorize| {
            if (!authorize(req)) {
                reject_upgrade(res, self.conn, "403 Forbidden", "WebSocket upgrade rejected", false);
                return;
            }
        }

        self.permessage_deflate = if (behavior.compression == .permessage_deflate)
            negotiate_permessage_deflate(req)
        else
            null;

        self.init_protocol() catch {
            reject_upgrade(res, self.conn, "500 Internal Server Error", "Invalid WebSocket limits", false);
            return;
        };

        var accept_buffer: handshake.AcceptTokenBuffer = undefined;
        const accept_token = handshake.compute_accept_token(client_key, &accept_buffer);
        if (accept_token.len == 0) {
            reject_upgrade(res, self.conn, "500 Internal Server Error", "Handshake failed", false);
            return;
        }

        var extension_buffer: [192]u8 = undefined;
        const extension_header = if (self.permessage_deflate) |negotiated|
            handshake.format_permessage_deflate_response(negotiated, &extension_buffer) catch {
                reject_upgrade(res, self.conn, "500 Internal Server Error", "Handshake failed", false);
                return;
            }
        else
            "";

        var response_buffer: [512]u8 = undefined;
        const response = std.fmt.bufPrint(
            &response_buffer,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n" ++
                "{s}\r\n",
            .{ accept_token, extension_header },
        ) catch {
            reject_upgrade(res, self.conn, "500 Internal Server Error", "Handshake failed", false);
            return;
        };

        self.conn.write_data(response) catch {
            tcp.close_connection(self.conn);
            return;
        };

        @import("../observability/http.zig").finish(&self.conn.req, 101, self.conn.peer_ip());
        self.conn.log_request(req.method, req.path, 101);

        self.close_sent = false;
        self.close_received = false;
        self.close_notified = false;
        self.failed = false;
        self.heartbeat_ping_ms = 0;
        self.heartbeat_pending = false;
        self.initialized = true;
        self.conn.protocol_state = .websocket;

        if (self.conn.draining) self.freeze_drain();
        if (self.behavior.open) |callback| callback(self);
        if (self.conn.draining) tcp.drain_connection(self.conn);
    }

    /// Stop application traffic before the transport has room for GOAWAY.
    pub fn freeze_drain(self: *WebSocket) void {
        if (!self.initialized or self.draining or self.close_sent) return;
        self.draining = true;
        self.heartbeat_pending = false;
        self.heartbeat_ping_ms = 0;
    }

    /// Starts or resumes a server shutdown handshake (RFC 6455 sections 5.5.1 and 7.4.1).
    /// Retry WouldBlock until the transport's grace deadline. A queued Close
    /// still needs a peer Close before TCP shutdown or RFC 8441 END_STREAM.
    pub fn begin_drain(self: *WebSocket) !void {
        if (!self.initialized or self.failed or self.close_notified or self.conn.closing) return;
        self.freeze_drain();
        if (!self.draining) return;
        // Inbound control callbacks can also resume the handshake. Keep a
        // smaller DATA frame from overtaking a parked GOAWAY.
        if (self.h2_stream_id != null and self.conn.h2.connection.drain_state == .pending) return error.WouldBlock;
        if (!self.close_sent) {
            var code: [2]u8 = undefined;
            std.mem.writeInt(u16, &code, 1001, .big);
            try self.write_drain_control(.close, &code);
            self.close_sent = true;
        }
        if (self.pending_pong_len) |len| {
            try self.write_drain_control(.pong, self.pending_pong[0..len]);
            self.pending_pong_len = null;
        }
        if (!self.close_received) return;
        if (self.h2_stream_id) |stream_id| {
            // finish_response can synchronously release the tunnel and notify close.
            try self.conn.h2.finish_response(stream_id, self.conn.http2_callbacks());
            if (self.initialized) self.notify_close();
            return;
        }
        self.notify_close();
        tcp.close_after_flush(self.conn);
    }

    /// A single HTTP/2 DATA write keeps the control header and payload atomic
    /// when only part of a frame fits in the stream's flow-control window.
    fn write_drain_control(self: *WebSocket, opcode: tachyon.OpCode, payload: []u8) !void {
        std.debug.assert(opcode == .close or opcode == .pong);
        std.debug.assert(payload.len <= 125);
        var wire: [127]u8 = undefined;
        const frame = tachyon.Frame.init(true, opcode, null, payload);
        const header_len = try frame.fmt_head(&wire);
        const bytes = wire[0 .. header_len + payload.len];
        @memcpy(bytes[header_len..], payload);
        const stream_id = self.h2_stream_id orelse return self.conn.write_data(bytes);
        self.write_h2_frame_start(stream_id, bytes, self.conn.http2_callbacks()) catch |err| {
            if (err == error.SendWindowExhausted) return error.WouldBlock;
            return err;
        };
    }

    /// An atomic first DATA write either starts the WebSocket frame or leaves
    /// it entirely with the caller, who may abandon it during shutdown.
    fn write_h2_frame_start(
        self: *WebSocket,
        stream_id: u32,
        bytes: []const u8,
        callbacks: Http2Callbacks,
    ) !void {
        const h2 = &self.conn.h2;
        const index = h2.connection.streams.find(stream_id) orelse return error.StreamClosed;
        const retry = &h2.stream_write_retry_required[index];
        // An earlier producer still owns its retry. Undo only our own marker.
        if (retry.*) return error.WouldBlock;
        errdefer retry.* = false;
        try h2.write_response_data(stream_id, bytes, callbacks);
    }

    /// Read callbacks leave a congested handshake parked for the next sweep.
    fn resume_drain(self: *WebSocket) bool {
        self.begin_drain() catch |err| {
            if (err == error.WouldBlock) return !self.close_received;
            self.terminate();
            return false;
        };
        return !self.close_received;
    }

    /// Sends one validated close frame and schedules connection shutdown.
    pub fn send_close(self: *WebSocket, code: u16, reason: []const u8) !void {
        if (self.close_sent) return;
        if (reason.len > 123) return error.ControlFrameTooLarge;

        var payload: ControlFrameBuffer = undefined;
        std.mem.writeInt(u16, payload[0..2], code, .big);
        @memcpy(payload[2 .. 2 + reason.len], reason);

        switch (close_payload_status(payload[0 .. 2 + reason.len])) {
            .valid => {},
            .protocol_error => return error.InvalidCloseCode,
            .invalid_utf8 => return error.InvalidUtf8,
        }
        try self.send(payload[0 .. 2 + reason.len], .close);
    }

    /// Frames and queues one complete text, binary, control, or close message.
    ///
    /// The connection write queue copies bytes before this function returns.
    pub fn send(self: *WebSocket, data: []const u8, opcode: tachyon.OpCode) !void {
        if (!self.initialized or self.conn.closing) {
            return error.ConnectionClosed;
        }
        if (opcode == .close) {
            if (self.close_sent) return;
            // Only a protocol failure can replace a still-unqueued 1001.
            if (self.draining and !self.failed) return error.ConnectionClosed;
        } else if (self.draining or self.close_received or self.close_sent) {
            return error.ConnectionClosed;
        }

        try validate_outgoing_payload(data, opcode);

        var payload = data;
        var compressed = false;
        if (self.permessage_deflate != null and (opcode == .text or opcode == .binary)) {
            const context = self.conn.ws_deflate orelse return error.CompressionUnavailable;
            const window_bits = self.permessage_deflate.?.server_max_window_bits orelse 15;
            const candidate = try context.compress_message_window(
                data,
                self.conn.ws_compression_output_buffer,
                window_bits,
            );
            if (candidate.len > self.behavior.max_frame_size) {
                // RFC 7692 allows an uncompressed frame at any time, so prefer
                // the raw payload over rejecting a message the route accepts.
                if (data.len > self.behavior.max_frame_size) return error.PayloadTooLarge;
                payload = data;
            } else {
                payload = candidate;
                compressed = true;
            }
        }

        try self.z_conn.validate_outgoing_frame_with_options(true, opcode, payload.len, false, .{ .rsv1 = compressed });
        // fmt_head reads only the length. Tachyon also supports in-place masking
        // but server writes must leave the caller's borrowed payload untouched.
        const frame = tachyon.Frame.init_rsv1(true, opcode, compressed, null, @constCast(payload));
        var head: [tachyon.MaxHeadSize]u8 = undefined;
        const head_len = try frame.fmt_head(&head);
        if (self.h2_stream_id) |stream_id| {
            const callbacks = self.conn.http2_callbacks();
            try self.write_h2_frame_start(stream_id, head[0..head_len], callbacks);
            // Split the payload across DATA frames so a bounded frame capacity
            // cannot commit a frame header with a truncated payload behind it.
            var remaining = payload;
            while (remaining.len > 0) {
                const capacity = self.conn.h2.data_frame_capacity(callbacks);
                if (capacity == 0) {
                    self.terminate();
                    return error.WouldBlock;
                }
                const chunk = remaining[0..@min(capacity, remaining.len)];
                self.conn.h2.write_response_data(stream_id, chunk, callbacks) catch |err| {
                    // The header is already on the wire and there is no
                    // per-stream pending queue, so a flow-control stall cannot
                    // be parked; reset rather than expose a partial frame.
                    self.terminate();
                    return err;
                };
                remaining = remaining[chunk.len..];
            }
            if (opcode == .close) {
                self.conn.h2.finish_response(stream_id, callbacks) catch |err| {
                    self.terminate();
                    return err;
                };
                self.close_sent = true;
            }
        } else {
            try tcp_file.write_data_parts(self.conn, &.{ head[0..head_len], payload });
            if (opcode == .close) {
                self.close_sent = true;
                tcp.close_after_flush(self.conn);
            }
        }
    }

    /// Returns bytes waiting in the bounded connection write queue.
    pub fn buffered_amount(self: *const WebSocket) usize {
        return self.conn.buffered_amount();
    }

    /// Consumes mutable network bytes, unmasking client payloads in place.
    pub fn on_data(self: *WebSocket, data: []u8) void {
        // A failed parser or a completed close handshake is terminal: no
        // further frame may be assembled or dispatched.
        if (self.failed or self.close_received) return;
        var offset: usize = 0;

        while (!self.conn.closing and !self.failed and !self.close_received) {
            const action = self.z_conn.advance_rx() catch |err| {
                const code: u16 = if (err == error.PayloadTooLarge) 1009 else 1002;
                self.fail(code, if (code == 1009) "Message too large" else "Protocol error");
                return;
            };

            switch (action) {
                .need_header => {
                    if (offset == data.len) return;
                    const header_buffer = self.z_conn.get_header_buffer();
                    const copy_len = @min(header_buffer.len, data.len - offset);
                    @memcpy(header_buffer[0..copy_len], data[offset .. offset + copy_len]);
                    self.z_conn.advance_header_read(copy_len) catch {
                        self.fail(1002, "Protocol error");
                        return;
                    };
                    offset += copy_len;
                },
                .need_payload, .emit_frame => {
                    const decoded = self.z_conn.decoded_header orelse {
                        self.fail(1002, "Protocol error");
                        return;
                    };
                    const start = self.z_conn.payload_bytes_processed;
                    const remaining = decoded.payload_len - start;
                    if (remaining != 0 and offset == data.len) return;
                    const len: usize = @intCast(@min(remaining, data.len - offset));
                    const chunk = data[offset..][0..len];
                    if (decoded.masking_key) |key| mask.apply(chunk, key, start);
                    if (len != 0) {
                        self.z_conn.advance_payload_read(len) catch {
                            self.fail(1002, "Protocol error");
                            return;
                        };
                    }
                    offset += len;
                    const last = len == remaining;
                    if (last) {
                        self.z_conn.complete_frame() catch {
                            self.fail(1002, "Protocol error");
                            return;
                        };
                    }
                    if (!self.consume_chunk(decoded, chunk, start, last)) return;
                    if (self.conn.close_when_drained) return;
                },
                // The incremental receiver can only request a header, payload or emission.
                else => unreachable,
            }
        }
    }

    fn consume_chunk(
        self: *WebSocket,
        decoded: tachyon.zslay.DecodedHeader,
        chunk: []u8,
        start: u64,
        last: bool,
    ) bool {
        const opcode = tachyon.opcode_from_u8(decoded.header.opcode) catch {
            self.fail(1002, "Protocol error");
            return false;
        };
        if (opcode.is_control()) {
            const pos: usize = @intCast(start);
            @memcpy(self.control_buffer[pos..][0..chunk.len], chunk);
            return !last or self.handle_control(opcode, self.control_buffer[0 .. pos + chunk.len]);
        }

        // Treat split TCP reads as continuations for the message reader only.
        // The wire parser still validates the real frame boundaries and RSV bits.
        const rsv1 = start == 0 and decoded.header.rsv1;
        if (rsv1 and self.permessage_deflate == null) {
            self.fail(1002, "Protocol error");
            return false;
        }
        const compressed = rsv1 or self.reader.is_compressed();
        const frame = tachyon.Frame.init_rsv1(
            last and decoded.header.fin,
            if (start == 0) opcode else .continuation,
            rsv1,
            null,
            chunk,
        );
        const event = self.reader.accept(frame) catch |err| {
            if (tachyon.is_utf8_error(err)) {
                self.fail(1007, "Invalid UTF-8");
            } else {
                self.fail(1002, "Protocol error");
            }
            return false;
        };
        if (!utf8.valid_prefix(self.reader.utf8_state)) {
            self.fail(1007, "Invalid UTF-8");
            return false;
        }

        const direct = !compressed and event.fin and frame.opcode != .continuation;
        if (!direct) {
            const fits = if (compressed) self.append_compressed(chunk) else self.append_message(chunk);
            if (!fits) {
                self.fail(1009, "Message too large");
                return false;
            }
        }
        if (!event.fin) return true;

        const message = if (compressed)
            self.decompress_message() orelse return false
        else if (direct)
            event.payload
        else
            self.conn.ws_message_buffer[0..self.message_len];
        if (compressed and event.kind == .text and !tachyon.is_valid_utf8(message)) {
            self.fail(1007, "Invalid UTF-8");
            return false;
        }

        if (self.draining) {
            self.reset_message();
            return true;
        }
        const kind: tachyon.OpCode = if (event.kind == .text) .text else .binary;
        self.log_message(message.len, kind);
        if (self.behavior.message) |callback| callback(self, message, kind);
        self.reset_message();
        return true;
    }

    /// Counts one complete message and records it in the connection's dev log.
    fn log_message(self: *WebSocket, payload_len: usize, opcode: tachyon.OpCode) void {
        if (@import("module_options").metrics) {
            if (self.conn.metrics) |registry| registry.add(.ws_messages, 1);
        }
        const sink = self.conn.dev_log orelse return;
        sink.record(.{
            .timestamp_ms = dev_log.now_ms(self.conn.io),
            .level = .info,
            .direction = .data_in,
            .event = .{ .ws_message = .{
                .payload_len = payload_len,
                .is_text = opcode == .text,
            } },
        });
    }

    fn append_message(self: *WebSocket, chunk: []const u8) bool {
        const limit: usize = @intCast(self.behavior.max_message_size);
        if (self.message_len > limit) return false;
        if (chunk.len > limit - self.message_len) return false;

        std.mem.copyForwards(
            u8,
            self.conn.ws_message_buffer[self.message_len .. self.message_len + chunk.len],
            chunk,
        );
        self.message_len += chunk.len;
        return true;
    }

    fn append_compressed(self: *WebSocket, chunk: []const u8) bool {
        const buffer = self.conn.ws_compression_buffer;
        const limit = buffer.len;
        if (self.compressed_len > limit) return false;
        if (chunk.len > limit - self.compressed_len) return false;

        @memcpy(
            buffer[self.compressed_len .. self.compressed_len + chunk.len],
            chunk,
        );
        self.compressed_len += chunk.len;
        return true;
    }

    fn decompress_message(self: *WebSocket) ?[]const u8 {
        const context = self.conn.ws_deflate orelse {
            self.fail(1002, "Compression unavailable");
            return null;
        };
        const limit: usize = @intCast(self.behavior.max_message_size);
        const output = self.conn.ws_message_buffer[0..limit];
        return context.decompress_message_window(
            self.conn.ws_compression_buffer[0..self.compressed_len],
            output,
            self.permessage_deflate.?.client_max_window_bits orelse 15,
        ) catch |err| {
            const code: u16 = if (err == error.OutputTooLarge) 1009 else 1007;
            self.fail(code, if (code == 1009) "Message too large" else "Invalid compressed data");
            return null;
        };
    }

    fn reset_message(self: *WebSocket) void {
        self.message_len = 0;
        self.compressed_len = 0;
        self.reader.reset();
    }

    fn handle_control(self: *WebSocket, opcode: tachyon.OpCode, payload: []const u8) bool {
        if (self.draining and opcode == .ping) {
            // RFC 6455 section 5.5.2 requires a Pong until peer Close and permits
            // coalescing unanswered Pings to just the latest payload.
            @memcpy(self.pending_pong[0..payload.len], payload);
            self.pending_pong_len = @intCast(payload.len);
            return self.resume_drain();
        }
        switch (opcode) {
            .ping => self.send(payload, .pong) catch {
                self.terminate();
                return false;
            },
            .pong => {
                self.heartbeat_pending = false;
                self.heartbeat_ping_ms = 0;
            },
            .close => {
                // Capture the transport before send and notify_close can
                // deinitialize this socket and clear h2_stream_id.
                const h2_tunnel = self.h2_stream_id != null;
                switch (close_payload_status(payload)) {
                    .valid => {},
                    .protocol_error => {
                        self.fail(1002, "Invalid close frame");
                        return false;
                    },
                    .invalid_utf8 => {
                        self.fail(1007, "Invalid UTF-8");
                        return false;
                    },
                }

                self.close_received = true;
                if (self.draining) {
                    // RFC 6455 sections 5.5.1 and 5.5.2 give peer Close
                    // precedence over a Pong that could not be queued.
                    self.pending_pong_len = null;
                    return self.resume_drain();
                }
                if (!self.close_sent) {
                    self.send(payload, .close) catch {
                        self.terminate();
                        return false;
                    };
                }
                self.notify_close();
                if (h2_tunnel) {
                    self.terminate();
                } else {
                    tcp.close_after_flush(self.conn);
                }
                return false;
            },
            else => {
                self.fail(1002, "Protocol error");
                return false;
            },
        }
        return true;
    }

    fn fail(self: *WebSocket, code: u16, reason: []const u8) void {
        self.failed = true;
        // Capture the transport before send_close can deinitialize this socket
        // and clear h2_stream_id.
        const h2_tunnel = self.h2_stream_id != null;
        self.send_close(code, reason) catch {
            self.terminate();
            return;
        };
        self.notify_close();
        if (h2_tunnel) {
            // Reset the tunnel so a wedged parser can never be fed more DATA.
            self.terminate();
        } else {
            tcp.close_after_flush(self.conn);
        }
    }

    fn notify_close(self: *WebSocket) void {
        if (self.close_notified) return;
        self.close_notified = true;
        if (self.behavior.close) |callback| callback(self);
    }

    /// Invokes the drain callback when the upgraded connection can accept data.
    pub fn notify_drain(self: *WebSocket) void {
        if (!self.initialized or self.draining or self.conn.closing) return;
        if (self.behavior.drain) |callback| callback(self);
    }

    /// Immediately closes the underlying TCP connection or H2 stream.
    ///
    /// Deinitialization has already closed or reset the transport, so a second
    /// terminate must not fall through to the TCP branch and close an HTTP/2
    /// connection that is carrying other streams.
    pub fn terminate(self: *WebSocket) void {
        if (!self.initialized) return;
        if (self.h2_stream_id) |stream_id| {
            const callbacks = self.conn.http2_callbacks();
            // The peer may have closed the stream before local termination.
            self.conn.h2.reset_stream(stream_id, .cancel, callbacks) catch {};
        } else {
            tcp.close_connection(self.conn);
        }
    }

    /// Advances the allocation-free heartbeat state for one timer sweep.
    pub fn heartbeat_tick(self: *WebSocket, now_ms: i64) void {
        if (!self.initialized or self.draining or self.conn.closing) return;
        const interval: i64 = @intCast(self.behavior.ping_interval_ms);
        const timeout: i64 = @intCast(self.behavior.pong_timeout_ms);
        if (interval == 0 or timeout == 0) return;

        if (self.heartbeat_pending) {
            if (now_ms - self.heartbeat_ping_ms < timeout) return;
            self.terminate();
            return;
        }
        if (self.conn.last_active_ms <= 0) return;
        if (now_ms - self.conn.last_active_ms < interval) return;

        self.send("", .ping) catch {
            self.terminate();
            return;
        };
        self.heartbeat_pending = true;
        self.heartbeat_ping_ms = now_ms;
    }

    /// Releases subscriptions and notifies close at most once.
    pub fn deinit(self: *WebSocket) void {
        if (!self.initialized) return;
        self.notify_close();
        if (self.pubsub) |engine| engine.unsubscribe_all(self);
        self.initialized = false;
        self.h2_stream_id = null;
        self.heartbeat_ping_ms = 0;
        self.heartbeat_pending = false;
        self.reset_message();
        self.permessage_deflate = null;
    }

    /// Subscribes this socket to a bounded topic registry.
    pub fn subscribe(self: *WebSocket, topic: []const u8) !void {
        const engine = self.pubsub orelse return error.PubSubUnavailable;
        try engine.subscribe(self, topic);
    }

    /// Removes this socket's subscription and reports whether it existed.
    pub fn unsubscribe(self: *WebSocket, topic: []const u8) bool {
        const engine = self.pubsub orelse return false;
        return engine.unsubscribe(self, topic);
    }

    /// Publishes through this socket's registry and returns deliveries.
    pub fn publish(self: *WebSocket, topic: []const u8, message: []const u8, is_text: bool) usize {
        if (self.draining) return 0;
        const engine = self.pubsub orelse return 0;
        return engine.publish(topic, message, is_text);
    }
};

fn negotiate_permessage_deflate(req: *const Request) ?handshake.PerMessageDeflate {
    var entries = req.headers().entries();
    while (entries.next()) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, "Sec-WebSocket-Extensions")) continue;
        if (handshake.negotiate_permessage_deflate(entry.value)) |negotiated| return negotiated;
    }
    return null;
}

/// Validates opcode-specific payload constraints before framing.
pub fn validate_outgoing_payload(data: []const u8, opcode: tachyon.OpCode) !void {
    switch (opcode) {
        .continuation => return error.InvalidOpcode,
        .text => if (!tachyon.is_valid_utf8(data)) return error.InvalidUtf8,
        .close => switch (close_payload_status(data)) {
            .valid => {},
            .protocol_error => return error.InvalidCloseFrame,
            .invalid_utf8 => return error.InvalidUtf8,
        },
        .ping, .pong => if (data.len > 125) return error.ControlFrameTooLarge,
        .binary => {},
        else => return error.InvalidOpcode,
    }
}

fn reject_upgrade(
    response: *Response,
    conn: *TcpConnection,
    status: []const u8,
    body: []const u8,
    advertise_version: bool,
) void {
    const headers = if (advertise_version)
        "Sec-WebSocket-Version: 13\r\nConnection: close\r\n"
    else
        "Connection: close\r\n";

    response.end_with_headers(status, headers, body) catch {
        tcp.close_connection(conn);
        return;
    };
    tcp.close_after_flush(conn);
}

const ClosePayloadStatus = enum {
    valid,
    protocol_error,
    invalid_utf8,
};

fn close_payload_status(payload: []const u8) ClosePayloadStatus {
    // Close control frames carry at most 125 bytes; zslay validates the code
    // and reason without a length bound.
    if (payload.len > 125) return .protocol_error;
    tachyon.validate_close_payload(payload) catch |err| switch (err) {
        error.InvalidUtf8 => return .invalid_utf8,
        else => return .protocol_error,
    };
    return .valid;
}

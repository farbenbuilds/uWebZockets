const std = @import("std");
const connection_module = @import("connection.zig");
const hpack = @import("hpack.zig");
const profile = @import("profile.zig");
const storage_module = @import("session_storage.zig");
const request_module = @import("../http/request.zig");
const observe = @import("../observability/http.zig");
const Request = request_module.Request;

/// HTTP/2 error codes emitted by the bounded server session.
pub const ErrorCode = enum(u32) {
    no_error = 0x0,
    protocol_error = 0x1,
    internal_error = 0x2,
    flow_control_error = 0x3,
    stream_closed = 0x5,
    frame_size_error = 0x6,
    refused_stream = 0x7,
    cancel = 0x8,
    compression_error = 0x9,
    enhance_your_calm = 0xb,
};

/// One accepted reset intent retained independently of reusable stream slots.
const PendingReset = struct {
    stream_id: u32,
    code: ErrorCode,
};

/// A draining session retains each PING payload beyond the receive buffer.
const PendingAck = union(enum) {
    settings,
    ping: [8]u8,
};

/// Retains stream identity until its last profile callback has unwound.
const ProfileSlot = struct {
    id: u32 = 0,
    close_reason: ?profile.CloseReason = null,
    callback_active: bool = false,
    waiting: bool = false,
};

/// Writes frame parts; must consume or copy every part before returning.
pub const WriteFn = *const fn (*anyopaque, []const []const u8) anyerror!void;
/// Delivers a session-owned request for one stream.
pub const RequestFn = *const fn (*anyopaque, *Request, u32) anyerror!void;
/// Handles one inbound WebSocket payload; returns whether it was consumed.
pub const WsDataFn = *const fn (*anyopaque, u32, []u8, bool) bool;
/// Reports that one stream slot closed with its HTTP/2 error code.
pub const StreamClosedFn = *const fn (*anyopaque, u32, u16) void;
/// Classification of a completed request head before body collection.
pub const RequestHeadDisposition = enum { buffered, streaming, closed };
/// Offers a completed request head before body collection.
pub const RequestHeadFn = *const fn (*anyopaque, *Request, u32, ?u64) anyerror!RequestHeadDisposition;
/// Delivers one DATA event to a streaming sink and reports accepted prefix/readiness.
pub const BodyChunkFn = *const fn (*anyopaque, u32, []const u8, bool) anyerror!BodyChunkResult;
/// Accepted prefix, pause state, and terminal-closed flag for one DATA event.
pub const BodyChunkResult = struct { consumed: usize, paused: bool, closed: bool = false };

/// Synchronous transport and request callbacks used by a server session.
///
/// `write_fn` must consume or copy every part before returning because frame
/// headers use stack storage. `error.WouldBlock` must consume no bytes so the
/// session can retry the frame. Stream DATA retries through the pending
/// response state. RST_STREAM intents use a FIFO bounded by `max_streams`;
/// exhaustion returns `PendingResetCapacityReached` before closing a new stream.
/// Graceful GOAWAY retries through `begin_drain` or `flush_pending`.
/// During drain up to eight SETTINGS/PING acknowledgements may wait behind
/// GOAWAY. Exhaustion returns `PendingAckCapacityReached`. Outside drain
/// acknowledgements are unbuffered, as is a fatal GOAWAY.
/// `request_fn` receives a session-owned request that stays valid until the
/// corresponding stream slot is released.
pub const Callbacks = struct {
    context: *anyopaque,
    write_fn: WriteFn,
    request_fn: RequestFn,
    ws_data_fn: ?WsDataFn = null,
    stream_closed_fn: ?StreamClosedFn = null,
    request_head_fn: ?RequestHeadFn = null,
    body_chunk_fn: ?BodyChunkFn = null,
    /// Optional profile to offer initial request heads for this session.
    /// Once used, its binding and transport context are stable until reset.
    profile: ?*const profile.Profile = null,
    /// Largest nonempty frame payload that can fit an otherwise empty transport.
    max_frame_payload: usize = connection_module.maximum_frame_size,
    /// Both borrows remain stable through the last profile callback.
    observer: ?*const observe.Worker = null,
    peer_ip: []const u8 = "",
};

/// Returns an allocation-free HTTP/2 server session over caller-carved storage.
///
/// `max_streams` stays compile-time because the embedded connection state and
/// producer arrays are sized by it. Every byte matrix is carved from `Storage`,
/// so runtime capacities are planned once by `storage_bytes`/`carve_storage` or
/// `Bundle`. Call `reset` only after the value reaches its stable
/// connection-owned address because the HPACK table borrows the carved
/// dynamic-table slices.
pub fn server_session(comptime max_streams: usize) type {
    if (max_streams == 0) @compileError("HTTP/2 server stream capacity must be positive");

    return struct {
        const Self = @This();
        const Connection = connection_module.connection(max_streams);
        const DiscardedHeaderAction = enum {
            ignore,
            refuse,
            stream_closed,
        };

        /// Per-session metadata present only in the optional profile region.
        const ProfileRuntime = struct {
            states: []align(profile.state_alignment) u8,
            state_stride: usize,
            state_size: usize,
            slots: [max_streams]ProfileSlot = @splat(.{}),
            registration: ?*const profile.Profile = null,
            callbacks: ?Callbacks = null,
            transport_failed: bool = false,
            /// Preserved across accepts on the same pooled connection.
            generation: u64 = 0,
        };

        const Layout = storage_module.session_storage(max_streams, ProfileRuntime);
        /// Runtime capacity configuration for one session's carved storage.
        pub const Capacities = Layout.Capacities;
        /// Borrowed typed storage for one session.
        pub const Storage = Layout.Storage;
        /// Alignment required by an exact-size caller region.
        pub const storage_alignment = Layout.storage_alignment;
        /// Base alignment for the selected storage capacities.
        /// Total bytes required by the checked storage layout.
        pub const storage_bytes = Layout.storage_bytes;
        /// Carves aligned, non-overlapping session storage from a caller region.
        pub const carve_storage = Layout.carve_storage;
        /// Inline storage for tests and stack callers.
        pub const bundle = Layout.bundle;
        /// Inline storage for tests and stack callers.
        pub const Bundle = Layout.Bundle;
        /// Default session capacity configuration.
        pub const default_capacities = Layout.default_capacities;

        /// Failures raised while binding caller-carved session storage.
        pub const SessionError = hpack.Error || error{
            InvalidHttp2Capacity,
            InvalidSessionStorage,
        };

        connection: Connection = .{},
        dynamic_table: ?hpack.DynamicTable = null,

        requests: []Request = &.{},
        request_storage: []u8 = &.{},
        body_storage: []u8 = &.{},
        response_header_storage: []u8 = &.{},
        response_body_storage: []u8 = &.{},
        decoded_headers: []hpack.Header = &.{},
        decoded_header_bytes: []u8 = &.{},
        dynamic_entries: []hpack.DynamicEntry = &.{},
        dynamic_bytes: []u8 = &.{},
        header_block: []u8 = &.{},
        frame_buffer: []u8 = &.{},
        response_fields: []hpack.Header = &.{},
        response_encode: []u8 = &.{},
        lowercase_names: []u8 = &.{},
        header_extra_names: [][]const u8 = &.{},
        header_extra_values: [][]const u8 = &.{},
        route_param_names: [][]const u8 = &.{},
        route_param_values: [][]const u8 = &.{},
        request_header_stride: usize = 0,
        body_stride: usize = 0,
        response_header_stride: usize = 0,
        profile_runtime: ?*ProfileRuntime = null,

        request_storage_lengths: [max_streams]usize = @splat(0),
        body_lengths: [max_streams]usize = @splat(0),
        /// Runtime request-body ceiling applied by `ServerConfig.max_body_size`.
        /// The carved `body_stride` remains the hard upper bound.
        request_body_limit: usize = 0,
        pending_header_lengths: [max_streams]usize = @splat(0),
        // A blocked HEADERS frame has no committed status if the peer cancels.
        pending_statuses: [max_streams]u16 = @splat(0),
        pending_body_lengths: [max_streams]usize = @splat(0),
        pending_body_offsets: [max_streams]usize = @splat(0),
        expected_content_lengths: [max_streams]?usize = @splat(null),
        headers_ready: [max_streams]bool = @splat(false),
        streaming: [max_streams]bool = @splat(false),
        streaming_middleware_header_lengths: [max_streams]u16 = @splat(0),
        streaming_paused: [max_streams]bool = @splat(false),
        streaming_end_pending: [max_streams]bool = @splat(false),
        streaming_pending_lengths: [max_streams]usize = @splat(0),
        streaming_pending_credits: [max_streams]u32 = @splat(0),
        // Tracks whether the initial header block was seen, so a second HEADERS
        // section is treated as trailers instead of a fresh request.
        initial_seen: [max_streams]bool = @splat(false),
        dispatched: [max_streams]bool = @splat(false),
        callback_active: [max_streams]bool = @splat(false),
        response_started: [max_streams]bool = @splat(false),
        pending_header_ready: [max_streams]bool = @splat(false),
        pending_response_active: [max_streams]bool = @splat(false),
        pending_stream_end: [max_streams]bool = @splat(false),
        stream_write_retry_required: [max_streams]bool = @splat(false),
        pending_resets: [max_streams]PendingReset = undefined,
        pending_reset_head: usize = 0,
        pending_reset_count: usize = 0,
        pending_acks: [8]PendingAck = undefined,
        pending_ack_head: u8 = 0,
        pending_ack_count: u8 = 0,
        // Unreturned connection credit bounds this sum until WINDOW_UPDATE
        // is accepted, including discarded and padded DATA.
        pending_connection_credit: u32 = 0,

        header_block_length: usize = 0,
        header_stream_index: ?u16 = null,
        refused_header_stream_id: ?u32 = null,
        local_reset_header_stream_id: ?u32 = null,
        closed_header_stream_id: ?u32 = null,
        header_end_stream: bool = false,
        header_is_trailer: bool = false,

        frame_length: usize = 0,
        frame_target_length: usize = 9,
        settings_sent: bool = false,
        closed: bool = false,

        /// Binds caller-carved storage and arms every protocol field.
        pub fn init(storage: Storage) SessionError!Self {
            return init_with_generation(storage, 0);
        }

        /// Binds storage for a pooled slot whose previous profile generation
        /// must not be reused. `previous_generation` is state the caller owns;
        /// this function never reads uninitialized carved bytes.
        pub fn init_with_generation(storage: Storage, previous_generation: u64) SessionError!Self {
            try validate_storage(storage);
            var session = Self{
                .requests = storage.requests,
                .request_storage = storage.request_storage,
                .body_storage = storage.body_storage,
                .response_header_storage = storage.response_header_storage,
                .response_body_storage = storage.response_body_storage,
                .decoded_headers = storage.decoded_headers,
                .decoded_header_bytes = storage.decoded_header_bytes,
                .dynamic_entries = storage.dynamic_entries,
                .dynamic_bytes = storage.dynamic_bytes,
                .header_block = storage.header_block,
                .frame_buffer = storage.frame_buffer,
                .response_fields = storage.response_fields,
                .response_encode = storage.response_encode,
                .lowercase_names = storage.lowercase_names,
                .header_extra_names = storage.header_extra_names,
                .header_extra_values = storage.header_extra_values,
                .route_param_names = storage.route_param_names,
                .route_param_values = storage.route_param_values,
                .request_header_stride = storage.request_header_stride,
                .body_stride = storage.body_stride,
                .response_header_stride = storage.response_header_stride,
                .profile_runtime = storage.profile_runtime,
            };
            if (storage.profile_runtime) |runtime| {
                runtime.* = .{
                    .states = storage.profile_states,
                    .state_stride = storage.profile_state_stride,
                    .state_size = storage.profile_state_size,
                    .generation = previous_generation,
                };
            }
            // reset() advances the generation, so a handle from the previous
            // occupant cannot match the next connection's stream 1.
            try session.reset();
            return session;
        }

        /// Rejects storage whose slices cannot back every runtime capacity.
        fn validate_storage(storage: Storage) error{InvalidSessionStorage}!void {
            if (storage.profile_state_stride % profile.state_alignment != 0 or
                storage.profile_state_stride < storage.profile_state_size or
                storage.profile_state_stride > storage.profile_states.len / max_streams or
                (storage.profile_state_stride == 0) != (storage.profile_runtime == null))
            {
                return error.InvalidSessionStorage;
            }
            if (storage.requests.len != max_streams) return error.InvalidSessionStorage;
            if (storage.request_header_stride == 0) return error.InvalidSessionStorage;
            if (storage.body_stride == 0) return error.InvalidSessionStorage;
            if (storage.response_header_stride == 0) return error.InvalidSessionStorage;
            if (storage.request_header_stride > storage.request_storage.len / max_streams) {
                return error.InvalidSessionStorage;
            }
            if (storage.body_stride > storage.body_storage.len / max_streams) {
                return error.InvalidSessionStorage;
            }
            if (storage.body_stride > storage.response_body_storage.len / max_streams) {
                return error.InvalidSessionStorage;
            }
            if (storage.response_header_stride > storage.response_header_storage.len / max_streams) {
                return error.InvalidSessionStorage;
            }
            if (storage.header_extra_names.len % max_streams != 0) {
                return error.InvalidSessionStorage;
            }
            if (storage.header_extra_capacity != storage.header_extra_names.len / max_streams) {
                return error.InvalidSessionStorage;
            }
            if (storage.header_extra_names.len != storage.header_extra_values.len) {
                return error.InvalidSessionStorage;
            }
            if (storage.route_param_names.len % max_streams != 0) {
                return error.InvalidSessionStorage;
            }
            if (storage.route_param_names.len != storage.route_param_values.len) {
                return error.InvalidSessionStorage;
            }
            if (storage.decoded_headers.len == 0) return error.InvalidSessionStorage;
            if (storage.decoded_header_bytes.len == 0) return error.InvalidSessionStorage;
            if (storage.header_block.len == 0) return error.InvalidSessionStorage;
            if (storage.frame_buffer.len < 9 + connection_module.default_max_frame_size) {
                return error.InvalidSessionStorage;
            }
            if (storage.response_fields.len == 0) return error.InvalidSessionStorage;
            if (storage.response_encode.len == 0) return error.InvalidSessionStorage;
            if (storage.lowercase_names.len == 0) return error.InvalidSessionStorage;
        }

        /// End accepted requests before the transport recycles its connection storage.
        pub fn abort_observations(self: *Self, peer_ip: []const u8) void {
            for (self.requests, 0..) |*request, index| {
                // A refused CONNECT can have pending output without admitting DATA.
                if (self.initial_seen[index]) observe.abort(request, peer_ip);
            }
        }

        /// Reinitializes all protocol state at a stable memory address.
        pub fn reset(self: *Self) hpack.Error!void {
            if (self.profile_runtime) |runtime| {
                self.close_profiles();
                runtime.callbacks = null;
                runtime.generation +%= 1;
                runtime.transport_failed = false;
            }
            // A standalone session can be recycled without a transport close.
            if (self.dynamic_table != null) self.abort_observations("");
            self.connection = .{};
            self.dynamic_table = try hpack.DynamicTable.init(
                self.dynamic_entries,
                self.dynamic_bytes,
                self.advertised_table_size(),
            );
            self.header_block_length = 0;
            self.header_stream_index = null;
            self.refused_header_stream_id = null;
            self.local_reset_header_stream_id = null;
            self.closed_header_stream_id = null;
            self.header_end_stream = false;
            self.header_is_trailer = false;
            self.frame_length = 0;
            self.frame_target_length = 9;
            self.settings_sent = false;
            self.closed = false;
            self.pending_reset_head = 0;
            self.pending_reset_count = 0;
            self.pending_ack_head = 0;
            self.pending_ack_count = 0;
            self.pending_connection_credit = 0;
            @memset(&self.request_storage_lengths, 0);
            @memset(&self.body_lengths, 0);
            self.request_body_limit = self.body_stride;
            @memset(&self.pending_header_lengths, 0);
            @memset(&self.pending_statuses, 0);
            @memset(&self.pending_body_lengths, 0);
            @memset(&self.pending_body_offsets, 0);
            @memset(&self.expected_content_lengths, null);
            @memset(&self.headers_ready, false);
            @memset(&self.streaming, false);
            @memset(&self.streaming_middleware_header_lengths, 0);
            @memset(&self.streaming_paused, false);
            @memset(&self.streaming_end_pending, false);
            @memset(&self.streaming_pending_lengths, 0);
            @memset(&self.streaming_pending_credits, 0);
            @memset(&self.initial_seen, false);
            @memset(&self.dispatched, false);
            @memset(&self.callback_active, false);
            @memset(&self.response_started, false);
            @memset(&self.pending_header_ready, false);
            @memset(&self.pending_response_active, false);
            @memset(&self.pending_stream_end, false);
            @memset(&self.stream_write_retry_required, false);
            for (self.requests) |*request| request.* = .{};
        }

        /// Incrementally consumes plaintext HTTP/2 bytes and emits output.
        ///
        /// Protocol violations generate GOAWAY or RST_STREAM internally. The
        /// error return is reserved for transport output failures or use before
        /// `reset`, allowing the listener to close when bytes cannot be queued.
        pub fn receive(self: *Self, input: []const u8, callbacks: Callbacks) !void {
            if (self.dynamic_table == null) return error.SessionNotInitialized;
            if (self.requests.len != max_streams) return error.SessionNotInitialized;
            if (self.closed) return error.ConnectionClosed;

            var offset: usize = 0;
            if (!self.connection.preface_complete()) {
                const consumed = self.connection.consume_preface(input) catch {
                    try self.send_goaway(.protocol_error, callbacks);
                    return;
                };
                offset += consumed;
                if (!self.connection.preface_complete()) return;
                try self.send_settings(callbacks);
            }

            while (offset < input.len and !self.closed) {
                const needed = self.frame_target_length - self.frame_length;
                const copied = @min(needed, input.len - offset);
                @memcpy(
                    self.frame_buffer[self.frame_length .. self.frame_length + copied],
                    input[offset .. offset + copied],
                );
                self.frame_length += copied;
                offset += copied;

                if (self.frame_length < self.frame_target_length) continue;
                if (self.frame_target_length == 9) {
                    const header = connection_module.FrameHeader.parse(
                        self.frame_buffer[0..9],
                    ) catch {
                        try self.send_goaway(.protocol_error, callbacks);
                        return;
                    };
                    if (header.payload_length > connection_module.default_max_frame_size) {
                        try self.send_goaway(.frame_size_error, callbacks);
                        return;
                    }
                    self.frame_target_length = 9 + header.payload_length;
                    if (self.frame_target_length != 9) continue;
                }

                try self.process_frame(
                    self.frame_buffer[0..self.frame_target_length],
                    callbacks,
                );
                if (self.profile_runtime) |runtime| {
                    if (runtime.transport_failed) return error.ProfileTransportFailed;
                }
                self.frame_length = 0;
                self.frame_target_length = 9;
            }
        }

        /// Sends one complete response and closes the local stream side.
        pub fn send_response(
            self: *Self,
            stream_id: u32,
            status: []const u8,
            raw_headers: []const u8,
            body: []const u8,
            callbacks: Callbacks,
        ) !void {
            const index = self.connection.streams.find(stream_id) orelse
                return error.StreamClosed;
            if (self.response_started[index]) return error.ResponseAlreadyStarted;

            const code = parse_status(status) orelse return error.InvalidStatus;
            if (status_forbids_body(code) and body.len != 0) return error.BodyNotAllowed;

            var content_length_buffer: [24]u8 = undefined;
            const field_count = try response_fields(
                raw_headers,
                body.len,
                !status_forbids_body(code),
                self.response_fields,
                self.lowercase_names,
                &content_length_buffer,
            );
            const block = try hpack.encode_response(
                code,
                self.response_fields[0..field_count],
                self.response_encode,
            );

            const suppress_body = std.mem.eql(u8, self.requests[index].method, "HEAD") or
                status_forbids_body(code);
            const transmitted_body = if (suppress_body) "" else body;
            if (transmitted_body.len > self.body_stride) {
                return error.ResponseBodyTooLarge;
            }
            try self.validate_response_headers(block.len, callbacks);
            if (transmitted_body.len != 0 and self.data_frame_capacity(callbacks) == 0) {
                return error.ResponseDataTooLarge;
            }
            @memcpy(self.response_header_bytes(index)[0..block.len], block);
            @memcpy(
                self.response_body_bytes(index)[0..transmitted_body.len],
                transmitted_body,
            );
            self.pending_header_lengths[index] = block.len;
            self.pending_statuses[index] = code;
            self.pending_body_lengths[index] = transmitted_body.len;
            self.pending_body_offsets[index] = 0;
            self.pending_header_ready[index] = true;
            self.pending_response_active[index] = true;
            self.response_started[index] = true;
            try self.flush_pending_stream(index, callbacks);
        }

        /// Retries pending control frames and responses after transport capacity returns.
        pub fn flush_pending(self: *Self, callbacks: Callbacks) !void {
            if (self.connection.drain_state == .pending or self.pending_ack_count != 0) {
                self.begin_drain(callbacks) catch |err| {
                    if (err == error.WouldBlock) return;
                    return err;
                };
            }
            if (!try self.flush_pending_resets(callbacks)) return;
            if (!try self.flush_connection_credit(callbacks)) return;
            for (0..max_streams) |index| {
                if (self.streaming_pending_credits[index] != 0 and
                    !try self.flush_stream_credit(@intCast(index), callbacks)) return;
                if (!self.pending_response_active[index] and
                    !self.pending_stream_end[index]) continue;
                try self.flush_pending_stream(@intCast(index), callbacks);
            }
        }

        /// Starts a streaming response without HTTP/1 chunk framing.
        pub fn begin_response(
            self: *Self,
            stream_id: u32,
            status: []const u8,
            raw_headers: []const u8,
            callbacks: Callbacks,
        ) !void {
            const index = self.connection.streams.find(stream_id) orelse
                return error.StreamClosed;
            if (self.response_started[index]) return error.ResponseAlreadyStarted;
            if (std.mem.eql(u8, self.requests[index].method, "HEAD")) {
                return error.BodyNotAllowed;
            }

            const code = parse_status(status) orelse return error.InvalidStatus;
            if (status_forbids_body(code)) return error.BodyNotAllowed;
            var content_length_buffer: [24]u8 = undefined;
            const field_count = try response_fields(
                raw_headers,
                0,
                false,
                self.response_fields,
                self.lowercase_names,
                &content_length_buffer,
            );
            const block = try hpack.encode_response(
                code,
                self.response_fields[0..field_count],
                self.response_encode,
            );
            try self.validate_response_headers(block.len, callbacks);
            try self.send_headers(stream_id, block, false, callbacks);
            self.response_started[index] = true;
            self.stream_write_retry_required[index] = false;
            const request = &self.requests[index];
            request.observation.status = code;
            // RFC 8441 section 5 completes the handshake before tunnel DATA.
            if (code == 200 and std.mem.eql(u8, request.protocol, "websocket")) {
                observe.finish(request, code, callbacks.peer_ip);
            }
        }

        /// Commits known-length framing atomically; HEAD and empty files end in HEADERS.
        pub fn begin_file_response(
            self: *Self,
            stream_id: u32,
            status: []const u8,
            raw_headers: []const u8,
            length: u64,
            callbacks: Callbacks,
        ) !void {
            const index = self.connection.streams.find(stream_id) orelse
                return error.StreamClosed;
            if (self.response_started[index]) return error.ResponseAlreadyStarted;
            switch (self.connection.streams.states[index]) {
                .open, .half_closed_remote => {},
                else => return error.StreamClosed,
            }
            const code = parse_status(status) orelse return error.InvalidStatus;
            if (status_forbids_body(code)) return error.BodyNotAllowed;
            const method = self.requests[index].method;
            if (code >= 200 and code < 300 and std.mem.eql(u8, method, "CONNECT")) {
                return error.BodyNotAllowed;
            }
            const terminal = length == 0 or std.mem.eql(u8, method, "HEAD");
            if (!terminal and self.data_frame_capacity(callbacks) == 0) {
                return error.ResponseDataTooLarge;
            }
            var content_length_buffer: [24]u8 = undefined;
            const field_count = try response_fields(
                raw_headers,
                length,
                true,
                self.response_fields,
                self.lowercase_names,
                &content_length_buffer,
            );
            const block = try hpack.encode_response(
                code,
                self.response_fields[0..field_count],
                self.response_encode,
            );
            try self.send_headers(stream_id, block, terminal, callbacks);
            self.requests[index].observation.status = code;
            self.response_started[index] = true;
            self.stream_write_retry_required[index] = false;
            if (terminal) {
                // The terminal HEADERS are committed; the only finish_local
                // failure is StreamClosed, so the caller's descriptor
                // ownership stays unambiguous and the stream is already gone.
                self.finish_local(index, callbacks) catch {};
            }
        }

        /// Writes one atomic streaming DATA frame within transport and flow credit.
        ///
        /// On error no payload bytes or flow credit are committed. Retry the same
        /// nonempty slice successfully before calling `finish_response`.
        pub fn write_response_data(
            self: *Self,
            stream_id: u32,
            bytes: []const u8,
            callbacks: Callbacks,
        ) !void {
            const index = self.connection.streams.find(stream_id) orelse
                return error.StreamClosed;
            if (!self.response_started[index]) return error.ResponseNotStarted;
            if (std.mem.eql(u8, self.requests[index].method, "HEAD")) {
                return error.BodyNotAllowed;
            }
            if (self.pending_stream_end[index]) return error.ResponseAlreadyFinished;
            self.send_data(index, stream_id, bytes, callbacks) catch |err| {
                if (bytes.len != 0) self.stream_write_retry_required[index] = true;
                return err;
            };
            if (bytes.len != 0) self.stream_write_retry_required[index] = false;
        }

        /// Ends a previously started streaming response.
        pub fn finish_response(
            self: *Self,
            stream_id: u32,
            callbacks: Callbacks,
        ) !void {
            const index = self.connection.streams.find(stream_id) orelse
                return error.StreamClosed;
            if (!self.response_started[index]) return error.ResponseNotStarted;
            if (self.stream_write_retry_required[index]) return error.ResponseWritePending;
            if (self.pending_stream_end[index]) {
                try self.flush_pending_stream(index, callbacks);
                return;
            }
            self.pending_stream_end[index] = true;
            try self.flush_pending_stream(index, callbacks);
        }

        /// Reports whether a fatal connection error has emitted GOAWAY.
        pub fn is_closed(self: *const Self) bool {
            return self.closed;
        }

        /// Stops admission immediately and queues one graceful GOAWAY (RFC 9113
        /// section 6.8). On WouldBlock the same boundary survives the retry.
        pub fn begin_drain(self: *Self, callbacks: Callbacks) !void {
            if (self.closed) return;
            if (self.dynamic_table == null) return error.SessionNotInitialized;
            if (self.connection.drain_state != .sent) {
                self.connection.drain_state = .pending;
                // A drain can race the client preface. SETTINGS must still be
                // our first frame (RFC 9113 section 3.4).
                try self.send_settings(callbacks);
                try self.write_goaway(.no_error, callbacks);
                self.connection.drain_state = .sent;
            }
            while (self.pending_ack_count != 0) {
                try self.write_ack(self.pending_acks[self.pending_ack_head], callbacks);
                self.pending_ack_head = @intCast((self.pending_ack_head + 1) % self.pending_acks.len);
                self.pending_ack_count -= 1;
            }
        }

        /// The transport may close once it flushes all bytes already accepted.
        pub fn drain_complete(self: *const Self) bool {
            if (self.closed) return true;
            return self.connection.drain_state == .sent and
                self.connection.streams.active_count == 0 and
                self.pending_ack_count == 0 and
                self.pending_reset_count == 0 and self.pending_connection_credit == 0;
        }

        /// RFC 9113 sections 6.5.3 and 6.7 require one ACK for every non-ACK
        /// SETTINGS or PING. Never replace an earlier PING's opaque payload.
        fn acknowledge(self: *Self, ack: PendingAck, callbacks: Callbacks) !void {
            if (self.connection.drain_state == .idle) return self.write_ack(ack, callbacks);
            if (self.pending_ack_count == self.pending_acks.len) {
                self.begin_drain(callbacks) catch |err| {
                    if (err != error.WouldBlock) return err;
                };
                if (self.pending_ack_count == self.pending_acks.len) return error.PendingAckCapacityReached;
            }
            const tail = (self.pending_ack_head + self.pending_ack_count) % self.pending_acks.len;
            self.pending_acks[tail] = ack;
            self.pending_ack_count += 1;
            self.begin_drain(callbacks) catch |err| {
                if (err != error.WouldBlock) return err;
            };
        }

        fn write_ack(self: *Self, ack: PendingAck, callbacks: Callbacks) !void {
            switch (ack) {
                .settings => try self.send_empty_frame(.settings, 0x1, 0, callbacks),
                .ping => |payload| try self.send_frame(.ping, 0x1, 0, &payload, callbacks),
            }
        }

        /// Terminates one active stream and invalidates its retained callback state.
        pub fn reset_stream(
            self: *Self,
            stream_id: u32,
            code: ErrorCode,
            callbacks: Callbacks,
        ) !void {
            if (self.connection.streams.find(stream_id) == null) return error.StreamClosed;
            try self.send_reset(stream_id, code, callbacks);
        }

        fn process_frame(self: *Self, frame: []const u8, callbacks: Callbacks) !void {
            const header = connection_module.FrameHeader.parse(frame[0..9]) catch {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            };
            if (!self.connection.peer_settings_seen and
                (header.frame_type != @backingInt(connection_module.FrameType.settings) or
                    header.flags & 0x1 != 0))
            {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            }

            const event = self.connection.receive_frame(frame) catch |err| {
                try self.handle_frame_error(header.stream_id, err, callbacks);
                // Both stream errors debit the connection window before the
                // frame is rejected (RFC 9113 section 6.9).
                if (header.frame_type == @backingInt(connection_module.FrameType.data) and
                    (err == error.StreamFlowControlError or err == error.StreamClosed))
                {
                    try self.acknowledge_rejected_data(header.payload_length, callbacks);
                }
                return;
            };
            switch (event) {
                .ignored, .ping_ack, .goaway => {},
                .settings_ack => {
                    self.connection.apply_initial_receive_window(self.advertised_initial_window()) catch {
                        try self.send_goaway(.flow_control_error, callbacks);
                        return;
                    };
                },
                .settings => {
                    try self.acknowledge(.settings, callbacks);
                    try self.flush_pending(callbacks);
                },
                .window_update => |update| {
                    if (update.stream_index) |index| {
                        try self.flush_pending_stream(index, callbacks);
                    } else {
                        try self.flush_pending(callbacks);
                    }
                },
                .ping => |payload| try self.acknowledge(.{ .ping = payload }, callbacks),
                .stream_reset => |reset_event| {
                    observe.abort(&self.requests[reset_event.stream_index], callbacks.peer_ip);
                    self.close_profile(reset_event.stream_index, .reset);
                    self.notify_stream_closed(
                        reset_event.stream_id,
                        reset_event.stream_index,
                        callbacks,
                    );
                    self.clear_stream(reset_event.stream_index);
                },
                .headers => |headers| try self.receive_headers(headers, callbacks),
                .refused_headers => |headers| {
                    try self.receive_refused_headers(headers, callbacks);
                },
                .locally_reset_headers => |headers| {
                    try self.receive_locally_reset_headers(headers, callbacks);
                },
                .closed_headers => |headers| {
                    try self.receive_closed_headers(headers, callbacks);
                },
                .continuation => |continuation| {
                    try self.receive_continuation(continuation, callbacks);
                },
                .refused_continuation => |continuation| {
                    try self.receive_refused_continuation(continuation, callbacks);
                },
                .locally_reset_continuation => |continuation| {
                    try self.receive_locally_reset_continuation(continuation, callbacks);
                },
                .closed_continuation => |continuation| {
                    try self.receive_closed_continuation(continuation, callbacks);
                },
                .data => |data| {
                    try self.receive_data(header.payload_length, data, callbacks);
                },
                .discarded_data => |data| try self.acknowledge_rejected_data(data.flow_length, callbacks),
            }
        }

        fn receive_headers(
            self: *Self,
            event: connection_module.HeadersEvent,
            callbacks: Callbacks,
        ) !void {
            const is_trailer = self.initial_seen[event.stream_index];
            if (!is_trailer) {
                self.clear_stream(event.stream_index);
                self.initial_seen[event.stream_index] = true;
            }
            self.header_block_length = 0;
            self.header_stream_index = event.stream_index;
            self.header_end_stream = event.end_stream;
            self.header_is_trailer = is_trailer;
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_headers(event.stream_index, event.end_stream, callbacks);
        }

        fn receive_continuation(
            self: *Self,
            event: connection_module.HeadersContinuationEvent,
            callbacks: Callbacks,
        ) !void {
            const index = self.header_stream_index orelse {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            };
            if (index != event.stream_index) {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            }
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_headers(index, self.header_end_stream, callbacks);
        }

        fn receive_refused_headers(
            self: *Self,
            event: connection_module.DiscardedHeadersEvent,
            callbacks: Callbacks,
        ) !void {
            self.header_block_length = 0;
            self.header_stream_index = null;
            self.refused_header_stream_id = event.stream_id;
            self.header_end_stream = false;
            self.header_is_trailer = false;
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_discarded_headers(event.stream_id, .refuse, callbacks);
        }

        fn receive_refused_continuation(
            self: *Self,
            event: connection_module.DiscardedHeadersEvent,
            callbacks: Callbacks,
        ) !void {
            const stream_id = self.refused_header_stream_id orelse {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            };
            if (stream_id != event.stream_id) {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            }
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_discarded_headers(stream_id, .refuse, callbacks);
        }

        fn receive_locally_reset_headers(
            self: *Self,
            event: connection_module.DiscardedHeadersEvent,
            callbacks: Callbacks,
        ) !void {
            self.header_block_length = 0;
            self.header_stream_index = null;
            self.local_reset_header_stream_id = event.stream_id;
            self.header_end_stream = false;
            self.header_is_trailer = false;
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_discarded_headers(event.stream_id, .ignore, callbacks);
        }

        fn receive_locally_reset_continuation(
            self: *Self,
            event: connection_module.DiscardedHeadersEvent,
            callbacks: Callbacks,
        ) !void {
            const stream_id = self.local_reset_header_stream_id orelse {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            };
            if (stream_id != event.stream_id) {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            }
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_discarded_headers(stream_id, .ignore, callbacks);
        }

        fn receive_closed_headers(
            self: *Self,
            event: connection_module.DiscardedHeadersEvent,
            callbacks: Callbacks,
        ) !void {
            self.header_block_length = 0;
            self.header_stream_index = null;
            self.closed_header_stream_id = event.stream_id;
            self.header_end_stream = false;
            self.header_is_trailer = false;
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_discarded_headers(event.stream_id, .stream_closed, callbacks);
        }

        fn receive_closed_continuation(
            self: *Self,
            event: connection_module.DiscardedHeadersEvent,
            callbacks: Callbacks,
        ) !void {
            const stream_id = self.closed_header_stream_id orelse {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            };
            if (stream_id != event.stream_id) {
                try self.send_goaway(.protocol_error, callbacks);
                return;
            }
            if (!try self.append_header_block(event.block, callbacks)) return;
            if (!event.end_headers) return;
            try self.complete_discarded_headers(stream_id, .stream_closed, callbacks);
        }

        fn append_header_block(
            self: *Self,
            fragment: []const u8,
            callbacks: Callbacks,
        ) !bool {
            if (fragment.len > self.header_block.len - self.header_block_length) {
                try self.send_goaway(.compression_error, callbacks);
                return false;
            }
            @memcpy(
                self.header_block[self.header_block_length .. self.header_block_length + fragment.len],
                fragment,
            );
            self.header_block_length += fragment.len;
            return true;
        }

        fn complete_headers(
            self: *Self,
            index: u16,
            end_stream: bool,
            callbacks: Callbacks,
        ) !void {
            const table = &(self.dynamic_table orelse return error.SessionNotInitialized);
            var decoder = hpack.Decoder.init(table, self.request_header_stride);
            if (self.header_is_trailer) {
                const fields = decoder.decode_fields(
                    self.header_block[0..self.header_block_length],
                    self.decoded_headers,
                    self.decoded_header_bytes,
                ) catch |err| {
                    self.finish_header_block();
                    switch (err) {
                        error.HeaderCapacityExceeded,
                        error.HeaderListTooLarge,
                        error.OutputTooSmall,
                        => try self.send_goaway(.enhance_your_calm, callbacks),
                        else => try self.send_goaway(.compression_error, callbacks),
                    }
                    return;
                };
                hpack.validate_trailers(fields) catch {
                    const stream_id = self.connection.streams.stream_ids[index];
                    self.finish_header_block();
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                };
                self.finish_header_block();
                if (!end_stream) {
                    const stream_id = self.connection.streams.stream_ids[index];
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                }
                if (!self.headers_ready[index]) {
                    // Trailers arrived without a completed initial request.
                    const stream_id = self.connection.streams.stream_ids[index];
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                }
                if (self.profile_active(index)) {
                    try self.end_profile_input(index, callbacks);
                    return;
                }
                if (self.streaming[index]) {
                    const stream_id = self.connection.streams.stream_ids[index];
                    const chunk_fn = callbacks.body_chunk_fn orelse {
                        try self.send_reset(stream_id, .internal_error, callbacks);
                        return;
                    };
                    _ = try chunk_fn(callbacks.context, stream_id, "", true);
                    try self.finish_remote(index, stream_id, callbacks);
                    return;
                }
                try self.dispatch(index, callbacks);
                const trailer_stream_id = self.connection.streams.stream_ids[index];
                if (trailer_stream_id != 0) {
                    try self.finish_remote(index, trailer_stream_id, callbacks);
                }
                return;
            }
            const decoded = decoder.decode_request(
                self.header_block[0..self.header_block_length],
                self.decoded_headers,
                self.decoded_header_bytes,
            ) catch |err| {
                self.finish_header_block();
                switch (err) {
                    error.HeaderCapacityExceeded,
                    error.HeaderListTooLarge,
                    error.OutputTooSmall,
                    => try self.send_goaway(.enhance_your_calm, callbacks),
                    error.EmptyHeaderName,
                    error.UppercaseHeaderName,
                    error.InvalidHeaderName,
                    error.InvalidHeaderValue,
                    error.InvalidPseudoHeader,
                    error.DuplicatePseudoHeader,
                    error.DuplicateHost,
                    error.AuthorityHostMismatch,
                    error.PseudoHeaderAfterRegular,
                    error.MissingMethod,
                    error.MissingScheme,
                    error.MissingPath,
                    error.MissingAuthority,
                    error.InvalidMethod,
                    error.InvalidScheme,
                    error.InvalidAuthority,
                    error.InvalidPath,
                    error.InvalidConnectPseudoHeaders,
                    error.InvalidExtendedConnectPseudoHeaders,
                    error.ConnectionSpecificHeader,
                    error.InvalidTe,
                    => {
                        const stream_id = self.connection.streams.stream_ids[index];
                        try self.send_reset(stream_id, .protocol_error, callbacks);
                    },
                    else => try self.send_goaway(.compression_error, callbacks),
                }
                return;
            };

            if (std.mem.eql(u8, decoded.method, "CONNECT") and decoded.protocol == null) {
                const stream_id = self.connection.streams.stream_ids[index];
                if (callbacks.observer) |worker| {
                    observe_connect_refusal(worker, &self.requests[index], decoded.fields);
                }
                self.finish_header_block();
                try self.send_response(
                    stream_id,
                    "501 Not Implemented",
                    "Content-Type: text/plain\r\n",
                    "CONNECT is not supported",
                    callbacks,
                );
                if (end_stream and stream_id != 0) {
                    try self.finish_remote(index, stream_id, callbacks);
                }
                return;
            }

            self.copy_request(index, decoded) catch |err| {
                const stream_id = self.connection.streams.stream_ids[index];
                const code: ErrorCode = switch (err) {
                    error.InvalidContentLength,
                    error.ExtendedConnectDisabled,
                    error.UnsupportedConnect,
                    => .protocol_error,
                    else => .enhance_your_calm,
                };
                try self.send_reset(stream_id, code, callbacks);
                self.finish_header_block();
                return;
            };
            self.headers_ready[index] = true;
            observe.begin(callbacks.observer, &self.requests[index], .http2);
            self.finish_header_block();
            if (decoded.protocol == null) {
                if (try self.open_profile(index, callbacks)) {
                    if (end_stream and self.profile_active(index)) {
                        try self.end_profile_input(index, callbacks);
                    }
                    return;
                }
                if (callbacks.request_head_fn) |head_fn| {
                    const stream_id = self.connection.streams.stream_ids[index];
                    if (stream_id != 0) {
                        switch (try head_fn(
                            callbacks.context,
                            &self.requests[index],
                            stream_id,
                            self.expected_content_lengths[index],
                        )) {
                            .buffered => {},
                            .closed => return,
                            .streaming => {
                                self.streaming[index] = true;
                                if (end_stream) {
                                    const chunk_fn = callbacks.body_chunk_fn orelse {
                                        try self.send_reset(stream_id, .internal_error, callbacks);
                                        return;
                                    };
                                    const result = chunk_fn(callbacks.context, stream_id, "", true) catch {
                                        if (self.connection.streams.find(stream_id) != null) {
                                            // Best-effort reset; the stream cannot retry delivery.
                                            self.send_reset(stream_id, .enhance_your_calm, callbacks) catch {};
                                        }
                                        return;
                                    };
                                    if (result.closed) return;
                                    try self.finish_remote(index, stream_id, callbacks);
                                }
                                return;
                            },
                        }
                    }
                }
            }
            if (self.expected_content_lengths[index]) |expected| {
                if (expected > self.request_body_limit) {
                    const stream_id = self.connection.streams.stream_ids[index];
                    try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                    return;
                }
            }
            if (end_stream or decoded.protocol != null) try self.dispatch(index, callbacks);
            if (end_stream) {
                const stream_id = self.connection.streams.stream_ids[index];
                if (stream_id != 0) try self.finish_remote(index, stream_id, callbacks);
            }
        }

        fn complete_discarded_headers(
            self: *Self,
            stream_id: u32,
            action: DiscardedHeaderAction,
            callbacks: Callbacks,
        ) !void {
            const table = &(self.dynamic_table orelse return error.SessionNotInitialized);
            var decoder = hpack.Decoder.init(table, self.request_header_stride);
            _ = decoder.decode_fields(
                self.header_block[0..self.header_block_length],
                self.decoded_headers,
                self.decoded_header_bytes,
            ) catch |err| {
                self.finish_header_block();
                switch (err) {
                    error.HeaderCapacityExceeded,
                    error.HeaderListTooLarge,
                    error.OutputTooSmall,
                    => try self.send_goaway(.enhance_your_calm, callbacks),
                    else => try self.send_goaway(.compression_error, callbacks),
                }
                return;
            };
            self.finish_header_block();
            switch (action) {
                .ignore => {},
                .refuse => {
                    // GOAWAY already excludes these IDs (RFC 9113 section 6.8).
                    // Reserve reset slots for admitted streams under pressure.
                    if (self.connection.drain_state != .idle and
                        self.pending_reset_count + self.connection.streams.active_count >= max_streams)
                    {
                        return;
                    }
                    try self.send_reset(stream_id, .refused_stream, callbacks);
                },
                .stream_closed => try self.send_reset(stream_id, .stream_closed, callbacks),
            }
        }

        fn receive_data(
            self: *Self,
            flow_length: u32,
            event: connection_module.DataEvent,
            callbacks: Callbacks,
        ) !void {
            const index = event.stream_index;
            const stream_id = self.connection.streams.stream_ids[index];
            if (!self.headers_ready[index] or (self.dispatched[index] and self.requests[index].protocol.len == 0)) {
                try self.send_reset(stream_id, .protocol_error, callbacks);
                try self.acknowledge_rejected_data(flow_length, callbacks);
                return;
            }
            if (self.profile_active(index)) {
                try self.receive_profile_data(index, flow_length, event, callbacks);
                return;
            }

            // RFC 9113 section 6.9.1 accounts for the two windows separately.
            // A full write ring must not prevent delivery of an RFC 8441 Close.
            self.pending_connection_credit += flow_length;
            self.streaming_pending_credits[index] = std.math.add(
                u32,
                self.streaming_pending_credits[index],
                flow_length,
            ) catch return error.StreamWindowOverflow;
            const connection_ready = try self.flush_connection_credit(callbacks);
            if (connection_ready and !self.streaming[index]) {
                _ = try self.flush_stream_credit(index, callbacks);
            }
            if (self.dispatched[index] and self.requests[index].protocol.len > 0) {
                const ws_data_fn = callbacks.ws_data_fn orelse {
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                };
                if (!ws_data_fn(
                    callbacks.context,
                    stream_id,
                    @constCast(event.bytes),
                    event.end_stream,
                )) {
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                }
                if (event.end_stream) try self.finish_remote(index, stream_id, callbacks);
                return;
            }

            if (self.streaming[index]) {
                const chunk_fn = callbacks.body_chunk_fn orelse {
                    try self.send_reset(stream_id, .internal_error, callbacks);
                    return;
                };
                if (self.streaming_paused[index]) {
                    const pending = self.streaming_pending_lengths[index];
                    if (event.bytes.len > self.body_stride - pending) {
                        try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                        return;
                    }
                    @memcpy(self.body_bytes(index)[pending..][0..event.bytes.len], event.bytes);
                    self.streaming_pending_lengths[index] = pending + event.bytes.len;
                    if (event.end_stream) self.streaming_end_pending[index] = true;
                    return;
                }
                const result = chunk_fn(callbacks.context, stream_id, event.bytes, event.end_stream) catch {
                    if (self.connection.streams.find(stream_id) != null) {
                        try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                    }
                    return;
                };
                if (result.closed) return;
                if (result.consumed > event.bytes.len) {
                    try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                    return;
                }
                if (result.consumed < event.bytes.len) {
                    const suffix = event.bytes[result.consumed..];
                    if (suffix.len > self.body_stride) {
                        try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                        return;
                    }
                    @memcpy(self.body_bytes(index)[0..suffix.len], suffix);
                    self.streaming_pending_lengths[index] = suffix.len;
                    self.streaming_paused[index] = true;
                } else if (result.paused) {
                    self.streaming_paused[index] = true;
                }
                if (self.streaming_paused[index]) {
                    if (event.end_stream) self.streaming_end_pending[index] = true;
                    return;
                }
                if (connection_ready) _ = try self.flush_stream_credit(index, callbacks);
                if (event.end_stream) try self.finish_remote(index, stream_id, callbacks);
                return;
            }
            if (self.body_lengths[index] > self.request_body_limit or
                event.bytes.len > self.request_body_limit - self.body_lengths[index])
            {
                try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                return;
            }
            if (event.bytes.len > self.body_stride - self.body_lengths[index]) {
                try self.send_reset(stream_id, .enhance_your_calm, callbacks);
                return;
            }
            if (self.expected_content_lengths[index]) |expected| {
                if (event.bytes.len > expected -| self.body_lengths[index]) {
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                }
            }
            @memcpy(
                self.body_bytes(index)[self.body_lengths[index] .. self.body_lengths[index] + event.bytes.len],
                event.bytes,
            );
            self.body_lengths[index] += event.bytes.len;
            if (event.end_stream) {
                try self.dispatch(index, callbacks);
                try self.finish_remote(index, stream_id, callbacks);
            }
        }

        fn flush_stream_credit(self: *Self, index: u16, callbacks: Callbacks) !bool {
            const credit = self.streaming_pending_credits[index];
            if (credit == 0) return true;
            // A paused body sink has not released its retained suffix yet.
            // Profiles separately count only accepted bytes.
            if (self.streaming[index] and self.streaming_paused[index]) return true;
            const stream_id = self.connection.streams.stream_ids[index];
            const state = self.connection.streams.states[index];
            if (stream_id != 0 and (state == .open or state == .half_closed_local)) {
                self.send_window_update(stream_id, credit, callbacks) catch |err| {
                    if (err == error.WouldBlock) return false;
                    return err;
                };
                try self.connection.restore_stream_receive_credit(index, credit);
            }
            self.streaming_pending_credits[index] = 0;
            return true;
        }

        /// Retries retained DATA after an application pause.
        pub fn resume_stream_body(self: *Self, stream_id: u32, callbacks: Callbacks) !void {
            const index = self.connection.streams.find(stream_id) orelse return;
            if (!self.streaming[index] or !self.streaming_paused[index]) return;
            const chunk_fn = callbacks.body_chunk_fn orelse return error.StreamBodyUnavailable;
            const pending = self.streaming_pending_lengths[index];
            if (pending != 0) {
                const bytes = self.body_bytes(index)[0..pending];
                const result = chunk_fn(callbacks.context, stream_id, bytes, false) catch {
                    self.streaming_paused[index] = false;
                    self.streaming_pending_lengths[index] = 0;
                    self.streaming_end_pending[index] = false;
                    if (self.connection.streams.find(stream_id) != null) {
                        // Best-effort reset; the paused stream cannot retry delivery.
                        self.send_reset(stream_id, .enhance_your_calm, callbacks) catch {};
                    }
                    return error.BodyDeliveryFailed;
                };
                if (result.closed) return;
                if (result.consumed > pending) return error.InvalidBodyProgress;
                if (result.consumed < pending) {
                    const remaining = pending - result.consumed;
                    std.mem.copyForwards(u8, self.body_bytes(index)[0..remaining], bytes[result.consumed..]);
                    self.streaming_pending_lengths[index] = remaining;
                    if (result.paused) return;
                    return error.InvalidBodyProgress;
                }
                self.streaming_pending_lengths[index] = 0;
                if (result.paused) return;
            }
            self.streaming_paused[index] = false;
            if (try self.flush_connection_credit(callbacks)) {
                _ = try self.flush_stream_credit(index, callbacks);
            }
            if (self.streaming_end_pending[index]) {
                self.streaming_end_pending[index] = false;
                _ = try chunk_fn(callbacks.context, stream_id, "", true);
                try self.finish_remote(index, stream_id, callbacks);
            }
        }

        fn dispatch(self: *Self, index: u16, callbacks: Callbacks) !void {
            if (self.dispatched[index]) return;
            const stream_id = self.connection.streams.stream_ids[index];
            // A released slot reports stream 0; never dispatch a stale stream.
            if (stream_id == 0) return;
            if (self.expected_content_lengths[index]) |expected| {
                if (expected != self.body_lengths[index]) {
                    try self.send_reset(stream_id, .protocol_error, callbacks);
                    return;
                }
            }
            self.dispatched[index] = true;
            self.requests[index].body = self.body_bytes(index)[0..self.body_lengths[index]];
            self.callback_active[index] = true;
            callbacks.request_fn(callbacks.context, &self.requests[index], stream_id) catch {
                self.callback_active[index] = false;
                if (self.connection.streams.find(stream_id) != null) {
                    try self.send_reset(stream_id, .internal_error, callbacks);
                }
                return;
            };
            self.callback_active[index] = false;
            if (self.connection.streams.find(stream_id) == null) self.clear_stream(index);
        }

        fn observe_connect_refusal(
            worker: *const observe.Worker,
            request: *Request,
            fields: []const hpack.Header,
        ) void {
            // Ordinary CONNECT has no path. Never log its authority as the target.
            request.method = "CONNECT";
            // HPACK storage is valid only until the next block. begin copies the parent.
            defer request.header_count = 0;
            for (fields) |field| {
                if (!std.mem.eql(u8, field.name, "traceparent") and
                    !std.mem.eql(u8, field.name, "tracestate")) continue;
                request.add_header(field.name, field.value) catch {
                    // An incomplete context must start a fresh trace.
                    request.header_count = 0;
                    break;
                };
            }
            observe.begin(worker, request, .http2);
        }

        fn copy_request(self: *Self, index: u16, decoded: hpack.Request) !void {
            if (decoded.protocol != null and !self.connection.local_settings.enable_connect_protocol) {
                return error.ExtendedConnectDisabled;
            }
            const raw_target = decoded.path orelse return error.UnsupportedConnect;
            self.requests[index] = .{};
            const extra_capacity = self.header_extra_names.len / max_streams;
            const extra_start = @as(usize, index) * extra_capacity;
            self.requests[index].extra_header_names = self.header_extra_names[extra_start..][0..extra_capacity];
            self.requests[index].extra_header_values = self.header_extra_values[extra_start..][0..extra_capacity];
            const route_capacity = self.route_param_names.len / max_streams;
            const route_start = @as(usize, index) * route_capacity;
            self.requests[index].extra_param_names = self.route_param_names[route_start..][0..route_capacity];
            self.requests[index].extra_param_values = self.route_param_values[route_start..][0..route_capacity];
            self.request_storage_lengths[index] = 0;
            self.body_lengths[index] = 0;
            self.expected_content_lengths[index] = null;
            self.dispatched[index] = false;
            self.response_started[index] = false;
            self.streaming[index] = false;
            self.streaming_paused[index] = false;
            self.streaming_end_pending[index] = false;
            self.streaming_pending_lengths[index] = 0;
            self.streaming_pending_credits[index] = 0;
            self.streaming_middleware_header_lengths[index] = 0;

            self.requests[index].method = try self.copy_request_bytes(index, decoded.method);
            if (decoded.protocol) |protocol| {
                self.requests[index].protocol = try self.copy_request_bytes(index, protocol);
            }
            const target = try self.copy_request_bytes(index, raw_target);
            self.requests[index].target = target;
            const query_offset = std.mem.indexOfScalar(u8, target, '?');
            if (query_offset) |offset| {
                self.requests[index].path = target[0..offset];
                self.requests[index].query = target[offset + 1 ..];
            } else {
                self.requests[index].path = target;
            }

            var has_host = false;
            for (decoded.fields) |field| {
                const name = try self.copy_request_bytes(index, field.name);
                const value = try self.copy_request_bytes(index, field.value);
                self.requests[index].add_header(name, value) catch |err| switch (err) {
                    error.HeaderCapacityReached => return error.HeaderCapacityExceeded,
                };
                if (std.mem.eql(u8, field.name, "host")) has_host = true;
                if (std.mem.eql(u8, field.name, "content-length")) {
                    if (self.expected_content_lengths[index] != null) {
                        return error.InvalidContentLength;
                    }
                    self.expected_content_lengths[index] = try parse_content_length(field.value);
                }
            }
            if (has_host or decoded.authority == null) return;
            const host_name = try self.copy_request_bytes(index, "host");
            const host_value = try self.copy_request_bytes(index, decoded.authority.?);
            self.requests[index].add_header(host_name, host_value) catch |err| switch (err) {
                error.HeaderCapacityReached => return error.HeaderCapacityExceeded,
            };
        }

        fn copy_request_bytes(self: *Self, index: u16, bytes: []const u8) ![]const u8 {
            const start = self.request_storage_lengths[index];
            const storage = self.request_bytes(index);
            if (bytes.len > storage.len - start) {
                return error.RequestStorageExceeded;
            }
            const end = start + bytes.len;
            @memcpy(storage[start..end], bytes);
            self.request_storage_lengths[index] = end;
            return storage[start..end];
        }

        /// Dynamic-table byte capacity advertised in SETTINGS_HEADER_TABLE_SIZE.
        ///
        /// The decoder allowance is bound to the same value so a peer that
        /// legally sizes its encoder up to the advertised maximum is never
        /// rejected for exceeding an undisclosed limit.
        fn advertised_table_size(self: *const Self) u32 {
            return @intCast(@min(self.dynamic_bytes.len, std.math.maxInt(u32)));
        }

        fn advertised_initial_window(self: *const Self) u32 {
            return @intCast(@min(self.body_stride, 0x7fff_ffff));
        }

        fn send_settings(self: *Self, callbacks: Callbacks) !void {
            if (self.settings_sent) return;
            var payload: [36]u8 = undefined;
            write_setting(payload[0..6], 0x1, self.advertised_table_size());
            write_setting(payload[6..12], 0x2, 0);
            write_setting(payload[12..18], 0x3, @intCast(max_streams));
            write_setting(payload[18..24], 0x4, self.advertised_initial_window());
            write_setting(
                payload[24..30],
                0x6,
                @intCast(@min(self.request_header_stride, std.math.maxInt(u32))),
            );
            write_setting(payload[30..36], 0x8, 1);
            try self.send_frame(.settings, 0, 0, &payload, callbacks);
            self.settings_sent = true;
        }

        /// Sends an interim 100 response without committing final headers.
        pub fn send_continue(self: *Self, stream_id: u32, callbacks: Callbacks) !void {
            const block = try hpack.encode_response(100, &.{}, self.response_encode);
            try self.send_headers(stream_id, block, false, callbacks);
        }

        fn send_headers(
            self: *Self,
            stream_id: u32,
            block: []const u8,
            end_stream: bool,
            callbacks: Callbacks,
        ) !void {
            try self.validate_response_headers(block.len, callbacks);
            const flags: u8 = 0x4 | @as(u8, @intFromBool(end_stream));
            try self.send_frame(.headers, flags, stream_id, block, callbacks);
        }

        fn validate_response_headers(
            self: *const Self,
            block_length: usize,
            callbacks: Callbacks,
        ) !void {
            if (block_length > self.response_header_stride) {
                return error.ResponseHeadersTooLarge;
            }
            if (block_length > self.connection.peer_settings.max_frame_size or
                block_length > callbacks.max_frame_payload)
            {
                return error.ResponseHeadersTooLarge;
            }
        }

        /// Largest DATA payload accepted by the peer and transport for this call.
        pub fn data_frame_capacity(self: *const Self, callbacks: Callbacks) usize {
            return @min(
                @as(usize, self.connection.peer_settings.max_frame_size),
                callbacks.max_frame_payload,
            );
        }

        fn send_data(
            self: *Self,
            index: u16,
            stream_id: u32,
            bytes: []const u8,
            callbacks: Callbacks,
        ) !void {
            if (bytes.len == 0) return;
            if (bytes.len > self.data_frame_capacity(callbacks)) {
                return error.ResponseDataTooLarge;
            }
            try self.send_data_frame(index, stream_id, bytes, 0, callbacks);
        }

        fn flush_pending_stream(
            self: *Self,
            index: u16,
            callbacks: Callbacks,
        ) !void {
            if (index >= max_streams) return;
            if (!self.pending_response_active[index] and !self.pending_stream_end[index]) {
                return;
            }
            if (!self.connection.streams.active[index]) {
                self.clear_pending_response(index);
                return;
            }
            const stream_id = self.connection.streams.stream_ids[index];
            if (self.pending_response_active[index] and self.pending_header_ready[index]) {
                const header_block = self.response_header_bytes(index)[0..self.pending_header_lengths[index]];
                const end_stream = self.pending_body_lengths[index] == 0;
                self.send_headers(stream_id, header_block, end_stream, callbacks) catch |err| {
                    if (err == error.WouldBlock) return;
                    return err;
                };
                self.requests[index].observation.status = self.pending_statuses[index];
                self.pending_header_ready[index] = false;
                if (end_stream) {
                    self.clear_pending_response(index);
                    try self.finish_local(index, callbacks);
                    return;
                }
            }

            const frame_capacity = self.data_frame_capacity(callbacks);
            while (self.pending_response_active[index] and
                self.pending_body_offsets[index] < self.pending_body_lengths[index])
            {
                const connection_credit = self.connection.connection_send_window;
                const stream_credit = self.connection.streams.send_windows[index];
                const available_credit = @min(connection_credit, stream_credit);
                if (available_credit <= 0 or frame_capacity == 0) return;

                const offset = self.pending_body_offsets[index];
                const remaining = self.pending_body_lengths[index] - offset;
                const frame_size = @min(
                    remaining,
                    @min(
                        frame_capacity,
                        @as(usize, @intCast(available_credit)),
                    ),
                );
                const final = frame_size == remaining;
                const flags: u8 = @intFromBool(final);
                self.send_data_frame(
                    index,
                    stream_id,
                    self.response_body_bytes(index)[offset .. offset + frame_size],
                    flags,
                    callbacks,
                ) catch |err| {
                    if (err == error.WouldBlock) return;
                    return err;
                };
                self.pending_body_offsets[index] += frame_size;
                if (!final) continue;

                self.clear_pending_response(index);
                try self.finish_local(index, callbacks);
                return;
            }

            if (!self.pending_stream_end[index]) return;
            self.send_empty_frame(.data, 0x1, stream_id, callbacks) catch |err| {
                if (err == error.WouldBlock) return;
                return err;
            };
            self.pending_stream_end[index] = false;
            try self.finish_local(index, callbacks);
        }

        fn send_data_frame(
            self: *Self,
            index: u16,
            stream_id: u32,
            bytes: []const u8,
            flags: u8,
            callbacks: Callbacks,
        ) !void {
            try self.connection.reserve_send_credit(index, bytes.len);
            self.send_frame(.data, flags, stream_id, bytes, callbacks) catch |err| {
                self.connection.refund_send_credit(index, bytes.len);
                return err;
            };
            observe.sent(&self.requests[index], bytes.len);
        }

        fn finish_local(self: *Self, index: u16, callbacks: Callbacks) !void {
            const stream_id = self.connection.streams.stream_ids[index];
            const released = try self.connection.close_local(index);
            const request = &self.requests[index];
            observe.finish(request, request.observation.status, callbacks.peer_ip);
            if (!released) return;
            self.close_profile(index, .completed);
            self.notify_stream_closed(stream_id, index, callbacks);
            if (!self.callback_active[index]) self.clear_stream(index);
        }

        fn finish_remote(
            self: *Self,
            index: u16,
            stream_id: u32,
            callbacks: Callbacks,
        ) !void {
            const active_index = self.connection.streams.find(stream_id) orelse return;
            if (active_index != index) return;
            const released = try self.connection.finish_remote(index);
            if (!released) return;
            self.close_profile(index, .completed);
            self.notify_stream_closed(stream_id, index, callbacks);
            if (!self.callback_active[index]) self.clear_stream(index);
        }

        fn send_window_update(
            self: *Self,
            stream_id: u32,
            increment: u32,
            callbacks: Callbacks,
        ) !void {
            var payload: [4]u8 = undefined;
            std.mem.writeInt(u32, &payload, increment, .big);
            try self.send_frame(.window_update, 0, stream_id, &payload, callbacks);
        }

        fn send_reset(
            self: *Self,
            stream_id: u32,
            code: ErrorCode,
            callbacks: Callbacks,
        ) !void {
            // RST_STREAM on stream 0 is a connection error; refuse to emit it.
            if (stream_id == 0) return;
            if (callbacks.max_frame_payload < 4) return error.ResetFrameTooLarge;
            if (self.has_pending_reset(stream_id)) {
                _ = try self.flush_pending_resets(callbacks);
                return;
            }
            if (self.connection.was_locally_reset(stream_id)) return;
            if (self.pending_reset_count == max_streams) {
                _ = try self.flush_pending_resets(callbacks);
                if (self.pending_reset_count == max_streams) return error.PendingResetCapacityReached;
            }

            // Run the close callback before queueing the reset. An H2 WebSocket
            // close callback may still send a final frame on this stream; the
            // reset must follow it, never precede it (RFC 9113 section 6.4).
            var reset_by_callback = false;
            if (self.connection.streams.find(stream_id)) |index| {
                observe.abort(&self.requests[index], callbacks.peer_ip);
                self.close_profile(index, .reset);
                self.notify_stream_closed(stream_id, index, callbacks);
                reset_by_callback = self.connection.was_locally_reset(stream_id);
                _ = self.connection.reset_local(index);
                self.clear_stream(index);
            } else {
                self.connection.record_local_reset(stream_id);
            }

            // A close callback may have reset this stream itself. Retain one
            // reset intent, not a duplicate frame after the callback.
            if (reset_by_callback) {
                _ = try self.flush_pending_resets(callbacks);
                return;
            }

            const tail = (self.pending_reset_head + self.pending_reset_count) % max_streams;
            self.pending_resets[tail] = .{ .stream_id = stream_id, .code = code };
            self.pending_reset_count += 1;
            _ = try self.flush_pending_resets(callbacks);
        }

        fn has_pending_reset(self: *const Self, stream_id: u32) bool {
            for (0..self.pending_reset_count) |offset| {
                const index = (self.pending_reset_head + offset) % max_streams;
                if (self.pending_resets[index].stream_id == stream_id) return true;
            }
            return false;
        }

        /// A reset leaves the FIFO only after the transport accepts every byte.
        fn flush_pending_resets(self: *Self, callbacks: Callbacks) anyerror!bool {
            if (self.pending_reset_count != 0 and callbacks.max_frame_payload < 4) {
                return error.ResetFrameTooLarge;
            }
            while (self.pending_reset_count != 0) {
                const pending = self.pending_resets[self.pending_reset_head];
                var payload: [4]u8 = undefined;
                std.mem.writeInt(u32, &payload, @backingInt(pending.code), .big);
                self.send_frame(.rst_stream, 0, pending.stream_id, &payload, callbacks) catch |err| {
                    if (err == error.WouldBlock) return false;
                    return err;
                };
                self.pending_reset_head = (self.pending_reset_head + 1) % max_streams;
                self.pending_reset_count -= 1;
            }
            return true;
        }

        fn send_goaway(self: *Self, code: ErrorCode, callbacks: Callbacks) !void {
            if (self.closed) return;
            self.closed = true;
            self.abort_observations(callbacks.peer_ip);
            try self.write_goaway(code, callbacks);
        }

        fn write_goaway(self: *Self, code: ErrorCode, callbacks: Callbacks) !void {
            // A later fatal GOAWAY must never increase the boundary (RFC 9113 section 6.8).
            const last_id = if (self.connection.drain_state == .idle)
                self.connection.highest_peer_stream_id
            else
                self.connection.last_admitted_stream_id;
            var payload: [8]u8 = undefined;
            std.mem.writeInt(u32, payload[0..4], last_id, .big);
            std.mem.writeInt(u32, payload[4..8], @backingInt(code), .big);
            try self.send_frame(.goaway, 0, 0, &payload, callbacks);
        }

        fn handle_frame_error(
            self: *Self,
            stream_id: u32,
            err: anyerror,
            callbacks: Callbacks,
        ) !void {
            switch (err) {
                error.IdleStream,
                error.UnexpectedStreamId,
                => try self.send_goaway(.protocol_error, callbacks),
                error.StreamCapacityReached => try self.send_reset(
                    stream_id,
                    .refused_stream,
                    callbacks,
                ),
                error.StreamClosed => try self.send_reset(stream_id, .stream_closed, callbacks),
                error.StreamFlowControlError => try self.send_reset(
                    stream_id,
                    .flow_control_error,
                    callbacks,
                ),
                error.StreamProtocolError,
                error.StreamDependsOnItself,
                => try self.send_reset(stream_id, .protocol_error, callbacks),
                error.FlowControlError,
                error.ConnectionFlowControlError,
                => try self.send_goaway(.flow_control_error, callbacks),
                error.FrameTooLarge, error.InvalidFrameSize => {
                    try self.send_goaway(.frame_size_error, callbacks);
                },
                else => try self.send_goaway(.protocol_error, callbacks),
            }
        }

        fn send_empty_frame(
            self: *Self,
            frame_type: connection_module.FrameType,
            flags: u8,
            stream_id: u32,
            callbacks: Callbacks,
        ) !void {
            try self.send_frame(frame_type, flags, stream_id, "", callbacks);
        }

        fn send_frame(
            self: *Self,
            frame_type: connection_module.FrameType,
            flags: u8,
            stream_id: u32,
            payload: []const u8,
            callbacks: Callbacks,
        ) !void {
            // A shorter DATA, reset or credit update cannot overtake a
            // parked GOAWAY or ACK, even when it fits the remaining ring.
            if ((self.connection.drain_state == .pending or self.pending_ack_count != 0) and
                frame_type != .goaway and frame_type != .settings and frame_type != .ping)
            {
                return error.WouldBlock;
            }
            if ((frame_type == .headers or frame_type == .data) and
                !try self.flush_pending_resets(callbacks)) return error.WouldBlock;
            var frame_header: [9]u8 = undefined;
            try (connection_module.FrameHeader{
                .payload_length = @intCast(payload.len),
                .frame_type = @backingInt(frame_type),
                .flags = flags,
                .stream_id = stream_id,
            }).encode(&frame_header);
            try callbacks.write_fn(callbacks.context, &.{ &frame_header, payload });
        }

        /// Stores middleware response headers for one stream until body end.
        pub fn stash_stream_headers(self: *Self, stream_id: u32, headers: []const u8) void {
            const index = self.connection.streams.find(stream_id) orelse return;
            if (headers.len > self.response_header_stride) return;
            @memcpy(self.response_header_bytes(index)[0..headers.len], headers);
            self.streaming_middleware_header_lengths[index] = @intCast(headers.len);
        }

        /// Copies stashed middleware response headers into `output`.
        pub fn take_stream_headers(self: *Self, index: u16, output: []u8) usize {
            if (index >= max_streams) return 0;
            const length = self.streaming_middleware_header_lengths[index];
            if (length == 0 or length > output.len) return 0;
            @memcpy(output[0..length], self.response_header_bytes(index)[0..length]);
            self.streaming_middleware_header_lengths[index] = 0;
            return length;
        }

        fn clear_stream(self: *Self, index: u16) void {
            if (index >= max_streams) return;
            if (self.profile_runtime) |runtime| {
                if (runtime.slots[index].callback_active) return;
            }
            self.requests[index] = .{};
            self.request_storage_lengths[index] = 0;
            self.body_lengths[index] = 0;
            self.expected_content_lengths[index] = null;
            self.headers_ready[index] = false;
            self.initial_seen[index] = false;
            self.dispatched[index] = false;
            self.callback_active[index] = false;
            self.response_started[index] = false;
            self.streaming[index] = false;
            self.streaming_middleware_header_lengths[index] = 0;
            self.streaming_paused[index] = false;
            self.streaming_end_pending[index] = false;
            self.streaming_pending_lengths[index] = 0;
            self.streaming_pending_credits[index] = 0;
            self.stream_write_retry_required[index] = false;
            self.clear_pending_response(index);
            if (self.header_stream_index == index) {
                self.finish_header_block();
            }
        }

        fn clear_pending_response(self: *Self, index: u16) void {
            self.pending_header_lengths[index] = 0;
            self.pending_statuses[index] = 0;
            self.pending_body_lengths[index] = 0;
            self.pending_body_offsets[index] = 0;
            self.pending_header_ready[index] = false;
            self.pending_response_active[index] = false;
            self.pending_stream_end[index] = false;
        }

        fn finish_header_block(self: *Self) void {
            self.header_stream_index = null;
            self.refused_header_stream_id = null;
            self.local_reset_header_stream_id = null;
            self.closed_header_stream_id = null;
            self.header_block_length = 0;
            self.header_end_stream = false;
            self.header_is_trailer = false;
        }

        fn notify_stream_closed(
            self: *Self,
            stream_id: u32,
            index: u16,
            callbacks: Callbacks,
        ) void {
            _ = self;
            const callback = callbacks.stream_closed_fn orelse return;
            callback(callbacks.context, stream_id, index);
        }

        fn profile_active(self: *const Self, index: u16) bool {
            const runtime = self.profile_runtime orelse return false;
            return runtime.slots[index].id != 0;
        }

        fn open_profile(self: *Self, index: u16, callbacks: Callbacks) !bool {
            const binding = callbacks.profile orelse return false;
            const request = &self.requests[index];
            if (!binding.matches(binding.context, request)) return false;

            const id = self.connection.streams.stream_ids[index];
            const runtime = self.profile_runtime orelse {
                try self.send_reset(id, .refused_stream, callbacks);
                return true;
            };
            if (binding.state_size > runtime.state_size) {
                try self.send_reset(id, .refused_stream, callbacks);
                return true;
            }
            if (runtime.callbacks) |current| {
                if (current.profile != binding or current.context != callbacks.context or
                    current.write_fn != callbacks.write_fn) return error.ProfileBindingChanged;
            }
            runtime.callbacks = callbacks;
            runtime.slots[index] = .{ .id = id, .callback_active = true };
            binding.open(self.profile_call(index), request);
            self.end_profile_callback(index);
            return true;
        }

        fn profile_call(self: *Self, index: u16) profile.Call {
            const runtime = self.profile_runtime.?;
            const binding = runtime.callbacks.?.profile.?;
            const start = @as(usize, index) * runtime.state_stride;
            return .{
                .context = binding.context,
                .state = @alignCast(runtime.states[start..][0..binding.state_size]),
                .stream = .{
                    .context = self,
                    .id = runtime.slots[index].id,
                    .generation = runtime.generation,
                    .index = index,
                    .write_head_fn = write_profile_head,
                    .write_data_fn = write_profile_data,
                    .reset_fn = reset_profile,
                },
            };
        }

        fn receive_profile_data(
            self: *Self,
            index: u16,
            flow_length: u32,
            event: connection_module.DataEvent,
            callbacks: Callbacks,
        ) !void {
            const runtime = self.profile_runtime.?;
            self.pending_connection_credit += flow_length;
            const id = runtime.slots[index].id;
            // A connection may progress while one consumer withholds its own
            // window. Restore the stream window only for accepted bytes.
            self.streaming_pending_credits[index] += flow_length - @as(u32, @intCast(event.bytes.len));
            if (self.expected_content_lengths[index]) |expected| {
                if (event.bytes.len > expected -| self.body_lengths[index]) {
                    try self.send_reset(id, .protocol_error, callbacks);
                    // route_http2_data() pumps profiles after receive(), which
                    // flushes the connection credit accumulated above.
                    return;
                }
                self.body_lengths[index] += event.bytes.len;
            }
            if (self.connection.streams.states[index] == .half_closed_local) {
                self.streaming_pending_credits[index] += @intCast(event.bytes.len);
            } else {
                const suffix = try self.consume_profile_bytes(index, event.bytes, callbacks);
                if (!self.profile_active(index)) return;
                if (suffix.len != 0) {
                    const pending = self.streaming_pending_lengths[index];
                    if (suffix.len > self.body_stride - pending) {
                        // Before ACK, RFC 9113 section 6.9.3 permits resetting
                        // a stream whose old window exceeds the new bound.
                        try self.send_reset(id, .flow_control_error, callbacks);
                        _ = try self.flush_receive_credit(callbacks);
                        return;
                    }
                    @memcpy(self.body_bytes(index)[pending..][0..suffix.len], suffix);
                    self.streaming_pending_lengths[index] = pending + suffix.len;
                }
            }
            if (event.end_stream) try self.end_profile_input(index, callbacks);
            _ = try self.flush_receive_credit(callbacks);
        }

        fn consume_profile_bytes(
            self: *Self,
            index: u16,
            bytes: []const u8,
            callbacks: Callbacks,
        ) ![]const u8 {
            if (bytes.len == 0 or self.streaming_paused[index]) return bytes;
            const result = self.call_profile_data(index, bytes, false);
            if (!self.profile_active(index)) return &.{};
            if (result.consumed > bytes.len) {
                try self.send_reset(self.profile_runtime.?.slots[index].id, .internal_error, callbacks);
                return &.{};
            }
            const consumed = if (self.connection.streams.states[index] == .half_closed_local)
                bytes.len
            else
                result.consumed;
            self.streaming_pending_credits[index] += @intCast(consumed);
            self.streaming_paused[index] = self.connection.streams.states[index] != .half_closed_local and
                (result.paused or consumed < bytes.len);
            if (self.streaming_paused[index]) self.profile_runtime.?.slots[index].waiting = true;
            return bytes[consumed..];
        }

        fn end_profile_input(self: *Self, index: u16, callbacks: Callbacks) !void {
            const id = self.profile_runtime.?.slots[index].id;
            if (self.expected_content_lengths[index]) |expected| {
                if (expected != self.body_lengths[index]) {
                    try self.send_reset(id, .protocol_error, callbacks);
                    return;
                }
            }
            try self.finish_remote(index, id, callbacks);
            if (!self.profile_active(index)) return;
            if (self.streaming_paused[index]) {
                self.streaming_end_pending[index] = true;
                return;
            }
            _ = self.call_profile_data(index, &.{}, true);
        }

        fn call_profile_data(self: *Self, index: u16, bytes: []const u8, end_stream: bool) profile.DataResult {
            const runtime = self.profile_runtime.?;
            const binding = runtime.callbacks.?.profile.?;
            runtime.slots[index].callback_active = true;
            defer self.end_profile_callback(index);
            return binding.data(self.profile_call(index), bytes, end_stream);
        }

        fn flush_connection_credit(self: *Self, callbacks: Callbacks) !bool {
            const connection_credit = self.pending_connection_credit;
            if (connection_credit == 0) return true;
            self.send_window_update(0, connection_credit, callbacks) catch |err| {
                if (err == error.WouldBlock) return false;
                return err;
            };
            _ = try self.connection.restore_connection_receive_credit(connection_credit);
            self.pending_connection_credit = 0;
            return true;
        }

        fn flush_receive_credit(self: *Self, callbacks: Callbacks) !bool {
            if (!try self.flush_connection_credit(callbacks)) return false;
            const runtime = self.profile_runtime orelse return true;
            if (runtime.callbacks == null) return true;
            for (runtime.slots, 0..) |slot, index| {
                if (slot.id == 0 or !self.connection.streams.active[index]) continue;
                if (!try self.flush_stream_credit(@intCast(index), callbacks)) return false;
            }
            return true;
        }

        /// Retries profiles after the socket drains or the peer grants credit.
        pub fn pump_profiles(self: *Self, callbacks: Callbacks) !void {
            const runtime = self.profile_runtime orelse return;
            const binding = (runtime.callbacks orelse return).profile.?;
            if (runtime.transport_failed) return error.ProfileTransportFailed;
            if (!try self.flush_receive_credit(callbacks)) return;
            for (0..max_streams) |index| {
                const slot = &runtime.slots[index];
                if (!slot.waiting) continue;
                slot.waiting = false;
                slot.callback_active = true;
                binding.writable(self.profile_call(@intCast(index)));
                self.end_profile_callback(@intCast(index));
                if (runtime.transport_failed) return error.ProfileTransportFailed;
                if (slot.id == 0 or slot.waiting) continue;
                if (self.streaming_paused[index]) try self.resume_profile_input(@intCast(index), callbacks);
                if (runtime.transport_failed) return error.ProfileTransportFailed;
            }
            _ = try self.flush_receive_credit(callbacks);
        }

        fn resume_profile_input(self: *Self, index: u16, callbacks: Callbacks) !void {
            self.streaming_paused[index] = false;
            const pending = self.streaming_pending_lengths[index];
            const bytes = self.body_bytes(index)[0..pending];
            const suffix = if (self.connection.streams.states[index] == .half_closed_local) drop: {
                self.streaming_pending_credits[index] += @intCast(pending);
                break :drop bytes[bytes.len..];
            } else try self.consume_profile_bytes(index, bytes, callbacks);
            if (!self.profile_active(index)) return;
            std.mem.copyForwards(u8, bytes[0..suffix.len], suffix);
            self.streaming_pending_lengths[index] = suffix.len;
            if (!self.streaming_paused[index] and self.streaming_end_pending[index]) {
                self.streaming_end_pending[index] = false;
                _ = self.call_profile_data(index, &.{}, true);
            }
        }

        fn close_profile(self: *Self, index: u16, reason: profile.CloseReason) void {
            const runtime = self.profile_runtime orelse return;
            const slot = &runtime.slots[index];
            if (slot.id == 0 or slot.close_reason != null) return;
            if (reason == .connection_closed) {
                observe.abort(&self.requests[index], runtime.callbacks.?.peer_ip);
            }
            slot.close_reason = reason;
            if (!slot.callback_active) self.end_profile_callback(index);
        }

        fn end_profile_callback(self: *Self, index: u16) void {
            const runtime = self.profile_runtime.?;
            const slot = &runtime.slots[index];
            const was_active = slot.callback_active;
            slot.callback_active = false;
            const reason = slot.close_reason orelse return;
            const close = runtime.callbacks.?.profile.?.close;
            const call = self.profile_call(index);
            slot.* = .{};
            close(call, reason);
            if (was_active and !self.connection.streams.active[index]) self.clear_stream(index);
        }

        fn acknowledge_rejected_data(self: *Self, amount: u32, callbacks: Callbacks) !void {
            self.pending_connection_credit += amount;
            _ = try self.flush_receive_credit(callbacks);
        }

        /// Invalidates every admitted profile before its connection is released.
        pub fn close_profiles(self: *Self) void {
            const runtime = self.profile_runtime orelse return;
            if (runtime.callbacks == null) return;
            for (0..max_streams) |index| self.close_profile(@intCast(index), .connection_closed);
        }

        fn profile_output_session(stream: profile.Stream) profile.WriteError!*Self {
            const self: *Self = @ptrCast(@alignCast(stream.context));
            const runtime = self.profile_runtime orelse return error.StreamClosed;
            if (self.closed or runtime.transport_failed or runtime.generation != stream.generation) {
                return error.StreamClosed;
            }
            if (stream.index >= max_streams) return error.StreamClosed;
            const slot = runtime.slots[stream.index];
            if (slot.id == 0 or slot.id != stream.id or slot.close_reason != null) return error.StreamClosed;
            const streams = &self.connection.streams;
            if (!streams.active[stream.index] or streams.stream_ids[stream.index] != stream.id) return error.StreamClosed;
            return switch (streams.states[stream.index]) {
                .open, .half_closed_remote => self,
                else => error.StreamClosed,
            };
        }

        fn write_profile_head(
            stream: profile.Stream,
            kind: profile.HeadKind,
            status: u16,
            fields: []const profile.Header,
        ) profile.WriteError!void {
            const self = try profile_output_session(stream);
            const index = stream.index;
            if (self.response_started[index] != (kind == .trailers)) return error.InvalidHeaders;
            if (fields.len > self.response_fields.len - @as(usize, @intFromBool(kind != .trailers))) {
                return error.InvalidHeaders;
            }
            if (kind == .initial and (status_forbids_body(status) or
                std.mem.eql(u8, self.requests[index].method, "HEAD"))) return error.InvalidHeaders;
            for (fields) |field| {
                if (std.mem.eql(u8, field.name, "content-length")) return error.InvalidHeaders;
            }

            const block = (if (kind == .trailers)
                hpack.encode_trailers(fields, self.response_encode)
            else if (status >= 200)
                hpack.encode_response(status, fields, self.response_encode)
            else
                error.InvalidStatus) catch return error.InvalidHeaders;
            const callbacks = self.profile_runtime.?.callbacks.?;
            self.send_headers(stream.id, block, kind != .initial, callbacks) catch |err| {
                return self.profile_write_failure(index, err);
            };
            if (kind != .trailers) self.requests[index].observation.status = status;
            self.response_started[index] = true;
            if (kind == .initial) return;
            self.finish_local(index, callbacks) catch |err| return self.profile_write_failure(index, err);
        }

        fn write_profile_data(stream: profile.Stream, bytes: []const u8) profile.WriteError!usize {
            const self = try profile_output_session(stream);
            const index = stream.index;
            if (!self.response_started[index]) return error.InvalidHeaders;
            if (bytes.len == 0) return 0;
            const callbacks = self.profile_runtime.?.callbacks.?;
            const credit = @min(self.connection.connection_send_window, self.connection.streams.send_windows[index]);
            const length = @min(bytes.len, self.data_frame_capacity(callbacks), @as(usize, @intCast(@max(credit, 0))));
            if (length == 0) return self.profile_write_failure(index, error.WouldBlock);
            self.send_data_frame(index, stream.id, bytes[0..length], 0, callbacks) catch |err| {
                return self.profile_write_failure(index, err);
            };
            return length;
        }

        fn reset_profile(stream: profile.Stream) profile.WriteError!void {
            const self = try profile_output_session(stream);
            self.send_reset(stream.id, .internal_error, self.profile_runtime.?.callbacks.?) catch |err| {
                return self.profile_write_failure(stream.index, err);
            };
        }

        fn profile_write_failure(self: *Self, index: u16, err: anyerror) profile.WriteError {
            const runtime = self.profile_runtime.?;
            switch (err) {
                error.WouldBlock => {
                    runtime.slots[index].waiting = true;
                    return error.WouldBlock;
                },
                error.ResponseHeadersTooLarge => return error.InvalidHeaders,
                else => {
                    runtime.transport_failed = true;
                    return error.StreamClosed;
                },
            }
        }

        fn request_bytes(self: *Self, index: u16) []u8 {
            const start = @as(usize, index) * self.request_header_stride;
            return self.request_storage[start .. start + self.request_header_stride];
        }

        fn body_bytes(self: *Self, index: u16) []u8 {
            const start = @as(usize, index) * self.body_stride;
            return self.body_storage[start .. start + self.body_stride];
        }

        fn response_header_bytes(self: *Self, index: u16) []u8 {
            const start = @as(usize, index) * self.response_header_stride;
            return self.response_header_storage[start .. start + self.response_header_stride];
        }

        fn response_body_bytes(self: *Self, index: u16) []u8 {
            const start = @as(usize, index) * self.body_stride;
            return self.response_body_storage[start .. start + self.body_stride];
        }
    };
}

fn write_setting(output: *[6]u8, identifier: u16, value: u32) void {
    std.mem.writeInt(u16, output[0..2], identifier, .big);
    std.mem.writeInt(u32, output[2..6], value, .big);
}

fn parse_status(status: []const u8) ?u16 {
    if (status.len < 3) return null;
    for (status[0..3]) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    if (status.len > 3 and status[3] != ' ') return null;
    const code = std.fmt.parseInt(u16, status[0..3], 10) catch return null;
    if (code < 200 or code > 599) return null;
    return code;
}

fn status_forbids_body(code: u16) bool {
    return code == 204 or code == 205 or code == 304;
}

fn parse_content_length(value: []const u8) !usize {
    if (value.len == 0) return error.InvalidContentLength;
    var result: usize = 0;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidContentLength;
        result = std.math.mul(usize, result, 10) catch
            return error.InvalidContentLength;
        result = std.math.add(usize, result, byte - '0') catch
            return error.InvalidContentLength;
    }
    return result;
}

fn response_fields(
    raw_headers: []const u8,
    body_length: u64,
    include_content_length: bool,
    fields: []hpack.Header,
    lowercase_names: []u8,
    content_length_buffer: []u8,
) !usize {
    var field_count: usize = 0;
    var name_length: usize = 0;
    var has_content_length = false;
    var lines = std.mem.splitSequence(u8, raw_headers, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (field_count == fields.len) return error.ResponseHeaderCapacityExceeded;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse
            return error.InvalidHeaders;
        if (colon == 0 or colon > lowercase_names.len - name_length) {
            return error.InvalidHeaders;
        }
        const name = lowercase_names[name_length .. name_length + colon];
        for (line[0..colon], name) |source, *destination| {
            destination.* = std.ascii.toLower(source);
        }
        name_length += colon;
        const forbidden = [_][]const u8{
            "connection",
            "keep-alive",
            "proxy-connection",
            "transfer-encoding",
            "upgrade",
            "te",
        };
        for (forbidden) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return error.InvalidHeaders;
        }
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.mem.eql(u8, name, "content-length")) {
            if (has_content_length or !include_content_length) return error.InvalidHeaders;
            if (value.len == 0) return error.InvalidHeaders;
            for (value) |byte| {
                if (!std.ascii.isDigit(byte)) return error.InvalidHeaders;
            }
            const declared_length = std.fmt.parseUnsigned(u64, value, 10) catch
                return error.InvalidHeaders;
            if (declared_length != body_length) return error.InvalidHeaders;
            has_content_length = true;
        }
        fields[field_count] = .{
            .name = name,
            .value = value,
        };
        field_count += 1;
    }

    if (!include_content_length or has_content_length) return field_count;
    if (field_count == fields.len) return error.ResponseHeaderCapacityExceeded;
    const value = try std.fmt.bufPrint(content_length_buffer, "{d}", .{body_length});
    fields[field_count] = .{ .name = "content-length", .value = value };
    return field_count + 1;
}

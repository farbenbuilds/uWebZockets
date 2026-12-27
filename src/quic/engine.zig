const std = @import("std");
const c = @import("c");
const pool = @import("../core/pool.zig");
const Router = @import("../router/radix.zig").Router;
const api = @import("lsquic_api.zig");
const stream = @import("stream.zig");
const metrics = @import("../observability/metrics.zig");
const metrics_enabled = @import("module_options").metrics;
const backend = @import("webtransport/backend.zig");
const runtime = @import("webtransport/runtime.zig");
const wt_binding = @import("webtransport/binding.zig");
const webtransport = @import("webtransport.zig");
const capsule_stream = @import("webtransport/capsule_stream.zig");
const pending = @import("webtransport/pending_datagrams.zig");
const child_runtime = @import("webtransport/child_runtime.zig");
const child_io = @import("webtransport/child_io.zig");
const stream_api = @import("webtransport/stream_api.zig");
const session_index = @import("webtransport/session_index.zig");
const early_debt = @import("webtransport/early_debt.zig");
const flow = @import("webtransport/session_flow.zig");
const session_control = @import("webtransport/session_control.zig");
const Response = @import("../http/response.zig").Response;
const HeaderSet = stream.HeaderSet;

const log = std.log.scoped(.quic);

/// Reports that the build includes the lsquic-backed QUIC engine.
pub const available = true;

const pending_per_connection = 4;
const pending_lifetime_us = std.time.us_per_s;

/// Startup-only binding and pending-storage failures.
pub const WebTransportBindError = runtime.PendingStorageError || session_index.InitError || early_debt.InitError || error{
    QuicEngineAlreadyStarted,
    WebTransportAlreadyBound,
    InvalidDatagramLimit,
    InvalidWebTransportFlowLimits,
    UnsupportedWebTransportFlow,
};

/// One fixed-size outbound UDP packet buffer owned by the engine packet pool.
pub const PacketSlot = struct {
    bytes: [api.max_udp_payload_size]u8,
};

/// Returns a bounded QUIC server engine type.
///
/// `capacity` bounds concurrent connections and request streams;
/// `response_capacity` reserves response body bytes per stream during `init`;
/// `route_param_extra_capacity` reserves capture slots per stream beyond the
/// inline `Request` arrays (zero keeps every capture inline);
/// `stream_capacities` fixes every per-stream HTTP/3 storage region and field
/// cap. The engine allocates its pools and byte slabs once in `init`, and
/// `deinit` releases them; nothing on the datagram path allocates.
pub fn quic_engine(
    comptime capacity: usize,
    comptime response_capacity: usize,
    comptime route_param_extra_capacity: usize,
    comptime stream_capacities: stream.Capacities,
) type {
    if (capacity == 0) @compileError("QUIC capacity must be greater than zero");
    if (capacity > std.math.maxInt(c_uint)) @compileError("QUIC capacity exceeds lsquic limits");
    if (response_capacity == 0) @compileError("HTTP/3 response capacity must be greater than zero");
    if (stream_capacities.request_header_size == 0) {
        @compileError("HTTP/3 request header capacity must be greater than zero");
    }
    // `es_max_header_list_size` is a u32; a larger field list cannot be carried.
    if (stream_capacities.request_header_size > std.math.maxInt(c_uint)) {
        @compileError("HTTP/3 request header capacity exceeds lsquic limits");
    }
    if (stream_capacities.request_body_size == 0) {
        @compileError("HTTP/3 request body capacity must be greater than zero");
    }
    if (stream_capacities.response_header_size == 0 or
        stream_capacities.response_header_size > std.math.maxInt(u16))
    {
        @compileError("HTTP/3 response header capacity must fit u16 offsets");
    }
    if (stream_capacities.response_header_count == 0) {
        @compileError("HTTP/3 response header count must be greater than zero");
    }
    if (stream_capacities.decoded_header_count == 0) {
        @compileError("HTTP/3 decoded header count must be greater than zero");
    }
    if (capacity > std.math.maxInt(usize) / 4) @compileError("QUIC packet capacity overflows usize");
    if (capacity > std.math.maxInt(usize) / 2) @compileError("HTTP/3 header slot count overflows usize");
    if (route_param_extra_capacity > std.math.maxInt(usize) / 2) {
        @compileError("HTTP/3 route parameter capacity overflows usize");
    }
    const route_param_pointer_count = route_param_extra_capacity * 2;
    if (route_param_pointer_count != 0 and
        capacity > std.math.maxInt(usize) / route_param_pointer_count)
    {
        @compileError("HTTP/3 route parameter storage size overflows usize");
    }
    const route_param_slot_count = capacity * route_param_pointer_count;
    const header_slot_count = capacity * 2;
    if (header_slot_count > std.math.maxInt(usize) / stream_capacities.request_header_size) {
        @compileError("HTTP/3 header storage size overflows usize");
    }
    if (capacity > std.math.maxInt(usize) / stream_capacities.request_body_size) {
        @compileError("HTTP/3 request storage size overflows usize");
    }
    if (stream_capacities.request_body_size >
        std.math.maxInt(usize) - stream_capacities.request_header_size)
    {
        @compileError("HTTP/3 receive capacity overflows usize");
    }
    const stream_receive_capacity =
        stream_capacities.request_header_size + stream_capacities.request_body_size;
    // `es_init_max_stream_data_bidi_remote` is a u32 as well.
    if (stream_receive_capacity > std.math.maxInt(c_uint)) {
        @compileError("HTTP/3 receive capacity exceeds lsquic limits");
    }
    if (capacity > std.math.maxInt(usize) / stream_receive_capacity) {
        @compileError("HTTP/3 connection flow-control capacity overflows usize");
    }
    if (capacity > std.math.maxInt(usize) / stream_capacities.response_header_size) {
        @compileError("HTTP/3 response header storage size overflows usize");
    }
    if (capacity > std.math.maxInt(usize) / response_capacity) {
        @compileError("HTTP/3 response storage size overflows usize");
    }
    if (stream_capacities.header_extra_capacity > std.math.maxInt(usize) / 2) {
        @compileError("HTTP/3 header extra capacity overflows usize");
    }
    const header_extra_pointer_count = stream_capacities.header_extra_capacity * 2;
    if (header_extra_pointer_count != 0 and
        capacity > std.math.maxInt(usize) / header_extra_pointer_count)
    {
        @compileError("HTTP/3 header extra storage size overflows usize");
    }
    const header_extra_slot_count = capacity * header_extra_pointer_count;

    const packet_slot_count = @max(@as(usize, 16), capacity * 4);
    const QuicStream = stream.stream_with(stream.lsquic_stream_io, stream_capacities);
    const StreamPool = pool.freelist_pool(QuicStream, capacity);
    const HeaderPool = pool.freelist_pool(HeaderSet, header_slot_count);
    const PacketPool = pool.freelist_pool(PacketSlot, packet_slot_count);
    const Connections = runtime.connection_table(capacity);

    return struct {
        const Self = @This();

        /// One sidecar per global stream slot, independent of connection count.
        const StreamContext = struct {
            http: *QuicStream,
            generation: u64 = 0,
            state: runtime.StreamState = .{},
            session_record: ?runtime.SessionRecord = null,
            capsules: capsule_stream.Decoder = .init(.{ .ignore_flow_control = true }),
            close_received: bool = false,
            session_close_code: ?u64 = null,
            pending_reset: ?u64 = null,
            child: ?child_runtime.State = null,
            child_actions: child_io.Actions = .{},
            child_retry_counted: bool = false,
            child_consumer: ?wt_binding.ChildConsumer = null,
            transmit: child_runtime.TransmitState = .{},
            receive_reclaimed: u64 = 0,
        };

        /// Exists only across the synchronous native constructor callback.
        const Construction = struct {
            context: *StreamContext,
            connection: runtime.ConnectionHandle,
            session_id: u64,
            direction: backend.Direction,
            consumed: bool = false,
        };

        /// A checked parent and its immutable endpoint consumer.
        const OutgoingParent = struct { connection: *runtime.Connection, context: *StreamContext, consumer: wt_binding.ChildConsumer };

        engine: ?*c.lsquic_engine = null,
        ssl_ctx: *c.SSL_CTX = undefined,
        router: *const Router = undefined,
        udp_fd: std.posix.socket_t = api.invalid_socket,
        local_address: api.Sockaddr = .{},
        settings: c.lsquic_engine_settings = std.mem.zeroes(c.lsquic_engine_settings),
        stream_interface: c.lsquic_stream_if = std.mem.zeroes(c.lsquic_stream_if),
        header_interface: c.lsquic_hset_if = std.mem.zeroes(c.lsquic_hset_if),
        packet_interface: c.lsquic_packout_mem_if = std.mem.zeroes(c.lsquic_packout_mem_if),
        engine_api: c.lsquic_engine_api = std.mem.zeroes(c.lsquic_engine_api),
        stream_pool: StreamPool,
        connections: Connections,
        stream_contexts: []StreamContext,
        binding: ?wt_binding.Binding = null,
        session_index: ?session_index.Index = null,
        early_debt_store: ?early_debt.Store = null,
        pending_datagrams: ?runtime.PendingDatagramStorage = null,
        header_pool: HeaderPool,
        packet_pool: PacketPool,
        header_storage: []u8,
        request_body_storage: []u8,
        response_header_storage: []u8,
        response_body_storage: []u8,
        /// Per-stream capture slots beyond the inline `Request` arrays;
        /// empty when `route_param_extra_capacity` is zero.
        route_param_storage: [][]const u8,
        /// Per-stream request-field slots beyond the inline `Request` arrays;
        /// empty when `stream_capacities.header_extra_capacity` is zero.
        header_extra_storage: [][]const u8,
        active_connections: usize = 0,
        pending_reset_count: usize = 0,
        pending_child_count: usize = 0,
        child_retry_count: usize = 0,
        /// Shared by all stream roles; exhaustion rejects admission without reuse.
        stream_generation: u64 = 0,
        construction: ?Construction = null,
        children_shutdown: bool = false,
        global_acquired: bool = false,
        /// Depth of active lsquic callbacks; cooldown must not re-enter them.
        callback_depth: usize = 0,
        /// Cooldown requested while an engine callback was active.
        cooldown_pending: bool = false,
        in_cooldown: bool = false,

        /// Allocates all stream, header, packet, and payload slabs.
        pub fn init() !Self {
            // lsxpack field lengths are u16. Keep the shared HTTP/1 limit free
            // to exceed this, but never allocate an HTTP/3 engine that cannot
            // represent its own request-header storage.
            if (stream_capacities.request_header_size > std.math.maxInt(u16)) {
                return error.InvalidHttp3Capacity;
            }
            var stream_pool = try StreamPool.init();
            errdefer stream_pool.deinit();
            var connections = try Connections.init();
            errdefer connections.deinit();
            const stream_contexts = try std.heap.page_allocator.alloc(StreamContext, capacity);
            errdefer std.heap.page_allocator.free(stream_contexts);
            var header_pool = try HeaderPool.init();
            errdefer header_pool.deinit();
            var packet_pool = try PacketPool.init();
            errdefer packet_pool.deinit();

            const header_storage = try std.heap.page_allocator.alloc(
                u8,
                header_slot_count * stream_capacities.request_header_size,
            );
            errdefer std.heap.page_allocator.free(header_storage);
            const request_body_storage = try std.heap.page_allocator.alloc(
                u8,
                capacity * stream_capacities.request_body_size,
            );
            errdefer std.heap.page_allocator.free(request_body_storage);
            const response_header_storage = try std.heap.page_allocator.alloc(
                u8,
                capacity * stream_capacities.response_header_size,
            );
            errdefer std.heap.page_allocator.free(response_header_storage);
            const response_body_storage = try std.heap.page_allocator.alloc(
                u8,
                capacity * response_capacity,
            );
            errdefer std.heap.page_allocator.free(response_body_storage);
            // A zero slot count allocates nothing; the allocator returns an
            // empty slice whose free is a no-op.
            const route_param_storage = try std.heap.page_allocator.alloc(
                []const u8,
                route_param_slot_count,
            );
            errdefer std.heap.page_allocator.free(route_param_storage);
            const header_extra_storage = try std.heap.page_allocator.alloc(
                []const u8,
                header_extra_slot_count,
            );
            errdefer std.heap.page_allocator.free(header_extra_storage);

            return .{
                .stream_pool = stream_pool,
                .connections = connections,
                .stream_contexts = stream_contexts,
                .header_pool = header_pool,
                .packet_pool = packet_pool,
                .header_storage = header_storage,
                .request_body_storage = request_body_storage,
                .response_header_storage = response_header_storage,
                .response_body_storage = response_body_storage,
                .route_param_storage = route_param_storage,
                .header_extra_storage = header_extra_storage,
            };
        }

        /// Applies the fixed engine policy over lsquic's defaults.
        ///
        /// Pin BBRv1 explicitly so changes to the fork default cannot switch controllers.
        pub fn apply_settings(settings: *c.lsquic_engine_settings) void {
            c.lsquic_engine_init_settings(settings, c.LSENG_HTTP_SERVER);
            settings.es_cc_algo = c.LSQUIC_CC_BBR;
            // BBR depends on pacing; pin it so a future default cannot weaken it.
            settings.es_pace_packets = 1;
            settings.es_max_streams_in = @intCast(capacity);
            settings.es_max_inchoate = @intCast(capacity);
            settings.es_max_header_list_size = @intCast(stream_capacities.request_header_size);
            settings.es_max_header_sets = 1;
            settings.es_qpack_dec_max_size = 0;
            settings.es_qpack_dec_max_blocked = 0;
            settings.es_init_max_streams_bidi = @intCast(capacity);
            settings.es_init_max_stream_data_bidi_remote = @intCast(stream_receive_capacity);
            settings.es_init_max_data = @intCast(@min(
                capacity * stream_receive_capacity,
                std.math.maxInt(c_uint),
            ));
            settings.es_max_udp_payload_size_rx = api.max_udp_payload_size;
            settings.es_base_plpmtu = 1200;
            settings.es_max_plpmtu = 1472;
            settings.es_max_batch_size = 16;
            // TLS rejects 0-RTT, so retaining replayable packets has no application value.
            settings.es_max_delayed_0rtt_packets = 0;
            settings.es_rw_once = 1;
            settings.es_proc_time_thresh = 10_000;
        }

        /// Binds application callbacks before native engine construction.
        pub fn bind_webtransport(self: *Self, binding: wt_binding.Binding) WebTransportBindError!void {
            if (self.engine != null) return error.QuicEngineAlreadyStarted;
            if (self.binding != null) return error.WebTransportAlreadyBound;
            _ = flow.Budget.init(binding.limits) catch return error.InvalidWebTransportFlowLimits;
            if (session_control.negotiated(binding.limits, binding.limits) and !backend.receive_available) return error.UnsupportedWebTransportFlow;
            if (binding.max_payload == 0 and binding.child_consumer == null and binding.child_selector == null) return error.InvalidDatagramLimit;
            if (comptime backend.available) {
                var index = try session_index.Index.init(std.heap.page_allocator, capacity);
                errdefer index.deinit(std.heap.page_allocator);
                const debt_entries: []early_debt.Entry = if (comptime backend.receive_available)
                    try std.heap.page_allocator.alloc(early_debt.Entry, capacity * pending_per_connection)
                else
                    &.{};
                errdefer std.heap.page_allocator.free(debt_entries);
                const debt_store: ?early_debt.Store = if (comptime backend.receive_available)
                    try early_debt.Store.init(debt_entries, pending_per_connection)
                else
                    null;
                self.pending_datagrams = if (binding.max_payload == 0)
                    try runtime.PendingDatagramStorage.init_terminal_only(std.heap.page_allocator, capacity * pending_per_connection)
                else
                    try runtime.PendingDatagramStorage.init(
                        std.heap.page_allocator,
                        capacity * pending_per_connection,
                        .{
                            .payload_stride = api.max_udp_payload_size,
                            .per_connection_limit = pending_per_connection,
                            .lifetime_us = pending_lifetime_us,
                        },
                    );
                self.session_index = index;
                self.early_debt_store = debt_store;
            }
            self.binding = binding;
        }

        const ChildAccess = enum { accepted, interest };

        fn session_context(self: *Self, connection: runtime.ConnectionHandle, handle: webtransport.SessionHandle) ?*StreamContext {
            if (handle.generation == 0 or !self.stream_pool.is_active(handle.index)) return null;
            const context = &self.stream_contexts[handle.index];
            if (context.generation != handle.generation or !context.state.lease.active or
                !std.meta.eql(context.state.lease.connection, connection) or context.state.session == null or
                !std.meta.eql(context.state.session.?, handle)) return null;
            const record = context.session_record orelse return null;
            if (!std.meta.eql(record.notice.connection, connection) or !std.meta.eql(record.notice.session, handle)) return null;
            return context;
        }

        fn find_session(self: *Self, connection: runtime.ConnectionHandle, id: u64) ?*StreamContext {
            const index = if (self.session_index) |*active| active else return null;
            const handle = index.find(.{ .connection = connection, .session_id = id }) orelse return null;
            return self.session_context(connection, handle);
        }

        fn outgoing_parent(self: *Self, handle: stream_api.SessionHandle) stream_api.CreateError!OutgoingParent {
            if (comptime !backend.available) return error.Unsupported;
            const binding = self.binding orelse return error.StaleHandle;
            if (handle.owner != @intFromPtr(binding.context)) return error.WrongApp;
            if (self.children_shutdown or self.cooldown_pending or self.in_cooldown) return error.ShuttingDown;
            const connection = self.connections.find(.{ .index = handle.connection_index, .generation = handle.connection_generation }) orelse return error.StaleHandle;
            const session = webtransport.SessionHandle{ .index = handle.index, .generation = handle.generation };
            const parent = self.session_context(connection.handle, session) orelse return error.StaleHandle;
            const record = parent.session_record.?;
            const phase = record.phase;
            if (phase == .accepting) return error.NotReady;
            if (phase != .established or !native_connection_live(connection.native)) return error.SessionClosed;
            const raw = parent.http.stream;
            if (c.lsquic_stream_get_ctx(raw) != @as(?*c.lsquic_stream_ctx, @ptrCast(parent)) or
                backend.admission_canceled(raw)) return error.SessionClosed;
            const route = record.notice.route;
            const consumer = if (binding.child_selector) |selector| selector.select(selector.context, route) else binding.child_consumer;
            return .{ .connection = connection, .context = parent, .consumer = consumer orelse return error.Unsupported };
        }

        /// Reserves Root ownership before native creation; admission remains deferred.
        pub fn create_webtransport_stream(self: *Self, session: stream_api.SessionHandle, direction: stream_api.Direction) stream_api.CreateError!stream_api.Handle {
            const parent = try self.outgoing_parent(session);
            const flow_direction: flow.Direction = if (direction == .uni) .uni else .bidi;
            if (parent.context.session_record.?.flow) |*control| {
                if (!control.send.can_open(flow_direction)) return error.WouldBlock;
            }
            if (self.construction != null) return error.NotReady;
            if (self.stream_generation == std.math.maxInt(u64)) return error.GenerationExhausted;
            const context = self.reserve_stream(parent.connection) orelse return error.CapacityExceeded;
            const index = self.stream_pool.index_of(context.http).?;
            context.child_consumer = parent.consumer;
            var transferred = false;
            defer if (!transferred) {
                std.debug.assert(self.connections.release(&context.state.lease));
                std.debug.assert(self.stream_pool.release(context.http));
            };
            try self.reserve_child_wake();
            const session_id = self.stream_contexts[session.index].session_record.?.notice.session_id;
            const kind: backend.Direction = if (direction == .uni) .uni else .bidi;
            self.construction = .{ .context = context, .connection = parent.connection.handle, .session_id = session_id, .direction = kind };
            defer self.construction = null;
            const result = backend.create_child(parent.connection.native, session_id, kind);
            transferred = self.construction.?.consumed;
            if (result != .ok) {
                // A future backend must not release a context it already published.
                if (transferred and self.stream_pool.is_active(index)) _ = c.lsquic_stream_close(context.http.stream);
                return switch (result) {
                    .blocked => error.WouldBlock,
                    .closed, .no_session => error.SessionClosed,
                    .out_of_memory => error.OutOfMemory,
                    .unsupported => error.Unsupported,
                    .invalid => error.ControlFailed,
                    // The enclosing branch excludes `.ok`, so only the error
                    // results above can be selected here.
                    .ok => unreachable,
                };
            }
            if (!transferred or !self.stream_pool.is_active(index) or context.generation == 0 or context.state.role != .child) return error.ControlFailed;
            if (parent.context.session_record.?.flow) |*control| {
                // The synchronous constructor publishes ownership without application re-entry.
                control.send.commit_open(flow_direction) catch {
                    self.cancel_child(context, .protocol_error, webtransport.h3_internal_error);
                    return error.ControlFailed;
                };
            }
            return .{ .owner = session.owner, .index = index, .generation = context.generation };
        }

        fn resolve_child(self: *Self, handle: stream_api.Handle, access: ChildAccess) stream_api.OperationError!*StreamContext {
            if (comptime !backend.available) return error.Unsupported;
            const binding = self.binding orelse return error.StaleHandle;
            if (handle.owner != @intFromPtr(binding.context)) return error.WrongApp;
            if (handle.generation == 0 or !self.stream_pool.is_active(handle.index)) return error.StaleHandle;
            const context = &self.stream_contexts[handle.index];
            if (context.generation != handle.generation) return error.StaleHandle;
            const state = if (context.child) |*active| active else {
                if (context.state.info) |info| if (info.association == .child and info.initiator == .local) return error.NotReady;
                return error.StaleHandle;
            };
            if (state.phase == .closed) return error.StaleHandle;
            if (state.phase == .waiting_parent and state.metadata.initiator == .local) return error.NotReady;
            if (state.phase == .opening and access == .accepted) return error.NotReady;
            if (!state.consumer_owned and state.phase != .opening) return error.StaleHandle;
            if (self.children_shutdown or self.cooldown_pending or self.in_cooldown) return error.ShuttingDown;
            if (!child_live(context, state)) return error.SessionClosed;
            return context;
        }

        fn reserve_child_wake(self: *Self) stream_api.OperationError!void {
            if (self.callback_depth != 0) return;
            const binding = self.binding orelse return error.StaleHandle;
            const wake = binding.wake orelse return error.WakeFailed;
            try wake(binding.context);
        }

        fn send_context(self: *Self, handle: stream_api.Handle) stream_api.OperationError!*StreamContext {
            const context = try self.resolve_child(handle, .accepted);
            const state = &context.child.?;
            if (!child_runtime.has_send(state.metadata) or state.phase != .active or context.child_actions.reset_code != null) return error.WriteClosed;
            if (!context.transmit.published) return error.NotReady;
            if (!child_io.observe_receive(context.http.stream, state)) return error.WriteClosed;
            if (state.ledger.stop_error != null) {
                context.transmit.writable_requested = false;
                sync_child_write(context);
                return error.WriteClosed;
            }
            return context;
        }

        /// Positive reader progress transfers ownership even after native failure.
        pub fn write_webtransport_stream(self: *Self, handle: stream_api.Handle, bytes: []const u8) stream_api.WriteError!usize {
            const context = try self.send_context(handle);
            if (context.transmit.finish_requested) return error.WriteClosed;
            if (bytes.len == 0) return 0;
            if (bytes.len > webtransport.max_quic_varint - context.child.?.metadata.send_prefix_size - context.transmit.accepted_bytes) return error.WriteTooLarge;
            const control = child_flow(context);
            const allowance = if (control) |active| active.send.allowance(bytes.len) else bytes.len;
            if (allowance == 0) {
                arm_partial_write(context, true);
                return error.WouldBlock;
            }
            try self.reserve_child_wake();
            const attempt = child_io.write(child_io.native_writer, context.http.stream, bytes[0..allowance]);
            if (attempt.result) |consumed| {
                context.transmit.accepted_bytes += consumed;
                if (control) |active| active.send.commit_data(consumed) catch {
                    self.cancel_child(context, .protocol_error, webtransport.h3_internal_error);
                    return consumed;
                };
                if (attempt.failed) {
                    self.cancel_child(context, .protocol_error, webtransport.h3_internal_error);
                    return consumed;
                }
                arm_partial_write(context, consumed != bytes.len);
                return consumed;
            } else |err| {
                if (attempt.failed) self.cancel_child(context, .protocol_error, webtransport.h3_internal_error);
                if (err == error.WouldBlock) arm_partial_write(context, true);
                if (err == error.WriteClosed) context.transmit.writable_requested = false;
                sync_child_write(context);
                return err;
            }
        }

        fn arm_partial_write(context: *StreamContext, partial: bool) void {
            const consumer = context.child_consumer orelse return;
            if (partial and consumer.writable != null) context.transmit.writable_requested = true;
            sync_child_write(context);
        }

        /// Interest recorded during admission activates only after publication.
        pub fn want_webtransport_stream_writable(self: *Self, handle: stream_api.Handle, enabled: bool) stream_api.OperationError!void {
            const context = try self.resolve_child(handle, .interest);
            const state = &context.child.?;
            if (!enabled) {
                context.transmit.writable_requested = false;
                sync_child_write(context);
                return;
            }
            const consumer = context.child_consumer orelse return error.NoWritableCallback;
            if (consumer.writable == null) return error.NoWritableCallback;
            if (!child_runtime.has_send(state.metadata) or (state.phase != .active and state.phase != .opening) or
                context.transmit.finish_requested or context.child_actions.reset_code != null) return error.WriteClosed;
            if (!child_io.observe_receive(context.http.stream, state) or state.ledger.stop_error != null) {
                context.transmit.writable_requested = false;
                sync_child_write(context);
                return error.WriteClosed;
            }
            try self.reserve_child_wake();
            context.transmit.writable_requested = true;
            sync_child_write(context);
        }

        /// Cancels both halves without running application callbacks inline.
        pub fn cancel_webtransport_stream(self: *Self, handle: stream_api.Handle, code: u32) stream_api.OperationError!void {
            const context = try self.resolve_child(handle, .accepted);
            const state = &context.child.?;
            const native_code = webtransport.application_error_to_http3(code);
            if (state.cancel_reason != null) {
                if (state.cancel_reason == .consumer_cancelled and state.cancel_code == native_code) return;
                return error.ConflictingIntent;
            }
            try self.reserve_child_wake();
            context.transmit.writable_requested = false;
            self.cancel_child(context, .consumer_cancelled, native_code);
        }

        /// Abandons receiving; native final-size observation and sending remain live.
        pub fn stop_webtransport_stream(self: *Self, handle: stream_api.Handle, code: u32) stream_api.OperationError!void {
            const context = try self.resolve_child(handle, .accepted);
            const state = &context.child.?;
            if (!context.transmit.published) return error.NotReady;
            if (!child_runtime.has_receive(state.metadata)) return error.Unsupported;
            const native_code = webtransport.application_error_to_http3(code);
            if (context.child_actions.stop_code) |first| {
                if (first == native_code) return;
                return error.ConflictingIntent;
            }
            if (state.phase != .active) return error.ControlFailed;
            try self.reserve_child_wake();
            const result = backend.stop_receiving(context.http.stream, native_code);
            switch (result) {
                .ok, .blocked => {},
                // Peer FIN/RESET can already own the terminal receive state.
                .closed => _ = c.lsquic_stream_shutdown(context.http.stream, 0),
                .unsupported => return error.Unsupported,
                .invalid => return error.ControlFailed,
            }
            context.child_actions.stop_code = native_code;
            context.child_actions.stop = result == .blocked;
            _ = c.lsquic_stream_wantread(context.http.stream, 0);
            self.sync_child_retry(context);
        }

        /// A retained reset intent ends only sending, including while native credit blocks.
        pub fn reset_webtransport_stream(self: *Self, handle: stream_api.Handle, code: u32) stream_api.OperationError!void {
            const resolved = try self.resolve_child(handle, .accepted);
            const native_code = webtransport.application_error_to_http3(code);
            if (resolved.child_actions.reset_code) |first| {
                if (first == native_code) return;
                return error.ConflictingIntent;
            }
            const context = try self.send_context(handle);
            if (context.transmit.finish_requested) return error.WriteClosed;
            try self.reserve_child_wake();
            const result = backend.reset_stream(context.http.stream, native_code);
            switch (result) {
                .ok, .blocked => {},
                .closed => return error.WriteClosed,
                .unsupported => return error.Unsupported,
                .invalid => return error.ControlFailed,
            }
            context.child_actions.reset_code = native_code;
            context.child_actions.reset = result == .blocked;
            context.transmit.writable_requested = false;
            self.sync_child_retry(context);
        }

        /// Native retains accepted bytes and FIN; success is not peer delivery.
        pub fn finish_webtransport_stream(self: *Self, handle: stream_api.Handle) stream_api.OperationError!void {
            const context = try self.send_context(handle);
            if (context.transmit.finish_requested) return;
            try self.reserve_child_wake();
            if (c.lsquic_stream_shutdown(context.http.stream, 1) != 0) return error.WriteClosed;
            context.transmit.finish_requested = true;
            context.transmit.writable_requested = false;
            sync_child_write(context);
        }

        /// Starts the engine and borrows its TLS context and router until `deinit`.
        pub fn start(
            self: *Self,
            ssl_ctx: *c.SSL_CTX,
            router: *const Router,
            udp_fd: std.posix.socket_t,
            local_address: std.Io.net.IpAddress,
        ) !void {
            if (self.engine != null) return error.QuicEngineAlreadyStarted;
            try api.acquire_global();
            self.global_acquired = true;
            errdefer {
                api.release_global();
                self.global_acquired = false;
            }

            self.ssl_ctx = ssl_ctx;
            self.router = router;
            self.udp_fd = udp_fd;
            self.local_address = api.Sockaddr.init(local_address);

            Self.apply_settings(&self.settings);
            if (self.binding != null and comptime backend.available) {
                const limits = self.binding.?.limits;
                std.debug.assert(backend.configure(&self.settings, .{
                    .initial_max_data = limits.data,
                    .initial_max_streams_bidi = limits.streams_bidi,
                    .initial_max_streams_uni = limits.streams_uni,
                }) == .ok);
                self.settings.es_init_max_stream_data_bidi_local = @intCast(stream_receive_capacity);
                // Three HTTP critical streams must leave credit for bounded children.
                self.settings.es_init_max_streams_uni = std.math.add(c_uint, @intCast(capacity), 3) catch
                    std.math.maxInt(c_uint);
            }

            var settings_error: [256]u8 = undefined;
            if (c.lsquic_engine_check_settings(
                &self.settings,
                c.LSENG_HTTP_SERVER,
                &settings_error,
                settings_error.len,
            ) != 0) return error.InvalidLsquicSettings;

            self.stream_interface = std.mem.zeroes(c.lsquic_stream_if);
            self.stream_interface.on_new_conn = on_new_connection;
            self.stream_interface.on_conn_closed = on_connection_closed;
            self.stream_interface.on_new_stream = on_new_stream;
            self.stream_interface.on_read = on_stream_read;
            self.stream_interface.on_write = on_stream_write;
            self.stream_interface.on_close = on_stream_close;
            self.stream_interface.on_hset_in = on_header_set_available;
            self.stream_interface.on_datagram = on_datagram;
            self.stream_interface.on_reset = on_stream_reset;
            _ = backend.install_callbacks(&self.stream_interface, .{
                .settings = on_peer_settings,
                .child = on_webtransport_stream,
                .receive = on_webtransport_receive,
            });

            self.header_interface = std.mem.zeroes(c.lsquic_hset_if);
            self.header_interface.hsi_create_header_set = create_header_set;
            self.header_interface.hsi_prepare_decode = prepare_header_decode;
            self.header_interface.hsi_process_header = process_header;
            self.header_interface.hsi_discard_header_set = discard_header_set;

            self.packet_interface = std.mem.zeroes(c.lsquic_packout_mem_if);
            self.packet_interface.pmi_allocate = allocate_packet;
            self.packet_interface.pmi_release = release_packet;
            self.packet_interface.pmi_return = release_packet;

            self.engine_api = std.mem.zeroes(c.lsquic_engine_api);
            self.engine_api.ea_settings = &self.settings;
            self.engine_api.ea_stream_if = &self.stream_interface;
            self.engine_api.ea_stream_if_ctx = self;
            self.engine_api.ea_packets_out = packets_out;
            self.engine_api.ea_packets_out_ctx = self;
            self.engine_api.ea_get_ssl_ctx = get_ssl_context;
            self.engine_api.ea_hsi_if = &self.header_interface;
            self.engine_api.ea_hsi_ctx = self;
            self.engine_api.ea_pmi = &self.packet_interface;
            self.engine_api.ea_pmi_ctx = self;

            self.engine = c.lsquic_engine_new(c.LSENG_HTTP_SERVER, &self.engine_api) orelse {
                return error.LsquicEngineCreationFailed;
            };
        }

        /// Destroys the engine and releases every setup-time slab.
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.callback_depth == 0);
            const native = self.engine;
            self.engine = null;
            if (native) |engine| {
                self.callback_depth += 1;
                c.lsquic_engine_destroy(engine);
                self.callback_depth -= 1;
            }
            self.udp_fd = api.invalid_socket;

            std.debug.assert(self.stream_pool.count_active() == 0);
            std.debug.assert(self.header_pool.count_active() == 0);
            std.debug.assert(self.packet_pool.count_active() == 0);
            std.debug.assert(self.active_connections == 0);
            std.debug.assert(self.pending_reset_count == 0);
            std.debug.assert(self.pending_child_count == 0);
            std.debug.assert(self.child_retry_count == 0);
            std.debug.assert(self.connections.pool.count_active() == 0);
            if (self.session_index) |*index| index.deinit(std.heap.page_allocator);
            self.session_index = null;
            if (self.early_debt_store) |*store| {
                std.debug.assert(store.active_count == 0);
                std.heap.page_allocator.free(store.entries);
            }
            self.early_debt_store = null;
            if (self.global_acquired) api.release_global();
            self.global_acquired = false;

            if (self.pending_datagrams) |*storage| storage.deinit(std.heap.page_allocator);
            self.pending_datagrams = null;
            std.heap.page_allocator.free(self.response_body_storage);
            std.heap.page_allocator.free(self.response_header_storage);
            std.heap.page_allocator.free(self.request_body_storage);
            std.heap.page_allocator.free(self.header_storage);
            std.heap.page_allocator.free(self.route_param_storage);
            std.heap.page_allocator.free(self.header_extra_storage);
            self.packet_pool.deinit();
            self.header_pool.deinit();
            std.heap.page_allocator.free(self.stream_contexts);
            self.connections.deinit();
            self.stream_pool.deinit();
        }

        /// Submits a datagram using the listener's bound local address.
        pub fn process_datagram(self: *Self, data: []const u8, peer: std.Io.net.IpAddress) void {
            self.process_datagram_native(data, peer, &self.local_address);
        }

        /// Submits a datagram with its actual packet-info destination.
        pub fn process_datagram_at(self: *Self, data: []const u8, peer: std.Io.net.IpAddress, local: std.Io.net.IpAddress) void {
            const address = api.Sockaddr.init(local);
            self.process_datagram_native(data, peer, &address);
        }

        fn process_datagram_native(self: *Self, data: []const u8, peer: std.Io.net.IpAddress, local: *const api.Sockaddr) void {
            const engine = self.engine orelse return;
            if (data.len == 0 or data.len > api.max_udp_payload_size) return;
            if (self.callback_depth != 0 or self.in_cooldown) return;

            self.callback_depth += 1;
            defer self.leave_callback();

            if (metrics_enabled) {
                if (self.worker_metrics()) |registry| {
                    metrics.add(registry, .bytes_received, data.len);
                }
            }
            const peer_address = api.Sockaddr.init(peer);
            const result = c.lsquic_engine_packet_in(
                engine,
                data.ptr,
                data.len,
                local.ptr(),
                peer_address.ptr(),
                self,
                0,
            );
            if (result < 0) {
                log.warn("packet_in failed for {d}-byte datagram; dropping", .{data.len});
                return;
            }
            self.process_ready(engine);
        }

        /// Flushes pending packets and advances ready lsquic connections.
        pub fn process(self: *Self) void {
            const engine = self.engine orelse return;
            if (self.callback_depth != 0 or self.in_cooldown) return;
            self.callback_depth += 1;
            defer self.leave_callback();
            self.process_ready(engine);
        }

        fn process_ready(self: *Self, engine: *c.lsquic_engine) void {
            self.expire_pending_datagrams();
            self.expire_pending_children();
            if (c.lsquic_engine_has_unsent_packets(engine) != 0) {
                c.lsquic_engine_send_unsent_packets(engine);
            }
            c.lsquic_engine_process_conns(engine);
            self.retry_pending_resets();
            self.retry_child_actions();
        }

        /// Begins graceful engine shutdown and advances affected connections.
        ///
        /// Safe to call from inside an H3 callback: the engine defers the
        /// cooldown until the active `lsquic_engine_process_conns` unwinds,
        /// because lsquic asserts on nested processing.
        pub fn cooldown(self: *Self) void {
            if (self.engine == null) return;
            if (self.callback_depth != 0) {
                self.cooldown_pending = true;
                return;
            }
            self.run_cooldown();
        }

        fn leave_callback(self: *Self) void {
            self.callback_depth -= 1;
            if (self.callback_depth == 0 and self.cooldown_pending) {
                self.cooldown_pending = false;
                self.run_cooldown();
            }
        }

        fn run_cooldown(self: *Self) void {
            const engine = self.engine orelse return;
            if (self.in_cooldown) return;
            self.in_cooldown = true;
            defer self.in_cooldown = false;
            self.children_shutdown = true;
            self.cancel_children(null, null, .shutdown);
            var sessions = self.stream_pool.active.iterator(.{});
            while (sessions.next()) |index| {
                const parent = &self.stream_contexts[index];
                const record = parent.session_record orelse continue;
                // Unpublished sessions retain queued datagrams until native teardown.
                if (!record.notice_published) continue;
                self.close_session(parent);
            }
            self.cancel_pending_datagrams();
            c.lsquic_engine_cooldown(engine);
            c.lsquic_engine_process_conns(engine);
            self.retry_pending_resets();
            self.retry_child_actions();
        }

        /// Returns a bounded delay until the next engine service call.
        ///
        /// lsquic's earliest-advance tick still pulls the timer back in when
        /// work is pending; the one-second ceiling only keeps an idle listener
        /// from waking twenty times per second.
        pub fn next_timeout_ms(self: *Self) u64 {
            const engine = self.engine orelse return 1000;
            var microseconds: c_int = 0;
            var delay: u64 = 1000;
            if (c.lsquic_engine_earliest_adv_tick(engine, &microseconds) != 0) {
                if (microseconds <= 0) return 1;
                delay = std.math.clamp(@divTrunc(@as(u64, @intCast(microseconds)) + 999, 1000), 1, 1000);
            }
            var deadline: ?u64 = if (self.pending_datagrams) |*active| active.store.next_deadline() else null;
            if (self.pending_child_count != 0) {
                var streams = self.stream_pool.active.iterator(.{});
                while (streams.next()) |index| {
                    const state = if (self.stream_contexts[index].child) |*active| active else continue;
                    if (!state.pending_reserved) continue;
                    deadline = @min(deadline orelse state.deadline_us, state.deadline_us);
                }
            }
            const earliest = deadline orelse return delay;
            const binding = self.binding orelse return delay;
            const remaining = earliest -| binding.clock(binding.context);
            const rounded = remaining / 1000 + @intFromBool(remaining % 1000 != 0);
            return @min(delay, std.math.clamp(rounded, 1, 1000));
        }

        fn expire_pending_datagrams(self: *Self) void {
            const storage = if (self.pending_datagrams) |*active| active else return;
            if (storage.store.pending_count == 0) return;
            const binding = self.binding orelse return;
            storage.store.expire(binding.clock(binding.context));
        }

        fn cancel_pending_datagrams(self: *Self) void {
            const storage = if (self.pending_datagrams) |*active| active else return;
            var connections = self.connections.pool.active.iterator(.{});
            while (connections.next()) |index| {
                const slot = &self.connections.pool.storage[index];
                slot.unknown_early_disabled = true;
                slot.unknown_receive_disabled = true;
                if (self.early_debt_store) |*debt| debt.clear_connection(slot.handle);
                storage.store.clear_connection(slot.handle);
            }
            std.debug.assert(storage.store.pending_count == 0);
            std.debug.assert(storage.store.terminal_count == 0);
        }

        fn retire_datagrams(self: *Self, connection: runtime.ConnectionHandle, id: u64) void {
            if (id & 3 != 0) return;
            const slot = self.connections.find(connection) orelse return;
            if (slot.native == null) return;
            const key = pending.SessionKey{ .connection = connection, .session_id = id };
            const has_debt = if (self.early_debt_store) |*debt| debt.find(key) != null else false;
            if (self.pending_datagrams) |*storage| {
                if ((!slot.unknown_early_disabled or storage.store.pending_count != 0 or has_debt) and storage.store.retire(key) == .exhausted) {
                    slot.unknown_early_disabled = true;
                    if (has_debt) slot.unknown_receive_disabled = true;
                }
            }
            if (self.early_debt_store) |*debt| _ = debt.forget(key);
            self.cancel_children(connection, id, self.retirement_reason(slot.native));
        }

        /// An unremembered failed debit must block admission before cancellation can re-enter.
        fn retire_receive_debt(self: *Self, slot: *runtime.Connection, id: u64) void {
            const key = pending.SessionKey{ .connection = slot.handle, .session_id = id };
            const storage = if (self.pending_datagrams) |*active| active else {
                slot.unknown_receive_disabled = true;
                self.retire_datagrams(slot.handle, id);
                return;
            };
            if (storage.store.retire(key) == .exhausted) slot.unknown_receive_disabled = true;
            self.retire_datagrams(slot.handle, id);
        }

        fn accounting_admission_allowed(self: *Self, slot: *runtime.Connection, id: u64) bool {
            const key = pending.SessionKey{ .connection = slot.handle, .session_id = id };
            if (self.pending_datagrams) |*storage| if (storage.store.is_retired(key)) return false;
            if (!slot.unknown_receive_disabled) return true;
            const debt = if (self.early_debt_store) |*active| active else return false;
            return debt.find(key) != null;
        }

        /// Native supplies exact-once receipt and typed-open deltas, including NULL contexts.
        fn account_receive(self: *Self, slot: *runtime.Connection, id: u64, delta: early_debt.Debt) bool {
            if (comptime !backend.receive_available) return true;
            if (slot.native == null) return false;
            // Known CONNECT ownership avoids scanning retired identities on body receipt.
            if (self.find_session(slot.handle, id)) |parent| {
                const record = &parent.session_record.?;
                if (record.flow) |*control| {
                    control.apply_receive(delta) catch {
                        self.reset_connect(parent, webtransport.wt_flow_control_error);
                        return false;
                    };
                    sync_connect_credits(parent);
                    return true;
                }
                record.receive_debt.add(delta) catch {
                    self.reset_connect(parent, webtransport.wt_flow_control_error);
                    return false;
                };
                return true;
            }
            const key = pending.SessionKey{ .connection = slot.handle, .session_id = id };
            if (self.pending_datagrams) |*storage| if (storage.store.is_retired(key)) return false;
            const store = if (self.early_debt_store) |*active| active else return false;
            if (slot.unknown_receive_disabled and store.find(key) == null) return false;
            store.add(key, delta) catch {
                self.retire_receive_debt(slot, id);
                return false;
            };
            return true;
        }

        fn reclaim_child_reads(self: *Self, context: *StreamContext) void {
            if (comptime !backend.receive_available) return;
            const state = if (context.child) |*active| active else return;
            const read = state.ledger.payload_read;
            if (read == context.receive_reclaimed) return;
            const slot = self.connections.find(state.metadata.connection) orelse return;
            if (!self.account_receive(slot, state.metadata.session_id, .{ .reclaimed = .{ .data = read - context.receive_reclaimed } })) return;
            context.receive_reclaimed = read;
        }

        fn reclaim_closed_child(self: *Self, raw: *c.lsquic_stream, context: ?*StreamContext) void {
            if (comptime !backend.receive_available) return;
            if (self.engine == null) return;
            const slot = stream_connection(raw) orelse return;
            if (!native_connection_live(slot.native)) return;
            var info: backend.StreamInfo = .{};
            if (backend.read_stream(raw, &info) != .ok or info.association != .child) return;
            if (info.initiator == .local and info.direction == .uni) return;
            var observation: backend.ReceiveObservation = .{};
            if (backend.read_observation(raw, info, &observation) != .ok) {
                self.fail_receive_accounting(slot, info.session_id);
                return;
            }
            if (!observation.published) return;
            const reclaimed = if (context) |active| active.receive_reclaimed else 0;
            if (observation.snapshot.final_size == null or observation.received_body < reclaimed) {
                self.fail_receive_accounting(slot, info.session_id);
                return;
            }
            var delta = early_debt.Debt{ .reclaimed = .{ .data = observation.received_body - reclaimed } };
            if (info.initiator == .peer) switch (info.direction) {
                .bidi => delta.reclaimed.streams_bidi = 1,
                .uni => delta.reclaimed.streams_uni = 1,
            };
            _ = self.account_receive(slot, info.session_id, delta);
        }

        /// Missing final accounting cannot leave a live session or later admission usable.
        fn fail_receive_accounting(self: *Self, slot: *runtime.Connection, id: u64) void {
            if (self.find_session(slot.handle, id)) |parent| {
                self.reset_connect(parent, webtransport.wt_flow_control_error);
                return;
            }
            self.retire_receive_debt(slot, id);
        }

        fn retire_stream_datagrams(self: *Self, context: *StreamContext) void {
            if (self.pending_datagrams == null) return;
            if (!context.state.lease.active) return;
            self.retire_datagrams(context.state.lease.connection, c.lsquic_stream_id(context.http.stream));
        }

        fn sync_child_retry(self: *Self, context: *StreamContext) void {
            sync_child_write(context);
            const pending_action = context.child_actions.stop or context.child_actions.reset;
            if (context.child_retry_counted == pending_action) return;
            context.child_retry_counted = pending_action;
            if (pending_action) {
                self.child_retry_count += 1;
                return;
            }
            std.debug.assert(self.child_retry_count != 0);
            self.child_retry_count -= 1;
        }

        fn sync_child_write(context: *StreamContext) void {
            const state = if (context.child) |*active| active else return;
            if (!child_runtime.has_send(state.metadata)) return;
            if ((state.phase != .active and state.phase != .opening) or state.ledger.stop_error != null or
                context.child_actions.reset_code != null) context.transmit.writable_requested = false;
            const user_interest = context.transmit.writable_requested and context.transmit.published and
                !context.transmit.finish_requested and state.consumer_owned and child_live(context, state) and
                child_has_send_credit(context);
            _ = c.lsquic_stream_wantwrite(context.http.stream, @intFromBool(context.child_actions.reset or user_interest));
        }

        fn child_flow(context: *StreamContext) ?*session_control.State {
            const state = if (context.child) |*active| active else return null;
            const key = state.key orelse return null;
            const self: *Self = @ptrCast(@alignCast(context.http.owner));
            const parent = self.session_context(key.connection, key.session) orelse return null;
            return if (parent.session_record.?.flow) |*control| control else null;
        }

        fn child_has_send_credit(context: *StreamContext) bool {
            const control = child_flow(context) orelse return true;
            return control.send.allowance(1) != 0;
        }

        fn notify_child_writable(self: *Self, context: *StreamContext) void {
            const state = if (context.child) |*active| active else return;
            if (!context.transmit.writable_requested or !context.transmit.published or
                context.transmit.finish_requested or context.child_actions.reset_code != null or state.phase != .active)
            {
                sync_child_write(context);
                return;
            }
            if (!child_live(context, state)) {
                self.handle_child_result(context, .not_live);
                return;
            }
            if (!child_has_send_credit(context)) {
                sync_child_write(context);
                return;
            }
            if (!child_io.observe_receive(context.http.stream, state) or state.ledger.stop_error != null) {
                context.transmit.writable_requested = false;
                sync_child_write(context);
                return;
            }
            const consumer = context.child_consumer orelse return;
            const callback = consumer.writable orelse return;
            context.transmit.writable_requested = false;
            sync_child_write(context);
            callback(consumer.context, state.key.?);
            if (!child_live(context, state)) self.handle_child_result(context, .not_live);
        }

        fn release_child_pending(self: *Self, context: *StreamContext) void {
            const state = if (context.child) |*active| active else return;
            if (!state.take_pending()) return;
            std.debug.assert(self.pending_child_count != 0);
            self.pending_child_count -= 1;
            const slot = self.connections.find(state.metadata.connection) orelse {
                log.err("child reservation lost its connection lease", .{});
                return;
            };
            std.debug.assert(slot.pending_child_count != 0);
            slot.pending_child_count -= 1;
        }

        fn cancel_child(self: *Self, context: *StreamContext, reason: child_runtime.CloseReason, code: u64) void {
            const state = if (context.child) |*active| active else return;
            if (state.phase == .closed) return;
            self.release_child_pending(context);
            const slot = self.connections.find(context.state.lease.connection);
            if (self.engine == null or slot == null or slot.?.native == null) {
                _ = state.begin_close(reason, code);
                context.child_actions = .{};
                self.sync_child_retry(context);
                return;
            }
            child_io.cancel(context.http.stream, state, &context.child_actions, reason, code);
            self.sync_child_retry(context);
        }

        fn cancel_children(self: *Self, connection: ?runtime.ConnectionHandle, id: ?u64, reason: child_runtime.CloseReason) void {
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const context = &self.stream_contexts[index];
                const state = if (context.child) |*active| active else continue;
                if (state.phase == .closed) continue;
                if (connection != null and !std.meta.eql(connection.?, state.metadata.connection)) continue;
                if (id != null and id.? != state.metadata.session_id) continue;
                self.cancel_child(context, reason, webtransport.wt_session_gone);
            }
        }

        fn expire_pending_children(self: *Self) void {
            if (self.pending_child_count == 0) return;
            const binding = self.binding orelse return;
            const now = binding.clock(binding.context);
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const context = &self.stream_contexts[index];
                const state = if (context.child) |*active| active else continue;
                if (!state.pending_reserved or state.deadline_us > now) continue;
                self.cancel_child(context, .expired, webtransport.wt_buffered_stream_rejected);
            }
        }

        fn retry_child_actions(self: *Self) void {
            if (self.child_retry_count == 0) return;
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const context = &self.stream_contexts[index];
                if (!context.child_retry_counted) continue;
                if (context.child == null) continue;
                child_io.retry(context.http.stream, &context.child_actions);
                self.sync_child_retry(context);
            }
        }

        fn child_live(context_ptr: *anyopaque, state: *const child_runtime.State) bool {
            const context: *StreamContext = @ptrCast(@alignCast(context_ptr));
            if (!context.state.lease.active or context.child == null or &context.child.? != state) return false;
            const self: *Self = @ptrCast(@alignCast(context.http.owner));
            if (self.children_shutdown or self.cooldown_pending or self.in_cooldown) return false;
            const key = state.key orelse return false;
            if (!std.meta.eql(key.connection, context.state.lease.connection)) return false;
            const slot = self.connections.find(key.connection) orelse return false;
            if (!native_connection_live(slot.native)) return false;
            const parent = self.session_context(key.connection, key.session) orelse return false;
            const record = parent.session_record.?;
            if (record.notice.session_id != key.session_id or record.notice.route != state.route) return false;
            const session_state = record.phase;
            if (session_state != .established and session_state != .draining) return false;
            if (backend.admission_canceled(parent.http.stream)) return false;
            if (c.lsquic_stream_id(context.http.stream) != key.stream_id) return false;
            return c.lsquic_stream_get_ctx(context.http.stream) == @as(?*c.lsquic_stream_ctx, @ptrCast(context));
        }

        fn handle_child_result(self: *Self, context: *StreamContext, result: child_io.Result) void {
            self.sync_child_retry(context);
            if (result != .not_live) return;
            const slot = self.connections.find(context.state.lease.connection);
            const reason = self.retirement_reason(if (slot) |active| active.native else null);
            self.cancel_child(context, reason, webtransport.wt_session_gone);
        }

        /// A dead transport wins; a live parent preserves pending shutdown intent.
        fn retirement_reason(self: *const Self, native: ?*c.lsquic_conn) child_runtime.CloseReason {
            if (!native_connection_live(native)) return .connection_closed;
            if (self.children_shutdown or self.cooldown_pending or self.in_cooldown) return .shutdown;
            return .session_closed;
        }

        fn associate_child(self: *Self, context: *StreamContext) void {
            if (!context.transmit.published) return;
            const state = if (context.child) |*active| active else return;
            if (state.phase != .waiting_parent) return;
            var received: backend.ReceiveSnapshot = .{};
            if (backend.read_receive(context.http.stream, &received) != .ok) {
                self.cancel_child(context, .protocol_error, webtransport.h3_message_error);
                return;
            }
            // A waiting child can reset after its initial registration.
            if (child_runtime.has_receive(state.metadata) and (received.read_cancelled or received.reset_visible)) {
                self.cancel_child(context, .peer_reset, received.reset_error orelse webtransport.wt_session_gone);
                return;
            }
            const binding = self.binding orelse return;
            if (binding.child_consumer == null and binding.child_selector == null) {
                self.cancel_child(context, .rejected, webtransport.application_error_to_http3(0));
                return;
            }
            const slot = self.connections.find(state.metadata.connection) orelse return;
            if (self.children_shutdown or self.cooldown_pending or self.in_cooldown) {
                self.cancel_child(context, .shutdown, webtransport.wt_session_gone);
                return;
            }
            if (self.pending_datagrams) |*storage| if (storage.store.is_retired(.{
                .connection = state.metadata.connection,
                .session_id = state.metadata.session_id,
            })) {
                self.cancel_child(context, .session_closed, webtransport.wt_session_gone);
                return;
            };
            if (self.find_session(slot.handle, state.metadata.session_id)) |parent_context| {
                const record = parent_context.session_record.?;
                const parent = record.notice.session;
                const phase = record.phase;
                if (phase == .established or phase == .draining) {
                    self.release_child_pending(context);
                    const route = record.notice.route;
                    context.child_consumer = context.child_consumer orelse if (binding.child_selector) |selector| selector.select(selector.context, route) else binding.child_consumer;
                    const consumer = context.child_consumer orelse {
                        self.cancel_child(context, .rejected, webtransport.application_error_to_http3(0));
                        return;
                    };
                    const info = state.begin_open(parent, route) catch return;
                    const result = child_io.open(context.http.stream, state, &context.child_actions, info, consumer, .{ .context = context, .live = child_live });
                    self.handle_child_result(context, result);
                    if (state.phase == .active) _ = c.lsquic_stream_wantread(context.http.stream, @intFromBool(child_runtime.has_receive(state.metadata)));
                    return;
                }
            } else if (slot.unknown_early_disabled) {
                self.cancel_child(context, .rejected, webtransport.wt_buffered_stream_rejected);
                return;
            }
            if (state.pending_reserved) return;
            if (slot.pending_child_count >= pending_per_connection) {
                self.cancel_child(context, .rejected, webtransport.wt_buffered_stream_rejected);
                return;
            }
            std.debug.assert(state.reserve_pending());
            slot.pending_child_count += 1;
            self.pending_child_count += 1;
            _ = c.lsquic_stream_wantread(context.http.stream, 0);
        }

        fn register_child(self: *Self, context: *StreamContext) void {
            if (context.child != null) return;
            const info = context.state.info orelse return;
            if (!context.transmit.published) return;
            const binding = self.binding orelse return;
            context.child = child_runtime.State.init(.{
                .connection = context.state.lease.connection,
                .session_id = info.session_id,
                .stream_id = c.lsquic_stream_id(context.http.stream),
                .receive_prefix_size = info.receive_prefix_size,
                .send_prefix_size = info.send_prefix_size,
                .initiator = if (info.initiator == .local) .local else .peer,
                .direction = if (info.direction == .uni) .uni else .bidi,
                .location = .{ .index = self.stream_pool.index_of(context.http).?, .generation = context.generation },
            }, binding.clock(binding.context) +| pending_lifetime_us) catch {
                _ = c.lsquic_stream_close(context.http.stream);
                return;
            };
            self.associate_child(context);
        }

        fn read_child(self: *Self, context: *StreamContext) void {
            self.register_child(context);
            const state = if (context.child) |*active| active else return;
            if (state.phase == .waiting_parent) self.associate_child(context);
            if (!context.transmit.published) return;
            if (state.phase != .active and state.phase != .closing) return;
            const consumer = context.child_consumer orelse return;
            const result = child_io.read(context.http.stream, state, &context.child_actions, consumer, .{ .context = context, .live = child_live });
            self.reclaim_child_reads(context);
            self.handle_child_result(context, result);
        }

        fn resume_session_children(self: *Self, connection: runtime.ConnectionHandle, id: u64) void {
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const context = &self.stream_contexts[index];
                const state = if (context.child) |*active| active else continue;
                if (!std.meta.eql(state.metadata.connection, connection) or state.metadata.session_id != id) continue;
                if (state.phase != .waiting_parent) continue;
                self.associate_child(context);
                if (state.phase != .active) continue;
                _ = c.lsquic_stream_wantread(context.http.stream, @intFromBool(child_runtime.has_receive(state.metadata)));
                self.read_child(context);
            }
        }

        fn acquire_header_set(
            self: *Self,
            is_trailer: bool,
            header_extra_names: [][]const u8,
            header_extra_values: [][]const u8,
        ) ?*HeaderSet {
            const header_set = self.header_pool.acquire() orelse return null;
            const index = self.header_pool.index_of(header_set) orelse unreachable;
            const storage_start = index * stream_capacities.request_header_size;
            const storage = self.header_storage[storage_start .. storage_start + stream_capacities.request_header_size];
            if (is_trailer) {
                header_set.reset_trailer(
                    self,
                    release_header_set,
                    storage,
                    header_extra_names,
                    header_extra_values,
                    stream_capacities,
                );
            } else {
                header_set.reset(
                    self,
                    release_header_set,
                    storage,
                    header_extra_names,
                    header_extra_values,
                    stream_capacities,
                );
            }
            return header_set;
        }

        fn release_header_set(context: *anyopaque, header_set: *HeaderSet) void {
            const self: *Self = @ptrCast(@alignCast(context));
            std.debug.assert(self.header_pool.release(header_set));
        }

        fn reserve_stream(self: *Self, connection: *runtime.Connection) ?*StreamContext {
            if (self.stream_generation == std.math.maxInt(u64)) return null;
            const quic_stream = self.stream_pool.acquire() orelse return null;
            const index = self.stream_pool.index_of(quic_stream) orelse unreachable;
            const context = &self.stream_contexts[index];
            context.* = .{ .http = quic_stream };
            if (!self.connections.retain(connection.handle, &context.state.lease)) {
                std.debug.assert(self.stream_pool.release(quic_stream));
                return null;
            }
            return context;
        }

        fn acquire_stream(self: *Self, lsquic_stream: *c.lsquic_stream, connection: *runtime.Connection) ?*StreamContext {
            if (self.stream_generation == std.math.maxInt(u64)) return null;
            const context = if (self.construction) |*construction| reserved: {
                var info: backend.StreamInfo = .{};
                if (construction.consumed or !std.meta.eql(construction.connection, connection.handle) or
                    backend.read_stream(lsquic_stream, &info) != .ok or info.association != .child or
                    info.initiator != .local or info.session_id != construction.session_id or
                    info.direction != construction.direction) return null;
                construction.consumed = true;
                break :reserved construction.context;
            } else self.reserve_stream(connection) orelse return null;
            const quic_stream = context.http;
            const index = self.stream_pool.index_of(quic_stream).?;
            self.stream_generation += 1;
            context.generation = self.stream_generation;
            const body_start = index * stream_capacities.request_body_size;
            const response_header_start = index * stream_capacities.response_header_size;
            const response_body_start = index * response_capacity;
            const route_param_start = index * route_param_pointer_count;
            const header_extra_start = index * header_extra_pointer_count;
            const route_param_names: [][]const u8 = if (route_param_extra_capacity == 0)
                &.{}
            else
                self.route_param_storage[route_param_start .. route_param_start + route_param_extra_capacity];
            const route_param_values: [][]const u8 = if (route_param_extra_capacity == 0)
                &.{}
            else
                self.route_param_storage[route_param_start + route_param_extra_capacity .. route_param_start + route_param_pointer_count];
            const header_extra_names: [][]const u8 = if (stream_capacities.header_extra_capacity == 0)
                &.{}
            else
                self.header_extra_storage[header_extra_start .. header_extra_start + stream_capacities.header_extra_capacity];
            const header_extra_values: [][]const u8 = if (stream_capacities.header_extra_capacity == 0)
                &.{}
            else
                self.header_extra_storage[header_extra_start + stream_capacities.header_extra_capacity .. header_extra_start + header_extra_pointer_count];
            quic_stream.reset(
                self,
                release_stream,
                lsquic_stream,
                self.router,
                self.request_body_storage[body_start .. body_start + stream_capacities.request_body_size],
                self.response_body_storage[response_body_start .. response_body_start + response_capacity],
                self.response_header_storage[response_header_start .. response_header_start + stream_capacities.response_header_size],
                route_param_names,
                route_param_values,
                header_extra_names,
                header_extra_values,
            );
            if (self.router.observer) |observer| {
                if (observer.access_log != null) {
                    if (connection.native) |native| {
                        quic_stream.peer_address = api.peer_address(native);
                    }
                }
            }
            var info: backend.StreamInfo = .{};
            switch (backend.read_stream(lsquic_stream, &info)) {
                .ok => std.debug.assert(context.state.classify(info)),
                .unsupported => context.state.role = .http,
                .pending => {},
                .invalid => {
                    quic_stream.on_close();
                    return null;
                },
            }
            return context;
        }

        fn release_stream(context: *anyopaque, quic_stream: *QuicStream) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const index = self.stream_pool.index_of(quic_stream) orelse unreachable;
            self.retire_stream_datagrams(&self.stream_contexts[index]);
            self.close_session(&self.stream_contexts[index]);
            std.debug.assert(self.connections.release(&self.stream_contexts[index].state.lease));
            std.debug.assert(self.stream_pool.release(quic_stream));
        }

        fn on_new_connection(context: ?*anyopaque, connection: ?*c.lsquic_conn) callconv(.c) ?*c.lsquic_conn_ctx {
            const self: *Self = @ptrCast(@alignCast(context orelse return null));
            const conn = connection orelse return null;
            const slot = self.connections.acquire(self, conn) orelse {
                c.lsquic_conn_abort(conn);
                return null;
            };
            self.active_connections += 1;
            if (metrics_enabled) {
                if (self.worker_metrics()) |registry| metrics.add(registry, .quic_connections, 1);
            }
            self.cache_peer(slot);
            return @ptrCast(slot);
        }

        fn on_connection_closed(connection: ?*c.lsquic_conn) callconv(.c) void {
            const conn = connection orelse return;
            const context = c.lsquic_conn_get_ctx(conn) orelse return;
            const slot: *runtime.Connection = @ptrCast(@alignCast(context));
            const self: *Self = @ptrCast(@alignCast(slot.owner));
            if (self.connection_slot(conn) != slot) return;
            const handle = slot.handle;
            c.lsquic_conn_set_ctx(conn, null);
            if (self.early_debt_store) |*debt| debt.clear_connection(handle);
            if (self.pending_datagrams) |*storage| storage.store.clear_connection(handle);
            if (self.binding) |binding| binding.clear(binding.context, handle, .connection);
            std.debug.assert(self.connections.close(handle));
            self.cancel_children(handle, null, .connection_closed);
            std.debug.assert(self.active_connections > 0);
            self.active_connections -= 1;
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const parent = &self.stream_contexts[index];
                const record = parent.session_record orelse continue;
                if (std.meta.eql(record.notice.connection, handle)) self.close_session(parent);
            }
        }

        fn connection_slot(self: *Self, connection: *c.lsquic_conn) ?*runtime.Connection {
            const raw = c.lsquic_conn_get_ctx(connection) orelse return null;
            const slot: *runtime.Connection = @ptrCast(@alignCast(raw));
            const index = self.connections.pool.index_of(slot) orelse return null;
            if (!self.connections.pool.is_active(index)) return null;
            if (slot.owner != @as(*anyopaque, @ptrCast(self)) or slot.native != connection) return null;
            return slot;
        }

        fn cache_peer(self: *Self, slot: *runtime.Connection) void {
            if (slot.peer != null) return;
            const native = slot.native orelse return;
            var peer: backend.Peer = .{};
            if (backend.read_peer(native, &peer) == .ok) {
                std.debug.assert(self.connections.cache_peer(slot.handle, peer));
            }
        }

        fn on_peer_settings(connection: ?*c.lsquic_conn) callconv(.c) void {
            const native = connection orelse return;
            const raw = c.lsquic_conn_get_ctx(native) orelse return;
            const slot: *runtime.Connection = @ptrCast(@alignCast(raw));
            const self: *Self = @ptrCast(@alignCast(slot.owner));
            if (self.connection_slot(native) != slot) return;
            self.cache_peer(slot);
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const context = &self.stream_contexts[index];
                if (!context.state.pending_settings) continue;
                if (!std.meta.eql(context.state.lease.connection, slot.handle)) continue;
                context.state.pending_settings = false;
                self.admit_connect(context);
            }
        }

        fn on_datagram(connection: ?*c.lsquic_conn, data: ?*const anyopaque, size: usize) callconv(.c) void {
            const native = connection orelse return;
            const raw_context = c.lsquic_conn_get_ctx(native) orelse return;
            const slot: *runtime.Connection = @ptrCast(@alignCast(raw_context));
            const self: *Self = @ptrCast(@alignCast(slot.owner));
            if (self.connection_slot(native) != slot or size > api.max_udp_payload_size) return;
            if (self.binding == null) return;
            const bytes: [*]const u8 = @ptrCast(data orelse return);
            const datagram = webtransport.decode_datagram(bytes[0..size]) catch return;
            if (slot.peer) |peer| if (!backend.peer_requirements_met(peer, .server)) return;
            if (self.find_session(slot.handle, datagram.session_id)) |parent| {
                const state = parent.session_record.?.phase;
                if (state == .established or state == .draining) {
                    _ = self.dispatch_associated_datagram(slot, datagram.session_id, datagram.payload);
                    return;
                }
                if (state != .accepting) return;
                self.enqueue_pending_datagram(slot, datagram, true);
                return;
            }
            self.enqueue_pending_datagram(slot, datagram, false);
        }

        fn enqueue_pending_datagram(self: *Self, slot: *runtime.Connection, datagram: webtransport.Datagram, accepting: bool) void {
            if (self.cooldown_pending or self.in_cooldown) return;
            if (slot.unknown_early_disabled and !accepting) return;
            const binding = self.binding orelse return;
            if (datagram.payload.len > @min(binding.max_payload, api.max_udp_payload_size)) return;
            const storage = if (self.pending_datagrams) |*active| active else return;
            // Early unreliable traffic drops when any fixed admission bound rejects it.
            storage.store.enqueue(.{
                .connection = slot.handle,
                .session_id = datagram.session_id,
            }, datagram.payload, binding.clock(binding.context)) catch return;
        }

        fn dispatch_associated_datagram(self: *Self, slot: *runtime.Connection, session_id: u64, payload: []const u8) bool {
            if (slot.native == null or self.cooldown_pending or self.in_cooldown) return false;
            const binding = self.binding orelse return false;
            const context = self.find_session(slot.handle, session_id) orelse return false;
            if (backend.admission_canceled(context.http.stream)) {
                self.close_session(context);
                return false;
            }
            const route = context.session_record.?.notice.route;
            if (slot.receive_ordinal == std.math.maxInt(u64)) return false;
            const ordinal = slot.receive_ordinal;
            slot.receive_ordinal += 1;
            _ = binding.deliver(binding.context, slot.handle, route, session_id, ordinal, payload);
            return true;
        }

        fn drain_pending_datagrams(self: *Self, connection: runtime.ConnectionHandle, session_id: u64) void {
            const storage = if (self.pending_datagrams) |*active| active else return;
            const binding = self.binding orelse return;
            const key = pending.SessionKey{ .connection = connection, .session_id = session_id };
            var payload: [api.max_udp_payload_size]u8 = undefined;
            while (true) {
                if (self.cooldown_pending or self.in_cooldown) return;
                const slot = self.connections.find(connection) orelse return;
                if (slot.native == null) return;
                const parent = self.find_session(connection, session_id) orelse return;
                const state = parent.session_record.?.phase;
                if (state != .established and state != .draining) return;
                // Every stored payload fits this fixed physical stride.
                const taken = storage.store.take_into(key, binding.clock(binding.context), &payload) catch unreachable;
                const datagram = taken orelse return;
                if (!self.dispatch_associated_datagram(slot, session_id, payload[0..datagram.payload_length])) return;
            }
        }

        fn on_new_stream(context: ?*anyopaque, lsquic_stream: ?*c.lsquic_stream) callconv(.c) ?*c.lsquic_stream_ctx {
            const self: *Self = @ptrCast(@alignCast(context orelse return null));
            const raw_stream = lsquic_stream orelse return null;
            const native_connection = c.lsquic_stream_conn(raw_stream) orelse return null;
            const connection = self.connection_slot(native_connection) orelse {
                _ = c.lsquic_stream_close(raw_stream);
                return null;
            };
            const stream_context = self.acquire_stream(raw_stream, connection) orelse {
                var info: backend.StreamInfo = .{};
                const result = backend.read_stream(raw_stream, &info);
                if (result == .ok and reject_unowned_child(raw_stream, info)) return null;
                if (backend.available and self.binding != null and result == .pending and
                    (c.lsquic_stream_id(raw_stream) & 3 == 2 or backend.receive_available))
                {
                    // Keep BIDI classification alive so a full Root pool cannot erase its SID.
                    _ = c.lsquic_stream_wantread(raw_stream, @intFromBool(c.lsquic_stream_id(raw_stream) & 3 != 2));
                    return null;
                }
                self.retire_datagrams(connection.handle, c.lsquic_stream_id(raw_stream));
                _ = c.lsquic_stream_close(raw_stream);
                return null;
            };
            // Native readability drives buffered HEADERS and child prefixes.
            const local_child = if (stream_context.state.info) |info| info.association == .child and info.initiator == .local else false;
            _ = c.lsquic_stream_wantread(raw_stream, @intFromBool(!local_child));
            return @ptrCast(stream_context);
        }

        fn reject_unowned_child(raw: *c.lsquic_stream, info: backend.StreamInfo) bool {
            if (info.association != .child or info.initiator != .peer) return false;
            switch (backend.stop_receiving(raw, webtransport.wt_buffered_stream_rejected)) {
                .ok => {},
                // A consumed prefix plus FIN still leaves the app read half open.
                .closed => _ = c.lsquic_stream_shutdown(raw, 0),
                .blocked, .invalid, .unsupported => |status| {
                    log.warn("unowned child receive cancellation failed: {s}", .{@tagName(status)});
                    _ = c.lsquic_stream_close(raw);
                },
            }
            if (info.direction == .bidi) _ = backend.reset_stream(raw, webtransport.wt_buffered_stream_rejected);
            return true;
        }

        fn native_connection_live(connection: ?*c.lsquic_conn) bool {
            const native = connection orelse return false;
            return switch (c.lsquic_conn_status(native, null, 0)) {
                c.LSCONN_ST_CONNECTED,
                c.LSCONN_ST_HSK_IN_PROGRESS,
                c.LSCONN_ST_GOING_AWAY,
                c.LSCONN_ST_PEER_GOING_AWAY,
                => true,
                else => false,
            };
        }

        /// Resolves callbacks without a stream sidecar and rejects stale connection owners.
        fn stream_connection(raw: *c.lsquic_stream) ?*runtime.Connection {
            const native = c.lsquic_stream_conn(raw) orelse return null;
            const owner = c.lsquic_conn_get_ctx(native) orelse return null;
            const slot: *runtime.Connection = @ptrCast(@alignCast(owner));
            const self: *Self = @ptrCast(@alignCast(slot.owner));
            if (self.connection_slot(native) != slot) return null;
            return slot;
        }

        fn probe_unowned_child(raw: *c.lsquic_stream, slot: *runtime.Connection) void {
            if (comptime !backend.receive_available) return;
            const size = c.lsquic_stream_readf(raw, probe_read, null);
            if (size < 0 and std.c.errno(size) != .AGAIN) {
                var received: backend.ReceiveSnapshot = .{};
                // Header delivery can close this HTTP stream inside native readability.
                if (backend.read_receive(raw, &received) == .ok and received.read_cancelled) return;
                slot.unknown_early_disabled = true;
                slot.unknown_receive_disabled = true;
                _ = c.lsquic_stream_close(raw);
                return;
            }
            var info: backend.StreamInfo = .{};
            if (backend.read_stream(raw, &info) == .ok) _ = reject_unowned_child(raw, info);
        }

        fn on_stream_read(native: ?*c.lsquic_stream, context: ?*c.lsquic_stream_ctx) callconv(.c) void {
            const raw = native orelse return;
            if (context == null) {
                const slot = stream_connection(raw) orelse return;
                probe_unowned_child(raw, slot);
                return;
            }
            const active: *StreamContext = @ptrCast(@alignCast(context orelse return));
            const self: *Self = @ptrCast(@alignCast(active.http.owner));
            if (active.pending_reset != null) return;
            if (active.state.role == .unresolved and !resolve_unresolved(raw, active)) return;
            if (active.state.pending_settings) return;
            if (active.state.role == .child) {
                self.read_child(active);
                return;
            }
            if (active.state.role == .connect) {
                self.read_connect(active);
                return;
            }
            if (active.state.role != .http) {
                _ = c.lsquic_stream_close(raw);
                return;
            }
            active.http.on_read();
        }

        fn on_stream_write(native: ?*c.lsquic_stream, context: ?*c.lsquic_stream_ctx) callconv(.c) void {
            const active: *StreamContext = @ptrCast(@alignCast(context orelse return));
            if (active.state.role == .child) {
                const self: *Self = @ptrCast(@alignCast(active.http.owner));
                self.register_child(active);
                if (active.child != null) child_io.retry(active.http.stream, &active.child_actions);
                self.sync_child_retry(active);
                self.notify_child_writable(active);
                return;
            }
            if (active.pending_reset != null) {
                const self: *Self = @ptrCast(@alignCast(active.http.owner));
                self.retry_reset(active);
                return;
            }
            if (active.state.role == .connect) {
                const self: *Self = @ptrCast(@alignCast(active.http.owner));
                self.write_connect(active);
                return;
            }
            if (active.state.role != .http) {
                _ = c.lsquic_stream_close(native);
                return;
            }
            active.http.on_write();
        }

        fn on_stream_close(native: ?*c.lsquic_stream, context: ?*c.lsquic_stream_ctx) callconv(.c) void {
            if (context == null) {
                const raw = native orelse return;
                const slot = stream_connection(raw) orelse return;
                const self: *Self = @ptrCast(@alignCast(slot.owner));
                self.reclaim_closed_child(raw, null);
                return;
            }
            const active: *StreamContext = @ptrCast(@alignCast(context orelse return));
            active.state.pending_settings = false;
            const self: *Self = @ptrCast(@alignCast(active.http.owner));
            self.reclaim_closed_child(native orelse active.http.stream, active);
            self.release_child_pending(active);
            if (active.child) |*state| {
                const slot = self.connections.find(active.state.lease.connection);
                if (self.engine == null or slot == null or !native_connection_live(slot.?.native)) {
                    _ = state.begin_close(.connection_closed, null);
                }
                child_io.close(native orelse active.http.stream, state, active.child_consumer);
            }
            active.child_actions = .{};
            self.sync_child_retry(active);
            self.retire_stream_datagrams(active);
            self.clear_pending_reset(active);
            active.http.on_close();
        }

        fn on_stream_reset(native: ?*c.lsquic_stream, context: ?*c.lsquic_stream_ctx, _: c_int) callconv(.c) void {
            const active: *StreamContext = @ptrCast(@alignCast(context orelse return));
            const self: *Self = @ptrCast(@alignCast(active.http.owner));
            self.retire_stream_datagrams(active);
            if (active.state.role == .unresolved) {
                var info: backend.StreamInfo = .{};
                if (backend.read_stream(active.http.stream, &info) == .ok) _ = active.state.classify(info);
            }
            if (active.state.role == .child) {
                self.read_child(active);
                return;
            }
            if (active.state.pending_settings) {
                active.state.pending_settings = false;
                active.http.abort_connect();
                return;
            }
            if (active.pending_reset != null) {
                self.retry_reset(active);
                return;
            }
            if (active.state.role != .connect) return;
            self.close_session(active);
            _ = c.lsquic_stream_close(native);
        }

        fn on_webtransport_receive(native: ?*c.lsquic_stream, _: ?*c.lsquic_stream_ctx, delta: u64) callconv(.c) void {
            const raw = native orelse return;
            const slot = stream_connection(raw) orelse return;
            const self: *Self = @ptrCast(@alignCast(slot.owner));
            var info: backend.StreamInfo = .{};
            if (backend.read_stream(raw, &info) != .ok or info.association != .child) {
                _ = c.lsquic_stream_close(raw);
                return;
            }
            if (!self.account_receive(slot, info.session_id, .{ .used = .{ .data = delta } })) {
                if (!reject_unowned_child(raw, info)) _ = c.lsquic_stream_close(raw);
            }
        }

        fn on_webtransport_stream(native: ?*c.lsquic_stream, context: ?*c.lsquic_stream_ctx) callconv(.c) void {
            const raw = native orelse return;
            const slot = stream_connection(raw) orelse return;
            const self: *Self = @ptrCast(@alignCast(slot.owner));
            var info: backend.StreamInfo = .{};
            if (backend.read_stream(raw, &info) != .ok or info.association != .child) {
                _ = c.lsquic_stream_close(raw);
                return;
            }
            var delta = early_debt.Debt{};
            if (info.initiator == .peer) switch (info.direction) {
                .bidi => delta.used.streams_bidi = 1,
                .uni => delta.used.streams_uni = 1,
            };
            if (!self.account_receive(slot, info.session_id, delta)) {
                _ = reject_unowned_child(raw, info);
                return;
            }
            if (context == null) {
                if (!reject_unowned_child(raw, info)) {
                    _ = c.lsquic_stream_close(raw);
                }
                return;
            }
            const active: *StreamContext = @ptrCast(@alignCast(context orelse return));
            if (!active.state.classify(info)) {
                _ = c.lsquic_stream_close(raw);
                return;
            }
            active.transmit.published = true;
            self.read_child(active);
            sync_child_write(active);
        }

        fn probe_read(_: ?*anyopaque, _: [*c]const u8, _: usize, _: c_int) callconv(.c) usize {
            return 0;
        }

        fn resolve_unresolved(raw: *c.lsquic_stream, context: *StreamContext) bool {
            var info: backend.StreamInfo = .{};
            if (backend.read_stream(raw, &info) == .ok) return context.state.classify(info);
            if (attach_native_headers(raw, context)) return true;
            // Native prefix/header parsing may advance; no application bytes do.
            std.c._errno().* = 0;
            const size = c.lsquic_stream_readf(raw, probe_read, null);
            const read_error = if (size < 0) std.c.errno(size) else .SUCCESS;
            if (backend.read_stream(raw, &info) == .ok) return context.state.classify(info);
            if (context.state.role != .unresolved or attach_native_headers(raw, context)) return true;
            if (size == 0 or (size < 0 and read_error != .SUCCESS and read_error != .AGAIN and read_error != .INTR)) {
                _ = c.lsquic_stream_close(raw);
            }
            return false;
        }

        fn on_header_set_available(
            lsquic_stream: ?*c.lsquic_stream,
            context: ?*c.lsquic_stream_ctx,
        ) callconv(.c) void {
            const raw_stream = lsquic_stream orelse return;
            if (context == null) {
                if (stream_connection(raw_stream)) |slot| {
                    const self: *Self = @ptrCast(@alignCast(slot.owner));
                    self.retire_datagrams(slot.handle, c.lsquic_stream_id(raw_stream));
                }
                _ = c.lsquic_stream_close(raw_stream);
                return;
            }
            const active: *StreamContext = @ptrCast(@alignCast(context orelse return));
            if (!attach_native_headers(raw_stream, active)) {
                _ = c.lsquic_stream_close(raw_stream);
            }
        }

        fn attach_native_headers(raw_stream: *c.lsquic_stream, context: *StreamContext) bool {
            const raw_header_set = c.lsquic_stream_get_hset(raw_stream) orelse return false;
            const header_set: *HeaderSet = @ptrCast(@alignCast(raw_header_set));
            if (!context.state.mark_http()) {
                header_set.release();
                return false;
            }
            context.http.attach_headers(header_set);
            const self: *Self = @ptrCast(@alignCast(context.http.owner));
            if (self.binding != null and backend.available and !header_set.is_trailer and
                std.mem.eql(u8, header_set.request.method, "CONNECT") and
                header_set.protocol != null and std.mem.eql(u8, header_set.protocol.?, "webtransport-h3"))
            {
                self.admit_connect(context);
                return true;
            }
            if (!header_set.is_trailer) self.retire_stream_datagrams(context);
            return true;
        }

        fn admit_connect(self: *Self, context: *StreamContext) void {
            const binding = self.binding orelse return;
            const headers = context.http.header_set orelse return;
            const slot = self.connections.find(context.state.lease.connection) orelse return;
            if (backend.admission_canceled(context.http.stream)) {
                context.state.pending_settings = false;
                self.retire_stream_datagrams(context);
                context.http.abort_connect();
                return;
            }
            _ = c.lsquic_stream_wantread(context.http.stream, 0);
            const peer = slot.peer orelse {
                context.state.pending_settings = true;
                return;
            };
            context.state.pending_settings = false;
            if (!backend.peer_requirements_met(peer, .server)) {
                self.reset_connect(context, webtransport.h3_message_error);
                return;
            }
            const peer_limits = flow.Limits{
                .data = peer.initial_max_data,
                .streams_bidi = peer.initial_max_streams_bidi,
                .streams_uni = peer.initial_max_streams_uni,
            };
            const flow_enabled = session_control.negotiated(binding.limits, peer_limits);
            if (slot.session_count != 0 and !flow_enabled) {
                self.reset_connect(context, webtransport.h3_request_rejected);
                return;
            }
            const id = c.lsquic_stream_id(context.http.stream);
            if (!self.accounting_admission_allowed(slot, id)) {
                self.reset_connect(context, webtransport.h3_request_rejected);
                return;
            }
            const retained = if (self.early_debt_store) |*debt|
                debt.find(.{ .connection = slot.handle, .session_id = id }) orelse early_debt.Debt{}
            else
                early_debt.Debt{};
            const control = if (flow_enabled)
                session_control.State.init(binding.limits, peer_limits, retained) catch {
                    self.reset_connect(context, webtransport.wt_flow_control_error);
                    return;
                }
            else
                null;
            const origin = headers.request.get_unique_header("origin") orelse {
                self.retire_stream_datagrams(context);
                context.http.refuse_connect("400 Bad Request", "Exactly one Origin is required");
                return;
            };
            if (origin.len == 0) {
                self.retire_stream_datagrams(context);
                context.http.refuse_connect("400 Bad Request", "Origin is empty");
                return;
            }
            headers.request.extra_param_names = context.http.extra_param_names;
            headers.request.extra_param_values = context.http.extra_param_values;
            headers.request.extra_param_count = 0;
            var response = Response{ .target = .{ .http3 = context.http.target() }, .request_body_complete = false };
            const result = binding.admit(binding.context, &headers.request, &response);
            if (!context.state.lease.active or self.connections.find(context.state.lease.connection) != slot or
                slot.native == null or self.cooldown_pending or self.in_cooldown or
                backend.admission_canceled(context.http.stream) or !self.accounting_admission_allowed(slot, id))
            {
                self.retire_stream_datagrams(context);
                context.http.abort_connect();
                return;
            }
            const route = switch (result) {
                .accepted => |accepted| accepted,
                .rejected => {
                    self.finish_admission_refusal(context, response.is_complete());
                    return;
                },
            };
            if (!response.is_complete() or !context.http.connect_response_ready()) {
                self.finish_admission_refusal(context, response.is_complete());
                return;
            }
            const session = webtransport.SessionHandle{
                .index = self.stream_pool.index_of(context.http).?,
                .generation = context.generation,
            };
            const index = if (self.session_index) |*active| active else return;
            index.insert(.{ .connection = slot.handle, .session_id = id }, session) catch {
                self.retire_stream_datagrams(context);
                context.http.abort_connect();
                return;
            };
            context.state.session = session;
            const received = if (self.early_debt_store) |*debt|
                debt.take(.{ .connection = slot.handle, .session_id = id }) orelse early_debt.Debt{}
            else
                early_debt.Debt{};
            context.session_record = .{
                .notice = .{ .connection = slot.handle, .session = session, .session_id = id, .route = route },
                .receive_debt = if (flow_enabled) .{} else received,
                .flow = control,
            };
            context.capsules = .init(.{ .ignore_flow_control = !flow_enabled });
            slot.session_count += 1;
            if (backend.accept_connect(context.http.stream) != .ok) {
                self.close_session(context);
                context.http.abort_connect();
                return;
            }
            var info: backend.StreamInfo = .{};
            if (backend.read_stream(context.http.stream, &info) != .ok or !context.state.classify(info)) {
                self.close_session(context);
                context.http.abort_connect();
                return;
            }
            context.http.dispatched = true;
        }

        fn finish_admission_refusal(self: *Self, context: *StreamContext, completed: bool) void {
            self.retire_stream_datagrams(context);
            const code = context.http.response_status_code;
            if (completed and code >= 300 and code <= 599 and context.http.response_body_offset == 0) {
                context.http.finish_connect_refusal();
                return;
            }
            context.http.refuse_connect("403 Forbidden", "CONNECT was not explicitly accepted");
        }

        fn write_connect(self: *Self, context: *StreamContext) void {
            const retain_datagrams = if (context.session_record) |record|
                !record.notice_published and (record.phase == .established or record.phase == .draining)
            else
                false;
            if ((self.children_shutdown or self.cooldown_pending or self.in_cooldown) and !retain_datagrams) {
                self.close_session(context);
                context.http.abort_connect();
                return;
            }
            const slot = self.connections.find(context.state.lease.connection) orelse return;
            const session = context.state.session orelse {
                _ = c.lsquic_stream_wantwrite(context.http.stream, 0);
                return;
            };
            const record = if (context.session_record) |*active| active else return;
            const state = record.phase;
            if (state != .accepting) {
                if (!context.http.flush_connect_head()) {
                    self.close_session(context);
                    context.http.abort_connect();
                    return;
                }
                self.write_connect_credits(context);
                return;
            }
            if (!context.http.send_connect_head()) {
                self.close_session(context);
                context.http.abort_connect();
                return;
            }
            record.phase = .established;
            context.http.release_connect_request();
            _ = c.lsquic_stream_wantread(context.http.stream, 1);
            const binding = self.binding orelse return;
            if (binding.session_consumer) |consumer| {
                const notice = record.notice;
                record.notice_published = true;
                self.callback_depth += 1;
                defer self.leave_callback();
                consumer.open(consumer.context, notice);
                if (self.children_shutdown or self.cooldown_pending or self.in_cooldown or
                    !native_connection_live(slot.native) or context.state.session == null or
                    !std.meta.eql(context.state.session.?, session) or backend.admission_canceled(context.http.stream)) return;
            }
            self.drain_pending_datagrams(slot.handle, c.lsquic_stream_id(context.http.stream));
            self.resume_session_children(slot.handle, c.lsquic_stream_id(context.http.stream));
            sync_connect_credits(context);
        }

        /// Header flushing disables native write interest; rearm pending credit afterwards.
        fn sync_connect_credits(context: *StreamContext) void {
            const record = if (context.session_record) |*active| active else return;
            if (record.phase != .established and record.phase != .draining) return;
            const control = if (record.flow) |*active| active else return;
            if (control.credits.prepare(&control.receive) != null) _ = c.lsquic_stream_wantwrite(context.http.stream, 1);
        }

        /// Bound each callback to three capsules, preserving any accepted partial prefix.
        fn write_connect_credits(self: *Self, context: *StreamContext) void {
            const record = if (context.session_record) |*active| active else return;
            const control = if (record.flow) |*active| active else return;
            for (0..3) |_| {
                const bytes = control.credits.prepare(&control.receive) orelse return;
                const attempt = child_io.write(child_io.native_writer, context.http.stream, bytes);
                if (attempt.result) |accepted| {
                    control.credits.advance(&control.receive, accepted) catch {
                        self.reset_connect(context, webtransport.h3_internal_error);
                        return;
                    };
                    if (attempt.failed) {
                        self.reset_connect(context, webtransport.h3_internal_error);
                        return;
                    }
                    if (accepted != bytes.len) break;
                } else |err| {
                    if (attempt.failed or err != error.WouldBlock) {
                        self.reset_connect(context, webtransport.h3_internal_error);
                        return;
                    }
                    break;
                }
            }
            sync_connect_credits(context);
        }

        fn close_session(self: *Self, context: *StreamContext) void {
            if (context.state.role == .child) {
                std.debug.assert(context.state.session == null);
                return;
            }
            const session = context.state.session orelse return;
            const record = context.session_record.?;
            const index = &self.session_index.?;
            const slot = self.connections.find(record.notice.connection).?;
            self.retire_stream_datagrams(context);
            context.state.session = null;
            context.session_record = null;
            std.debug.assert(index.remove(.{ .connection = record.notice.connection, .session_id = record.notice.session_id }, session));
            std.debug.assert(slot.session_count != 0);
            slot.session_count -= 1;
            if (self.binding) |binding| binding.clear(binding.context, slot.handle, .{ .session = record.notice.session_id });
            self.notify_session_closed(if (record.notice_published) record.notice else null, self.retirement_reason(slot.native), context.session_close_code);
        }

        fn notify_session_closed(self: *Self, notice: ?runtime.SessionNotice, reason: child_runtime.CloseReason, code: ?u64) void {
            const captured = notice orelse return;
            const binding = self.binding orelse return;
            const consumer = binding.session_consumer orelse return;
            self.callback_depth += 1;
            defer self.leave_callback();
            consumer.closed(consumer.context, captured, reason, code);
        }

        fn reset_connect(self: *Self, context: *StreamContext, code: u64) void {
            self.retire_stream_datagrams(context);
            self.close_session(context);
            if (context.pending_reset == null) {
                context.pending_reset = code;
                self.pending_reset_count += 1;
            }
            self.retry_reset(context);
        }

        fn retry_pending_resets(self: *Self) void {
            if (self.pending_reset_count == 0) return;
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                if (self.pending_reset_count == 0) return;
                const context = &self.stream_contexts[index];
                if (context.pending_reset != null) self.retry_reset(context);
            }
        }

        fn clear_pending_reset(self: *Self, context: *StreamContext) void {
            if (context.pending_reset == null) return;
            context.pending_reset = null;
            std.debug.assert(self.pending_reset_count > 0);
            self.pending_reset_count -= 1;
        }

        fn retry_reset(self: *Self, context: *StreamContext) void {
            const code = context.pending_reset orelse return;
            const result = backend.reset_stream(context.http.stream, code);
            if (result == .blocked) {
                _ = c.lsquic_stream_wantread(context.http.stream, 0);
                _ = c.lsquic_stream_wantwrite(context.http.stream, 1);
                return;
            }
            if (result != .ok and result != .closed) {
                log.debug("CONNECT reset became unavailable: {s}", .{@tagName(result)});
            }
            // A terminal native write side cannot accept another error code.
            self.clear_pending_reset(context);
            _ = c.lsquic_stream_shutdown(context.http.stream, 0);
            context.http.abort_connect();
        }

        fn read_connect(self: *Self, context: *StreamContext) void {
            if (context.session_record) |record| if (record.phase == .accepting) return;
            var buffer: [2048]u8 = undefined;
            while (true) {
                const size = c.lsquic_stream_read(context.http.stream, &buffer, buffer.len);
                if (size < 0) {
                    if (std.c.errno(size) != .AGAIN) self.reset_connect(context, webtransport.wt_session_gone);
                    return;
                }
                if (size == 0) {
                    context.capsules.finish() catch {
                        self.reset_connect(context, webtransport.h3_message_error);
                        return;
                    };
                    self.close_session(context);
                    _ = c.lsquic_stream_shutdown(context.http.stream, 0);
                    _ = c.lsquic_stream_shutdown(context.http.stream, 1);
                    return;
                }
                if (!self.consume_capsules(context, buffer[0..@intCast(size)])) return;
            }
        }

        fn consume_capsules(self: *Self, context: *StreamContext, bytes: []const u8) bool {
            var offset: usize = 0;
            while (offset < bytes.len) {
                if (context.close_received) {
                    self.reset_connect(context, webtransport.h3_message_error);
                    return false;
                }
                const result = context.capsules.consume(bytes[offset..]) catch |err| {
                    const enabled = if (context.session_record) |record| record.flow != null else false;
                    const code = if (enabled and err == error.InvalidStreamLimit)
                        webtransport.wt_flow_control_error
                    else
                        webtransport.h3_message_error;
                    self.reset_connect(context, code);
                    return false;
                };
                offset += result.consumed;
                if (result.event) |event| if (!self.apply_capsule(context, event)) return false;
            }
            return true;
        }

        fn apply_capsule(self: *Self, context: *StreamContext, event: capsule_stream.Event) bool {
            switch (event) {
                .unknown => |kind| if (kind == 0x190b4d3e or kind == 0x190b4d42) {
                    // Draft-16 section 5.4 prohibits HTTP/2 stream-credit capsules.
                    self.reset_connect(context, webtransport.h3_message_error);
                    return false;
                },
                .capsule => |capsule| switch (capsule) {
                    .close_session => |closed| {
                        context.close_received = true;
                        context.session_close_code = webtransport.application_error_to_http3(closed.application_error);
                        self.close_session(context);
                        _ = c.lsquic_stream_shutdown(context.http.stream, 1);
                    },
                    .drain_session => {
                        const record = if (context.session_record) |*active| active else return false;
                        if (record.phase != .established and record.phase != .draining) return false;
                        record.phase = .draining;
                    },
                    else => {
                        const record = if (context.session_record) |*active| active else return false;
                        const control = if (record.flow) |*active| active else return true;
                        const action = control.apply_capsule(capsule) catch {
                            self.reset_connect(context, webtransport.wt_flow_control_error);
                            return false;
                        };
                        if (action == .data_credit) self.resume_session_writers(record.notice);
                    },
                },
            }
            return true;
        }

        /// Native schedules writable notifications; MAX_DATA never re-enters the application.
        fn resume_session_writers(self: *Self, notice: runtime.SessionNotice) void {
            var streams = self.stream_pool.active.iterator(.{});
            while (streams.next()) |index| {
                const context = &self.stream_contexts[index];
                const state = if (context.child) |*active| active else continue;
                const key = state.key orelse continue;
                if (!std.meta.eql(key.connection, notice.connection) or !std.meta.eql(key.session, notice.session)) continue;
                sync_child_write(context);
            }
        }

        fn create_header_set(
            context: ?*anyopaque,
            lsquic_stream: ?*c.lsquic_stream,
            is_push_promise: c_int,
        ) callconv(.c) ?*anyopaque {
            if (is_push_promise != 0) return null;
            const self: *Self = @ptrCast(@alignCast(context orelse return null));
            var quic_stream: ?*QuicStream = null;
            if (lsquic_stream) |raw_stream| {
                if (c.lsquic_stream_get_ctx(raw_stream)) |raw_context| {
                    const active: *StreamContext = @ptrCast(@alignCast(raw_context));
                    if (active.state.role == .child or active.state.role == .connect) return null;
                    quic_stream = active.http;
                }
            }
            const is_trailer = if (quic_stream) |active|
                active.request_phase != .waiting_headers
            else
                false;
            const header_extra_names: [][]const u8 = if (quic_stream) |active|
                active.header_extra_names
            else
                &.{};
            const header_extra_values: [][]const u8 = if (quic_stream) |active|
                active.header_extra_values
            else
                &.{};
            return self.acquire_header_set(is_trailer, header_extra_names, header_extra_values);
        }

        fn prepare_header_decode(
            context: ?*anyopaque,
            existing: ?*c.lsxpack_header,
            required: usize,
        ) callconv(.c) ?*c.lsxpack_header {
            const header_set: *HeaderSet = @ptrCast(@alignCast(context orelse return null));
            return header_set.prepare_decode(existing, required);
        }

        fn process_header(context: ?*anyopaque, header: ?*c.lsxpack_header) callconv(.c) c_int {
            const header_set: *HeaderSet = @ptrCast(@alignCast(context orelse return -1));
            return if (header_set.process_header(header)) 0 else 1;
        }

        fn discard_header_set(context: ?*anyopaque) callconv(.c) void {
            const header_set: *HeaderSet = @ptrCast(@alignCast(context orelse return));
            header_set.release();
        }

        fn worker_metrics(self: *const Self) ?*metrics.Registry {
            const observer = self.router.observer orelse return null;
            return observer.registry;
        }

        fn packets_out(
            context: ?*anyopaque,
            specs: [*c]const c.lsquic_out_spec,
            count: c_uint,
        ) callconv(.c) c_int {
            const self: *Self = @ptrCast(@alignCast(context orelse return -1));
            const sent = api.send_packets(self.udp_fd, specs, count);
            if (metrics_enabled and sent > 0) {
                if (self.worker_metrics()) |registry| {
                    metrics.add(registry, .bytes_sent, api.sent_packet_bytes(specs, sent));
                }
            }
            return sent;
        }

        fn get_ssl_context(
            peer_context: ?*anyopaque,
            _: [*c]const c.struct_sockaddr,
        ) callconv(.c) ?*c.SSL_CTX {
            const self: *Self = @ptrCast(@alignCast(peer_context orelse return null));
            return self.ssl_ctx;
        }

        fn allocate_packet(
            context: ?*anyopaque,
            _: ?*anyopaque,
            _: ?*c.lsquic_conn_ctx,
            size: c_ushort,
            _: u8,
        ) callconv(.c) ?*anyopaque {
            const self: *Self = @ptrCast(@alignCast(context orelse return null));
            if (size == 0 or size > api.max_udp_payload_size) return null;
            const slot = self.packet_pool.acquire() orelse return null;
            return &slot.bytes;
        }

        fn release_packet(
            context: ?*anyopaque,
            _: ?*anyopaque,
            buffer: ?*anyopaque,
            _: u8,
        ) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(context orelse return));
            const raw_buffer = buffer orelse return;
            const slot: *PacketSlot = @ptrCast(@alignCast(raw_buffer));
            std.debug.assert(self.packet_pool.release(slot));
        }
    };
}

const std = @import("std");
const async_response = @import("async_response.zig");
const response_fields = @import("response_fields.zig");
const sse_module = @import("sse.zig");
const Request = @import("request.zig").Request;
const is_tchar = response_fields.is_tchar;
const tcp = @import("../core/tcp.zig");
const tcp_file = @import("../core/tcp_file.zig");
const streams = @import("streams.zig");
const cookie_module = @import("cookie.zig");
const http_status = @import("status.zig");
const dev_log = @import("../observability/dev_log.zig");
const observe = @import("../observability/http.zig");
const CompressionPool = @import("compression_pool.zig").Pool;
const TcpConnection = tcp.TcpConnection;

/// Opened regular file with a stable, nonaliasing worker-local read window.
/// Success transfers the descriptor; returned errors leave it with the caller.
pub const FileSource = struct {
    io: std.Io,
    file: std.Io.File,
    buffer: []u8,
    offset: u64,
    length: u64,
};

/// Internal HTTP/1 body framing; ordinary producers remain chunked.
pub const StreamFraming = enum { chunked, fixed_length };

/// HTTP/3 file arming; every returned error retains caller descriptor ownership.
pub const Http3FileBeginFn = *const fn (*anyopaque, []const u8, []const u8, FileSource) anyerror!void;
/// HTTP/2 file arming; every returned error retains caller descriptor ownership.
pub const Http2FileBeginFn = *const fn (*anyopaque, u32, []const u8, []const u8, FileSource) anyerror!void;

/// HTTP/3 end callback: status, response fields, and body bytes.
pub const Http3EndFn = *const fn (*anyopaque, []const u8, []const u8, []const u8) anyerror!void;
/// HTTP/3 begin callback: status and response fields.
pub const Http3BeginFn = *const fn (*anyopaque, []const u8, []const u8) anyerror!void;
/// HTTP/3 write callback for one body chunk.
pub const Http3WriteFn = *const fn (*anyopaque, []const u8) anyerror!void;
/// HTTP/3 finish callback for a completed streaming response.
pub const Http3FinishFn = *const fn (*anyopaque) anyerror!void;
/// HTTP/3 best-effort abort callback for a failed response write.
pub const Http3AbortFn = *const fn (*anyopaque) void;

/// HTTP/2 end callback: stream id, status, response fields, and body bytes.
pub const Http2EndFn = *const fn (*anyopaque, u32, []const u8, []const u8, []const u8) anyerror!void;
/// HTTP/2 begin callback: stream id, status, and response fields.
pub const Http2BeginFn = *const fn (*anyopaque, u32, []const u8, []const u8) anyerror!void;
/// HTTP/2 write callback for one body chunk.
pub const Http2WriteFn = *const fn (*anyopaque, u32, []const u8) anyerror!void;
/// HTTP/2 finish callback for a completed streaming response.
pub const Http2FinishFn = *const fn (*anyopaque, u32) anyerror!void;
/// HTTP/2 best-effort stream abort callback for a failed response write.
pub const Http2AbortFn = *const fn (*anyopaque, u32) void;

/// Deferred completion callback: status, response fields, and body bytes.
pub const AsyncCompleteFn = async_response.AsyncCompleteFn;
/// Synchronous body renderer used for direct async completion.
pub const AsyncRenderFn = async_response.AsyncRenderFn;
/// Wakes suspended transport dispatch after deferred completion.
pub const AsyncWakeFn = async_response.AsyncWakeFn;

/// Outcome of one drain-driven producer invocation.
pub const StreamStatus = enum {
    /// The transport accepted all bytes it can hold; the producer runs again
    /// when output space frees.
    pending,
    /// The producer called `end_chunks`; the response is complete.
    done,
};

/// Pull-based chunked response body producer.
///
/// The callback writes through `response.write_chunk` as much as fits and
/// returns `.pending` when the transport backpressures, or `.done` after it
/// calls `response.end_chunks`. It is re-invoked on the owning event loop
/// whenever output space frees, so arbitrarily large bodies need no queue
/// sizing.
pub const StreamProducer = *const fn (*anyopaque, *Response) anyerror!StreamStatus;

/// HTTP/3 producer arming callback: context, status, headers, producer
/// context, producer. Returns true when the producer already finished.
pub const Http3StreamBeginFn = *const fn (
    *anyopaque,
    []const u8,
    []const u8,
    *anyopaque,
    StreamProducer,
) anyerror!bool;
/// HTTP/2 producer arming callback: context, stream id, status, headers,
/// producer context, producer. Returns true when the producer already
/// finished.
pub const Http2StreamBeginFn = *const fn (
    *anyopaque,
    u32,
    []const u8,
    []const u8,
    *anyopaque,
    StreamProducer,
) anyerror!bool;

/// HTTP/3 stream callbacks used by the transport-neutral response writer.
pub const Http3Target = struct {
    context: *anyopaque,
    end_fn: Http3EndFn,
    begin_fn: Http3BeginFn,
    write_fn: Http3WriteFn,
    finish_fn: Http3FinishFn,
    /// Optional abort for a response write that cannot be retried.
    abort_fn: ?Http3AbortFn = null,
    /// Optional drain-driven producer arming; null reports unsupported.
    begin_stream_fn: ?Http3StreamBeginFn = null,
    /// Optional owned-file arming; null refuses before emitting headers.
    stream_file_fn: ?Http3FileBeginFn = null,
};

/// HTTP/2 stream callbacks backed by a connection-owned bounded session.
pub const Http2Target = struct {
    context: *anyopaque,
    router: *const anyopaque,
    stream_id: u32,
    end_fn: Http2EndFn,
    begin_fn: Http2BeginFn,
    write_fn: Http2WriteFn,
    finish_fn: Http2FinishFn,
    /// Optional abort for a response write that cannot be retried.
    abort_fn: ?Http2AbortFn = null,
    /// Optional drain-driven producer arming; null reports unsupported.
    begin_stream_fn: ?Http2StreamBeginFn = null,
    /// Optional owned-file arming; null refuses before emitting headers.
    stream_file_fn: ?Http2FileBeginFn = null,
    /// Optional per-worker gzip pool for `Response.end_gzip`.
    compression_pool: ?*CompressionPool = null,
    /// Set by TCP-owned HTTP/2 targets that can arm persistent SSE sessions.
    sse_connection: ?*TcpConnection = null,
};

/// Active transport receiving response bytes.
pub const ConnectionTarget = union(enum) {
    tcp: *TcpConnection,
    http2: Http2Target,
    http3: Http3Target,
};

/// Synchronous response lifecycle enforced across every transport.
pub const ResponseState = enum(u8) {
    idle,
    streaming,
    ended,
};

/// Parks a deferred response before invoking its resume callback.
pub const AsyncSleepFn = async_response.AsyncSleepFn;
/// Parks a deferred response with borrowed completion fields.
pub const AsyncSleepCompleteFn = async_response.AsyncSleepCompleteFn;
/// Transport callbacks retained by a connection-owned async response state.
pub const AsyncTarget = async_response.AsyncTarget;
/// Optional shared async operations for one transport.
pub const AsyncOptionalOps = async_response.AsyncOptionalOps;
/// Lifecycle of one connection-owned async response slot.
pub const AsyncState = async_response.AsyncState;
/// Stable generation-checked state embedded in the owning transport.
pub const AsyncResponseState = async_response.AsyncResponseState;
/// Copyable token for exactly one deferred response on its owning event loop.
pub const AsyncResponse = async_response.AsyncResponse;

/// Records one completed HTTP request/response cycle in the connection log.
fn log_http_request(conn: *TcpConnection, status: u16) void {
    const sink = conn.dev_log orelse return;
    sink.record(.{
        .timestamp_ms = dev_log.now_ms(conn.io),
        .level = .info,
        .direction = .data_out,
        .event = .{ .http_request = .{
            .method = conn.req.method,
            .path = conn.req.path,
            .status = status,
        } },
    });
}

/// Commit the complete head atomically, including the shutdown directive on
/// fixed, chunked and file responses that have yet to send their fields.
pub fn write_http1_parts(
    conn: *TcpConnection,
    framing: []const u8,
    pending: []const u8,
    headers: []const u8,
    body: []const u8,
) !void {
    if (!conn.draining) return tcp_file.write_data_parts(conn, &.{ framing, pending, headers, "\r\n", body });
    if (conn.closing or conn.close_when_drained) return error.ConnectionClosed;
    var parts = response_fields.ResponseParts{
        .current = framing,
        .pending = pending,
        .headers = headers,
        .body = body,
        .draining = true,
    };
    const length = try parts.measure(conn.write_queue.len);
    if (conn.ssl != null) return write_closing_tls(conn, &parts, length);

    try tcp_file.preflight_plain_write(conn, length);
    const tail = (conn.write_head + conn.write_len) % conn.write_queue.len;
    const first = @min(length, conn.write_queue.len - tail);
    parts.fill(conn.write_queue[tail..][0..first]);
    parts.fill(conn.write_queue[0 .. length - first]);
    tcp_file.commit_plain_write(conn, length);
}

// Keep the record scratch off the ordinary response path. Coalescing makes
// admission depend on the filtered bytes even for many short fields.
noinline fn write_closing_tls(
    conn: *TcpConnection,
    parts: *response_fields.ResponseParts,
    length: usize,
) !void {
    var record: [tcp.tls_plaintext_record_capacity]u8 = undefined;
    try conn.preflight_tls_write(length, @divCeil(length, record.len));
    var remaining = length;
    while (remaining != 0) {
        const chunk = record[0..@min(record.len, remaining)];
        parts.fill(chunk);
        try conn.write_preflighted_tls_parts(&.{chunk}, .standard);
        remaining -= chunk.len;
    }
}

/// Renders a prevalidated async response directly into an empty plaintext ring.
pub fn write_http1_rendered(
    conn: *TcpConnection,
    status: []const u8,
    headers: []const u8,
    context: *anyopaque,
    render: AsyncRenderFn,
) !void {
    if (conn.closing or conn.close_when_drained) return error.ConnectionClosed;
    if (conn.ssl != null) return error.ResponseWriterUnavailable;
    if (conn.write_len != 0 or conn.is_writing) return error.WouldBlock;
    const code = status_code(status) orelse return error.InvalidStatus;
    if (code < 300 and std.mem.eql(u8, conn.req.method, "CONNECT")) return error.BodyNotAllowed;

    // Reserve enough room for any Content-Length. Backfill the shorter head
    // against the first body byte so the rendered body never moves.
    var framing_buffer: [128]u8 = undefined;
    const largest_head = try http_status.format_http1_framing(&framing_buffer, status, std.math.maxInt(usize));
    if (largest_head.len > conn.write_queue.len) return error.WouldBlock;
    var fields = response_fields.ResponseParts{ .headers = headers, .draining = conn.draining };
    const fields_len = try fields.measure(conn.write_queue.len - largest_head.len);
    const body_start = largest_head.len + fields_len;
    fields.fill(conn.write_queue[largest_head.len..body_start]);
    const body_length = length: {
        if (conn.suppress_response_body) {
            var discard_buffer: [64]u8 = undefined;
            var discarding: std.Io.Writer.Discarding = .init(&discard_buffer);
            try render(context, &discarding.writer);
            break :length std.math.cast(usize, discarding.fullCount()) orelse return error.WriteFailed;
        }
        var writer: std.Io.Writer = .fixed(conn.write_queue[body_start..]);
        try render(context, &writer);
        break :length writer.end;
    };

    const framing = try http_status.format_http1_framing(&framing_buffer, status, body_length);
    const header_start = body_start - (framing.len + fields_len);
    const head_length = body_start - header_start;
    @memcpy(conn.write_queue[header_start..][0..framing.len], framing);
    conn.write_head = header_start;
    const sent_length = if (conn.suppress_response_body) 0 else body_length;
    conn.set_write_len(head_length + sent_length);
    observe.sent(&conn.req, sent_length);
    observe.finish(&conn.req, code, conn.peer_ip());
    if (conn.write_batch_depth == 0) tcp_file.flush_batched(conn);
    if (conn.write_len >= conn.write_queue.len / 2) conn.was_backpressured = true;
    log_http_request(conn, code);
    if (conn.draining or headers_have_token(headers, "Connection", "close")) tcp.close_after_flush(conn);
}

/// Transport-neutral synchronous response writer.
pub const Response = struct {
    const pending_header_capacity = 2048;

    target: ConnectionTarget,
    state: ResponseState = .idle,
    // Persistent SSE owns terminal framing even if it closes inside the route.
    sse_started: bool = false,
    sse_pool: ?*sse_module.Pool = null,
    close_after_end: bool = false,
    stream_framing: StreamFraming = .chunked,
    pending_headers: [pending_header_capacity]u8 = undefined,
    pending_header_length: usize = 0,
    /// Header-only admission permits fixed refusal responses before upload EOF.
    request_body_complete: bool = true,

    /// Sends a complete response with no additional fields.
    pub fn end(self: *Response, status: []const u8, body: []const u8) !void {
        return self.end_with_headers(status, "", body);
    }

    /// Ends a response from a callback whose ABI cannot report a failure.
    ///
    /// Intended for callbacks that select a complete response after their own
    /// validation. On failure the transport is aborted: TCP closes, HTTP/2
    /// resets the stream, and HTTP/3 closes the stream. Validation errors and
    /// an already-started response follow the same abort path because the
    /// callback has no return channel.
    pub fn end_best_effort(self: *Response, status: []const u8, body: []const u8) void {
        self.end(status, body) catch self.abort_transport();
    }

    /// Ends a response with raw headers on the best-effort callback path.
    ///
    /// Uses the same narrowed contract as `end_best_effort`.
    pub fn end_with_headers_best_effort(
        self: *Response,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) void {
        self.end_with_headers(status, headers, body) catch self.abort_transport();
    }

    /// Aborts the transport after a response write that cannot be retried.
    fn abort_transport(self: *Response) void {
        switch (self.target) {
            .tcp => |conn| tcp.close_connection(conn),
            .http2 => |target| {
                if (target.abort_fn) |abort| abort(target.context, target.stream_id);
            },
            .http3 => |target| {
                if (target.abort_fn) |abort| abort(target.context);
            },
        }
    }

    /// Sends a complete response with validated raw response fields.
    pub fn end_with_headers(
        self: *Response,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        const code = status_code(status) orelse return error.InvalidStatus;
        if (!valid_headers(headers)) return error.InvalidHeaders;
        if (status_forbids_body(code) and body.len != 0) return error.BodyNotAllowed;

        switch (self.target) {
            .tcp => |conn| {
                const pending = self.pending_headers[0..self.pending_header_length];
                const close_requested = headers_have_token(pending, "Connection", "close") or
                    headers_have_token(headers, "Connection", "close");
                var framing_buffer: [128]u8 = undefined;
                const framing = try http_status.format_http1_framing(
                    &framing_buffer,
                    status,
                    if (status_forbids_body(code)) null else body.len,
                );

                // Write the head as scatter parts so header size is bounded by
                // the write ring, not by a fixed concatenation buffer.
                const payload = if (conn.suppress_response_body or status_forbids_body(code)) "" else body;
                try write_http1_parts(conn, framing, pending, headers, payload);
                if (payload.len != 0) observe.sent(&conn.req, payload.len);
                observe.finish(&conn.req, code, conn.peer_ip());
                log_http_request(conn, code);
                if (conn.draining or close_requested) tcp.close_after_flush(conn);
            },
            .http3 => |target| {
                var combined_buffer: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined_buffer);
                try target.end_fn(target.context, status, complete_headers, body);
            },
            .http2 => |target| {
                var combined_buffer: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined_buffer);
                try target.end_fn(target.context, target.stream_id, status, complete_headers, body);
            },
        }
        self.state = .ended;
    }

    /// Sends a gzip-compressed response from the per-worker codec pool.
    ///
    /// The pool must be enabled with `with_http_compression(true)`. HTTP/1 and
    /// HTTP/2 use the borrowed worker pool; HTTP/3 reports unsupported until a
    /// pool is threaded through the QUIC stream context.
    pub fn end_gzip(
        self: *Response,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        const code = status_code(status) orelse return error.InvalidStatus;
        if (!valid_headers(headers)) return error.InvalidHeaders;
        if (headers_have_field(headers, "Content-Encoding") or
            headers_have_field(self.pending_headers[0..self.pending_header_length], "Content-Encoding"))
        {
            return error.DuplicateContentEncoding;
        }
        if (status_forbids_body(code)) return self.end_with_headers(status, headers, "");

        const pool = switch (self.target) {
            .tcp => |conn| conn.http_compression,
            .http2 => |target| target.compression_pool,
            .http3 => return error.CompressionUnsupported,
        } orelse return error.CompressionUnavailable;

        const compressed = try pool.gzip(body);
        var merged_buffer: [pending_header_capacity]u8 = undefined;
        const merged = std.fmt.bufPrint(
            &merged_buffer,
            "Content-Encoding: gzip\r\nVary: Accept-Encoding\r\n{s}",
            .{headers},
        ) catch return error.HeadersTooLarge;
        return self.end_with_headers(status, merged, compressed);
    }

    /// Streams an opened regular file as the response body at the kernel boundary.
    ///
    /// On success the plaintext connection owns `file` and closes it when the
    /// body drains; on any error the caller retains ownership. TLS-framed and
    /// HTTP/2 and HTTP/3 streams fail with `error.ZeroCopyUnavailable` so the
    /// caller can fall back to a bounded buffered body.
    pub fn send_file(
        self: *Response,
        status: []const u8,
        headers: []const u8,
        file: std.Io.File,
        offset: u64,
        length: u64,
    ) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        if (!self.request_body_complete) return error.BodyNotAllowed;
        const code = status_code(status) orelse return error.InvalidStatus;
        if (!valid_headers(headers)) return error.InvalidHeaders;
        if (status_forbids_body(code)) return error.BodyNotAllowed;

        switch (self.target) {
            .tcp => |conn| {
                const pending = self.pending_headers[0..self.pending_header_length];
                const close_requested = headers_have_token(pending, "Connection", "close") or
                    headers_have_token(headers, "Connection", "close");
                try conn.begin_file_response(
                    status,
                    pending,
                    headers,
                    file,
                    offset,
                    length,
                    conn.draining or close_requested,
                );
                log_http_request(conn, code);
            },
            .http2, .http3 => return error.ZeroCopyUnavailable,
        }
        self.state = .ended;
    }

    /// Sends an exact-length file through bounded transport-owned streaming.
    ///
    /// The caller response ends on success; the transport closes the file once
    /// on completion or failure. Every returned error retains caller ownership.
    /// The nonempty scratch and Io context must outlive the transfer, must not
    /// alias transport storage, and must not be used recursively or concurrently.
    pub fn stream_file(self: *Response, status: []const u8, headers: []const u8, source: FileSource) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        if (!self.request_body_complete) return error.BodyNotComplete;
        const code = status_code(status) orelse return error.InvalidStatus;
        if (!valid_headers(headers)) return error.InvalidHeaders;
        if (status_forbids_body(code)) return error.BodyNotAllowed;
        if (source.buffer.len == 0) return error.InvalidFileSource;
        _ = std.math.add(u64, source.offset, source.length) catch return error.InvalidFileSource;

        switch (self.target) {
            .tcp => |conn| {
                if (code < 300 and std.mem.eql(u8, conn.req.method, "CONNECT")) return error.BodyNotAllowed;
                const pending = self.pending_headers[0..self.pending_header_length];
                const close_requested = headers_have_token(pending, "Connection", "close") or
                    headers_have_token(headers, "Connection", "close");
                try conn.begin_buffered_file_response(status, pending, headers, source, conn.draining or close_requested);
                log_http_request(conn, code);
            },
            .http2 => |target| {
                const arm = target.stream_file_fn orelse return error.FileStreamingUnsupported;
                var combined: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined);
                try arm(target.context, target.stream_id, status, complete_headers, source);
            },
            .http3 => |target| {
                const arm = target.stream_file_fn orelse return error.FileStreamingUnsupported;
                var combined: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined);
                try arm(target.context, status, complete_headers, source);
            },
        }
        self.state = .ended;
    }

    /// Starts a bounded streaming response.
    pub fn begin_chunked(
        self: *Response,
        status: []const u8,
        headers: []const u8,
    ) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        if (!self.request_body_complete) return error.BodyNotComplete;
        const code = status_code(status) orelse return error.InvalidStatus;
        if (!valid_headers(headers)) return error.InvalidHeaders;
        if (status_forbids_body(code)) return error.BodyNotAllowed;

        switch (self.target) {
            .tcp => |conn| {
                const pending = self.pending_headers[0..self.pending_header_length];
                self.close_after_end = conn.draining or headers_have_token(pending, "Connection", "close") or
                    headers_have_token(headers, "Connection", "close");
                if (conn.suppress_response_body) return error.BodyNotAllowed;

                var framing_buffer: [128]u8 = undefined;
                const framing = try http_status.format_http1_chunked_framing(&framing_buffer, status);
                try write_http1_parts(conn, framing, pending, headers, "");
                conn.req.observation.status = code;
                log_http_request(conn, code);
            },
            .http3 => |target| {
                var combined_buffer: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined_buffer);
                try target.begin_fn(target.context, status, complete_headers);
            },
            .http2 => |target| {
                var combined_buffer: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined_buffer);
                try target.begin_fn(target.context, target.stream_id, status, complete_headers);
            },
        }
        self.state = .streaming;
    }

    /// Starts a chunked response fed by `producer` as the transport drains.
    ///
    /// The producer runs immediately and again whenever output space frees, so
    /// arbitrarily large bodies never require sizing the write queue. Return
    /// `.pending` whenever `write_chunk` backpressures and `.done` after
    /// calling `end_chunks`. All transports resume producers; a target whose
    /// callback is absent fails closed with `error.ProducerStreamingUnsupported`
    /// before any bytes are written.
    pub fn begin_stream(
        self: *Response,
        status: []const u8,
        headers: []const u8,
        context: *anyopaque,
        producer: StreamProducer,
    ) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        if (!self.request_body_complete) return error.BodyNotComplete;
        const code = status_code(status) orelse return error.InvalidStatus;
        if (!valid_headers(headers)) return error.InvalidHeaders;
        if (status_forbids_body(code)) return error.BodyNotAllowed;

        switch (self.target) {
            .tcp => |conn| {
                try self.begin_chunked(status, headers);
                const finished = conn.start_stream(context, producer, self.close_after_end);
                self.state = if (finished) .ended else .streaming;
            },
            .http2 => |target| {
                const arm = target.begin_stream_fn orelse return error.ProducerStreamingUnsupported;
                var combined_buffer: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined_buffer);
                const finished = try arm(
                    target.context,
                    target.stream_id,
                    status,
                    complete_headers,
                    context,
                    producer,
                );
                self.state = if (finished) .ended else .streaming;
            },
            .http3 => |target| {
                const arm = target.begin_stream_fn orelse return error.ProducerStreamingUnsupported;
                var combined_buffer: [pending_header_capacity * 2]u8 = undefined;
                const complete_headers = try self.combine_headers(headers, &combined_buffer);
                const finished = try arm(target.context, status, complete_headers, context, producer);
                self.state = if (finished) .ended else .streaming;
            },
        }
    }

    /// Appends one chunk to a streaming response.
    pub fn write_chunk(self: *Response, chunk: []const u8) !void {
        if (self.state != .streaming) return error.ResponseNotStreaming;

        switch (self.target) {
            .tcp => |conn| switch (self.stream_framing) {
                .chunked => try @import("chunked.zig").send_chunk(conn, chunk),
                .fixed_length => {
                    try tcp_file.write_data_parts(conn, &.{chunk});
                    observe.sent(&conn.req, chunk.len);
                },
            },
            .http3 => |target| try target.write_fn(target.context, chunk),
            .http2 => |target| try target.write_fn(target.context, target.stream_id, chunk),
        }
    }

    /// Finishes a streaming response.
    pub fn end_chunks(self: *Response) !void {
        if (self.state != .streaming) return error.ResponseNotStreaming;

        switch (self.target) {
            .tcp => |conn| {
                switch (self.stream_framing) {
                    .chunked => try @import("chunked.zig").end(conn),
                    // Keep pipelined heads out until the known-length tail drains.
                    .fixed_length => if (conn.write_len != 0) return error.WouldBlock,
                }
                observe.finish(&conn.req, conn.req.observation.status, conn.peer_ip());
                if (self.close_after_end) tcp.close_after_flush(conn);
            },
            .http3 => |target| try target.finish_fn(target.context),
            .http2 => |target| try target.finish_fn(target.context, target.stream_id),
        }
        self.state = .ended;
    }

    /// Reports whether the response ended successfully.
    pub fn is_complete(self: *const Response) bool {
        return self.state == .ended;
    }

    /// Reports whether any response bytes were started.
    pub fn is_started(self: *const Response) bool {
        return self.state != .idle;
    }

    /// Starts a `200 OK` chunked JSON response and returns a streaming writer.
    ///
    /// The stream coalesces into a fixed stack buffer and emits response
    /// chunks, so arbitrary-size JSON needs no allocation. Through
    /// `JsonStream.writer`/`stringify`, transport backpressure surfaces as
    /// `std.Io.Writer`'s `error.WriteFailed`; `JsonStream.write_chunk`
    /// propagates the real transport error. Call `JsonStream.end` to flush and
    /// terminate the chunked body.
    pub fn begin_json(self: *Response) !JsonStream {
        try self.begin_chunked(
            "200 OK",
            "Content-Type: application/json; charset=utf-8\r\n",
        );
        return .{ .response = self };
    }

    /// Queues one validated response field before the response starts.
    pub fn append_header(self: *Response, name: []const u8, value: []const u8) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        // `valid_headers` validates a whole field block, so a CR/LF in either
        // slice would parse as an extra well-formed field. Validate the name as
        // one token and reject line breaks in the value before joining them.
        if (name.len == 0) return error.InvalidHeaders;
        for (name) |byte| if (!is_tchar(byte)) return error.InvalidHeaders;
        if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidHeaders;
        var line_buffer: [1024]u8 = undefined;
        // Bound each slice first so the concatenated length cannot wrap.
        if (name.len > line_buffer.len or value.len > line_buffer.len) return error.BufferOverflow;
        const line_length = name.len + ": ".len + value.len + "\r\n".len;
        if (line_length > line_buffer.len) return error.BufferOverflow;
        @memcpy(line_buffer[0..name.len], name);
        @memcpy(line_buffer[name.len..][0..": ".len], ": ");
        @memcpy(line_buffer[name.len + ": ".len ..][0..value.len], value);
        @memcpy(line_buffer[line_length - "\r\n".len ..][0.."\r\n".len], "\r\n");
        const line = line_buffer[0..line_length];
        if (!valid_headers(line)) return error.InvalidHeaders;
        if (line.len > self.pending_headers.len - self.pending_header_length) {
            return error.BufferOverflow;
        }
        @memcpy(self.pending_headers[self.pending_header_length..][0..line.len], line);
        self.pending_header_length += line.len;
    }

    /// Queues one validated RFC 6265 Set-Cookie field.
    pub fn set_cookie(
        self: *Response,
        name: []const u8,
        value: []const u8,
        options: cookie_module.Options,
    ) !void {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        var buffer: [1024]u8 = undefined;
        const field = cookie_module.format(&buffer, name, value, options) catch |err| switch (err) {
            error.WriteFailed => return error.BufferOverflow,
            else => |cookie_error| return cookie_error,
        };
        if (field.len > self.pending_headers.len - self.pending_header_length) {
            return error.BufferOverflow;
        }
        @memcpy(self.pending_headers[self.pending_header_length..][0..field.len], field);
        self.pending_header_length += field.len;
    }

    /// Signs and queues one tamper-evident session cookie.
    pub fn set_signed_cookie(
        self: *Response,
        name: []const u8,
        value: []const u8,
        secret: []const u8,
        options: cookie_module.Options,
    ) !void {
        var signed_buffer: [1024]u8 = undefined;
        const signed = try cookie_module.sign(&signed_buffer, value, secret);
        return self.set_cookie(name, signed, options);
    }

    /// Starts a Server-Sent Events stream with safe cache and proxy defaults.
    pub fn sse(self: *Response) !ServerSentEvents {
        try self.begin_chunked(
            "200 OK",
            "Content-Type: text/event-stream\r\nCache-Control: no-cache\r\nX-Accel-Buffering: no\r\n",
        );
        return .{ .response = self };
    }

    /// Opens a worker-local HTTP/1.1 or HTTP/2 event stream that outlives the handler.
    /// The request is borrowed for cursor lookup only. Feed and resync context
    /// must belong to the worker. An unknown cursor requires a resync callback.
    pub fn begin_sse(self: *Response, request: *const Request, options: sse_module.Options) !sse_module.Session {
        if (self.state != .idle) return error.ResponseAlreadyStarted;
        if (!self.request_body_complete) return error.BodyNotComplete;
        if (std.mem.eql(u8, request.method, "HEAD") or std.mem.eql(u8, request.method, "CONNECT")) {
            return error.BodyNotAllowed;
        }

        const connection = switch (self.target) {
            .tcp => |conn| conn,
            .http2 => |target| target.sse_connection orelse return error.SseUnsupported,
            .http3 => return error.SseUnsupported,
        };
        var route_options = options;
        const stream_id = switch (self.target) {
            .tcp => blk: {
                const capacity = connection.sse_http1_record_capacity();
                route_options.max_record_bytes = @min(options.max_record_bytes orelse capacity, capacity);
                break :blk 0;
            },
            .http2 => |target| target.stream_id,
            .http3 => return error.SseUnsupported,
        };
        const pool = self.sse_pool orelse return error.SseDisabled;

        const raw_cursor = request.get_header("last-event-id");
        var cursor: ?[]const u8 = null;
        if (raw_cursor) |id| {
            if (request.count_headers("last-event-id") != 1 or !sse_module.valid_event_id(id)) {
                return error.InvalidLastEventId;
            }
            if (id.len != 0) cursor = id;
        }

        const session = try pool.acquire(route_options);
        errdefer session.release();
        try prepare_sse(session, cursor, route_options);
        try self.begin_stream(
            "200 OK",
            "Content-Type: text/event-stream\r\nCache-Control: no-cache\r\nX-Accel-Buffering: no\r\n",
            session.slot,
            TcpConnection.produce_sse,
        );
        self.sse_started = true;
        if (!session.is_active()) return error.SseSessionClosed;
        session.slot.activate(connection.sse_binding(stream_id));
        return session;
    }

    fn prepare_sse(session: sse_module.Session, cursor: ?[]const u8, options: sse_module.Options) !void {
        if (options.feed) |feed| {
            if (try feed.prepare(session, cursor)) return;
        }
        const id = cursor orelse return;
        const resync = options.on_resync orelse return error.UnknownEventId;
        try resync(options.resync_context, id);
        if (options.feed) |feed| _ = try feed.prepare(session, null);
    }

    /// Sends a 200 OK plain text response (Web Standards Response.text).
    pub fn text(self: *Response, content: []const u8) !void {
        return self.end_with_headers("200 OK", "Content-Type: text/plain; charset=utf-8\r\n", content);
    }

    /// Sends a 200 OK HTML response.
    pub fn html(self: *Response, content: []const u8) !void {
        return self.end_with_headers("200 OK", "Content-Type: text/html; charset=utf-8\r\n", content);
    }

    /// Sends a 200 OK binary response (Web Standards Response.bytes).
    pub fn bytes(self: *Response, content: []const u8) !void {
        return self.end_with_headers("200 OK", "Content-Type: application/octet-stream\r\n", content);
    }

    /// Sends a 200 OK JSON response formatted using caller-owned buffer (zero-allocation).
    ///
    /// Polymorphic entry point: `value` is any type `std.json.Stringify`
    /// supports, including `std.json.Value`. Callers that prefer a named type
    /// use `json_value_buf`.
    pub fn json_buf(self: *Response, value: anytype, buffer: []u8) !void {
        const payload = std.fmt.bufPrint(buffer, "{f}", .{std.json.fmt(value, .{})}) catch return error.BufferOverflow;
        return self.end_with_headers("200 OK", "Content-Type: application/json; charset=utf-8\r\n", payload);
    }

    /// Sends a 200 OK JSON response formatted using an allocator (Web Standards Response.json).
    ///
    /// Polymorphic entry point with the same contract as `json_buf`; the
    /// allocator only backs the temporary rendering, which is released before
    /// the response returns. Callers that prefer a named type use `json_value`.
    pub fn json(self: *Response, value: anytype, allocator: std.mem.Allocator) !void {
        const payload = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(value, .{})});
        defer allocator.free(payload);
        return self.end_with_headers("200 OK", "Content-Type: application/json; charset=utf-8\r\n", payload);
    }

    /// Sends a 200 OK JSON response for a dynamic `std.json.Value`.
    ///
    /// Named-type alternative to `json_buf` for callers that assemble JSON at
    /// runtime instead of through a Zig value.
    pub fn json_value_buf(self: *Response, value: std.json.Value, buffer: []u8) !void {
        return self.json_buf(value, buffer);
    }

    /// Sends a 200 OK JSON response for a dynamic `std.json.Value`.
    ///
    /// Named-type alternative to `json` with the same allocation contract.
    pub fn json_value(self: *Response, value: std.json.Value, allocator: std.mem.Allocator) !void {
        return self.json(value, allocator);
    }

    /// Sends a redirection response (Web Standards Response.redirect).
    pub fn redirect(self: *Response, location: []const u8, code: ?u16) !void {
        for (location) |byte| {
            if (byte == '\r' or byte == '\n') return error.InvalidHeaders;
        }
        const status_str = switch (code orelse 302) {
            301 => "301 Moved Permanently",
            302 => "302 Found",
            303 => "303 See Other",
            307 => "307 Temporary Redirect",
            308 => "308 Permanent Redirect",
            else => "302 Found",
        };
        var buf: [512]u8 = undefined;
        // Bound the slice first so the concatenated length cannot wrap.
        if (location.len > buf.len) return error.BufferOverflow;
        const required = "Location: ".len + location.len + "\r\n".len;
        if (required > buf.len) return error.BufferOverflow;
        @memcpy(buf[0.."Location: ".len], "Location: ");
        @memcpy(buf["Location: ".len..][0..location.len], location);
        @memcpy(buf[required - "\r\n".len ..][0.."\r\n".len], "\r\n");
        return self.end_with_headers(status_str, buf[0..required], "");
    }

    const StreamWriterAdapter = struct {
        fn write(context: *anyopaque, chunk: []const u8) anyerror!void {
            const res: *Response = @ptrCast(@alignCast(context));
            if (res.state == .idle) {
                try res.begin_chunked("200 OK", "");
            }
            try res.write_chunk(chunk);
        }

        fn close(context: *anyopaque) anyerror!void {
            const res: *Response = @ptrCast(@alignCast(context));
            if (res.state == .streaming) {
                try res.end_chunks();
            }
        }
    };

    /// Returns a WHATWG WritableByteStream connected directly to this response.
    pub fn writable_stream(self: *Response) streams.WritableByteStream {
        return .{
            .context = self,
            .write_fn = StreamWriterAdapter.write,
            .close_fn = StreamWriterAdapter.close,
        };
    }

    fn combine_headers(
        self: *const Response,
        headers: []const u8,
        buffer: []u8,
    ) ![]const u8 {
        const total = std.math.add(usize, self.pending_header_length, headers.len) catch {
            return error.BufferOverflow;
        };
        if (total > buffer.len) return error.BufferOverflow;
        @memcpy(buffer[0..self.pending_header_length], self.pending_headers[0..self.pending_header_length]);
        @memcpy(buffer[self.pending_header_length..total], headers);
        return buffer[0..total];
    }
};

/// Fixed buffer used by `JsonStream` to coalesce small JSON writes into
/// fewer response chunks.
const json_stream_buffer_size = 4096;

/// Streaming JSON body writer returned by `Response.begin_json`.
///
/// Writes pass through a fixed stack buffer and leave as chunked response
/// parts, so no allocation is needed for any body size that the configured
/// write queue can hold. Keep the value at a stable address while streaming;
/// do not copy it after the first write.
pub const JsonStream = struct {
    response: *Response,
    initialized: bool = false,
    buffer: [json_stream_buffer_size]u8 = undefined,
    sink: std.Io.Writer = undefined,

    /// Returns the buffered writer accepted by `std.json.Stringify`/`std.fmt`.
    pub fn writer(self: *JsonStream) *std.Io.Writer {
        if (!self.initialized) {
            self.sink = .{ .buffer = &self.buffer, .vtable = &stream_vtable };
            self.initialized = true;
        }
        return &self.sink;
    }

    /// Returns a `std.json.Stringify` bound to this stream.
    pub fn stringify(self: *JsonStream) std.json.Stringify {
        return .{ .writer = self.writer() };
    }

    /// Writes raw JSON bytes through the coalescing buffer.
    pub fn write(self: *JsonStream, bytes: []const u8) !void {
        self.writer().writeAll(bytes) catch return error.WriteFailed;
    }

    /// Flushes buffered bytes as response chunks.
    pub fn flush(self: *JsonStream) !void {
        self.writer().flush() catch return error.WriteFailed;
    }

    /// Flushes the buffer, then writes one chunk with transport errors intact.
    ///
    /// Unlike the `std.Io.Writer` path, `error.WouldBlock` reaches the caller
    /// so an application can size the write queue or abort deliberately.
    pub fn write_chunk(self: *JsonStream, bytes: []const u8) !void {
        const sink = self.writer();
        if (sink.end != 0) {
            try self.response.write_chunk(sink.buffered());
            sink.end = 0;
        }
        return self.response.write_chunk(bytes);
    }

    /// Flushes and finishes the chunked response.
    pub fn end(self: *JsonStream) !void {
        try self.flush();
        return self.response.end_chunks();
    }

    const stream_vtable = std.Io.Writer.VTable{ .drain = stream_drain };

    fn stream_drain(
        w: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *JsonStream = @alignCast(@fieldParentPtr("sink", w));
        if (w.end != 0) {
            self.response.write_chunk(w.buffered()) catch return error.WriteFailed;
            w.end = 0;
        }

        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len == 0) continue;
            self.response.write_chunk(slice) catch return error.WriteFailed;
            consumed += slice.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len != 0 and splat != 0) {
            for (0..splat) |_| {
                self.response.write_chunk(pattern) catch return error.WriteFailed;
            }
            consumed += pattern.len * splat;
        }
        return consumed;
    }
};

/// Allocation-free writer for one active text/event-stream response.
pub const ServerSentEvents = struct {
    response: *Response,

    pub fn send_event(self: *ServerSentEvents, event: []const u8, data: []const u8) !void {
        if (std.mem.indexOfAny(u8, event, "\r\n") != null) return error.InvalidEventName;
        if (event.len != 0) {
            try self.response.write_chunk("event: ");
            try self.response.write_chunk(event);
            try self.response.write_chunk("\n");
        }

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
            try self.response.write_chunk("data: ");
            try self.response.write_chunk(line);
            try self.response.write_chunk("\n");
        }
        try self.response.write_chunk("\n");
    }

    pub fn heartbeat(self: *ServerSentEvents) !void {
        return self.response.write_chunk(": keep-alive\n\n");
    }

    pub fn close(self: *ServerSentEvents) !void {
        return self.response.end_chunks();
    }
};

/// Parses a validated `NNN` or `NNN reason` status in the supported range.
pub const status_code = response_fields.status_code;
/// Reports whether a final response status forbids payload bytes.
pub const status_forbids_body = response_fields.status_forbids_body;
/// Validates raw HTTP/1-style response fields without allocating.
pub const valid_headers = response_fields.valid_headers;

/// Finds one case-insensitive field name in raw response fields.
pub fn headers_have_field(headers: []const u8, name: []const u8) bool {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return true;
    }
    return false;
}

/// Finds a case-insensitive token in comma-delimited raw response fields.
pub fn headers_have_token(headers: []const u8, name: []const u8, token: []const u8) bool {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;

        var values = std.mem.splitScalar(u8, line[colon + 1 ..], ',');
        while (values.next()) |value| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t"), token)) return true;
        }
    }
    return false;
}

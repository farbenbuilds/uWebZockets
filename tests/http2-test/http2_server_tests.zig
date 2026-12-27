const loopback = @import("../support/loopback.zig");
const std = @import("std");
const support = @import("test_support");
const counted_request: u64 = @intFromBool(@import("module_options").metrics);
const http2 = support.http2;
const http2_server = support.http2_server;
const hpack = support.http2_hpack;
const Request = support.http_request.Request;
const Response = support.http_response.Response;
const radix = support.radix;
const stream_pattern = @import("../support/stream_pattern.zig");

comptime {
    _ = @import("drain_tests.zig");
}

pub const TestSession = http2_server.server_session(4);
const SingleStreamSession = http2_server.server_session(1);
const test_capacities = TestSession.Capacities{
    .header_block_size = 4096,
    .request_header_size = 4096,
    .body_size = 1024,
};
const single_capacities = SingleStreamSession.Capacities{
    .header_block_size = 4096,
    .request_header_size = 4096,
    .body_size = 1024,
};
const capture_capacities = TestSession.Capacities{
    .header_block_size = 4096,
    .request_header_size = 4096,
    .body_size = 1024,
    .route_param_extra_capacity = 8,
};
const CaptureBundle = TestSession.Bundle(capture_capacities);
pub const TestBundle = TestSession.Bundle(test_capacities);
const SingleBundle = SingleStreamSession.Bundle(single_capacities);

/// Owns one session's carved storage and hands out the bound session value.
const SessionFixture = struct {
    bundle: TestBundle = .{},
    session: TestSession = .{},

    fn init(self: *SessionFixture) !void {
        self.session = try TestSession.init(self.bundle.storage());
    }
};

/// Owns one single-stream session's carved storage.
const SingleFixture = struct {
    bundle: SingleBundle = .{},
    session: SingleStreamSession = .{},

    fn init(self: *SingleFixture) !void {
        self.session = try SingleStreamSession.init(self.bundle.storage());
    }
};

/// Owns a session with per-stream overflow route captures.
const CaptureFixture = struct {
    bundle: CaptureBundle = .{},
    session: TestSession = .{},

    fn init(self: *CaptureFixture) !void {
        self.session = try TestSession.init(self.bundle.storage());
    }
};

const TestState = struct {
    session: *TestSession,
    router_bundle: radix.DefaultBundle = .{},
    router: radix.Router = .{},
    output: [8192]u8 = undefined,
    output_length: usize = 0,
    dispatch_order: [4]u32 = undefined,
    dispatch_count: usize = 0,
    middleware_count: usize = 0,
    async_state: support.http_response.AsyncResponseState = .{},
    pending_response: ?support.http_response.AsyncResponse = null,
    async_stream_id: u32 = 0,
    wake_count: usize = 0,
    saw_dynamic_header: bool = false,

    /// Binds the embedded router storage once the state address is stable.
    fn init_router(self: *TestState) void {
        if (self.router.node_count != 0) return;
        // DefaultBundle capacities are comptime-validated, so init cannot fail.
        self.router = radix.Router.init(self.router_bundle.storage()) catch unreachable;
    }

    fn callbacks(self: *TestState) http2_server.Callbacks {
        return .{
            .context = self,
            .write_fn = write,
            .request_fn = dispatch,
            .stream_closed_fn = stream_closed,
        };
    }

    fn stream_closed(context: *anyopaque, stream_id: u32, _: u16) void {
        const self: *TestState = @ptrCast(@alignCast(context));
        if (self.async_stream_id != stream_id) return;
        if (self.async_state.is_pending()) self.async_state.cancel();
        self.async_stream_id = 0;
    }

    fn write(context: *anyopaque, parts: []const []const u8) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        for (parts) |part| {
            if (part.len > self.output.len - self.output_length) return error.OutputTooSmall;
            @memcpy(self.output[self.output_length .. self.output_length + part.len], part);
            self.output_length += part.len;
        }
    }

    fn dispatch(context: *anyopaque, request: *Request, stream_id: u32) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        self.dispatch_order[self.dispatch_count] = stream_id;
        self.dispatch_count += 1;

        var response = Response{ .target = .{ .http2 = .{
            .context = self,
            .router = &self.router,
            .stream_id = stream_id,
            .end_fn = response_end,
            .begin_fn = response_begin,
            .write_fn = response_write,
            .finish_fn = response_finish,
        } } };
        if (!request.valid_query_content_type()) {
            try response.end("400 Bad Request", "QUERY requires a valid Content-Type");
            return;
        }
        const method = radix.HttpMethod.parse(request.method);
        const route = self.router.match_request(request, method) orelse
            return error.RouteNotFound;
        if (self.router.run_middleware(request, &response) == .stop) return;
        const handler = route.handler orelse return error.RouteNotFound;
        switch (handler) {
            .synchronous => |callback| callback(request, &response),
            .contextual => |binding| binding.callback(binding.context, request, &response),
            .asynchronous => |callback| {
                self.async_stream_id = stream_id;
                const token = self.async_state.arm(.{
                    .context = self,
                    .complete_fn = async_complete,
                    .wake_fn = async_wake,
                });
                callback(request, token);
                return;
            },
            .contextual_async => |binding| {
                self.async_stream_id = stream_id;
                const token = self.async_state.arm(.{
                    .context = self,
                    .complete_fn = async_complete,
                    .wake_fn = async_wake,
                });
                binding.callback(binding.context, request, token);
                return;
            },
            .streaming => return error.StreamingRouteInTest,
        }
        if (!response.is_complete()) return error.IncompleteResponse;
    }

    fn response_end(
        context: *anyopaque,
        stream_id: u32,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        try self.session.send_response(
            stream_id,
            status,
            headers,
            body,
            self.callbacks(),
        );
    }

    fn response_begin(
        context: *anyopaque,
        stream_id: u32,
        status: []const u8,
        headers: []const u8,
    ) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        try self.session.begin_response(stream_id, status, headers, self.callbacks());
    }

    fn response_write(context: *anyopaque, stream_id: u32, bytes: []const u8) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        try self.session.write_response_data(stream_id, bytes, self.callbacks());
    }

    fn response_finish(context: *anyopaque, stream_id: u32) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        try self.session.finish_response(stream_id, self.callbacks());
    }

    fn async_complete(
        context: *anyopaque,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        const self: *TestState = @ptrCast(@alignCast(context));
        try self.session.send_response(
            self.async_stream_id,
            status,
            headers,
            body,
            self.callbacks(),
        );
    }

    fn async_wake(context: *anyopaque) void {
        const self: *TestState = @ptrCast(@alignCast(context));
        self.wake_count += 1;
    }
};

const RefusalState = struct {
    output: [8192]u8 = undefined,
    output_length: usize = 0,
    dispatch_count: usize = 0,
    saw_dynamic_header: bool = false,

    fn callbacks(self: *RefusalState) http2_server.Callbacks {
        return .{
            .context = self,
            .write_fn = write,
            .request_fn = dispatch,
        };
    }

    fn write(context: *anyopaque, parts: []const []const u8) !void {
        const self: *RefusalState = @ptrCast(@alignCast(context));
        for (parts) |part| {
            if (part.len > self.output.len - self.output_length) return error.OutputTooSmall;
            @memcpy(self.output[self.output_length .. self.output_length + part.len], part);
            self.output_length += part.len;
        }
    }

    fn dispatch(context: *anyopaque, request: *Request, _: u32) !void {
        const self: *RefusalState = @ptrCast(@alignCast(context));
        self.dispatch_count += 1;
        const value = request.get_header("x-test") orelse return;
        self.saw_dynamic_header = std.mem.eql(u8, value, "value");
    }
};

const WriteBehavior = enum {
    accept,
    block_data,
    fail_data,
};

pub const FlowState = struct {
    output: [16 * 1024]u8 = undefined,
    output_length: usize = 0,
    dispatch_count: usize = 0,
    data_write_attempts: usize = 0,
    behavior: WriteBehavior = .accept,
    max_frame_payload: usize = http2.maximum_frame_size,
    write_capacity: usize = std.math.maxInt(usize),
    queued_length: usize = 0,
    reset_write_failure: bool = false,
    closed_stream_count: usize = 0,
    last_closed_stream_id: u32 = 0,

    pub fn callbacks(self: *FlowState) http2_server.Callbacks {
        return .{
            .context = self,
            .write_fn = write,
            .request_fn = dispatch,
            .stream_closed_fn = stream_closed,
            .max_frame_payload = self.max_frame_payload,
        };
    }

    fn write(context: *anyopaque, parts: []const []const u8) !void {
        const self: *FlowState = @ptrCast(@alignCast(context));
        if (parts.len == 0 or parts[0].len != 9) return error.InvalidFrame;
        const header = try http2.FrameHeader.parse(parts[0][0..9]);
        if (header.frame_type == @backingInt(http2.FrameType.rst_stream) and
            self.reset_write_failure) return error.TestWriteFailure;
        if ((header.frame_type == @backingInt(http2.FrameType.headers) or
            header.frame_type == @backingInt(http2.FrameType.data)) and
            header.payload_length > self.max_frame_payload)
        {
            return error.WouldBlock;
        }
        if (header.frame_type == @backingInt(http2.FrameType.data)) {
            self.data_write_attempts += 1;
            switch (self.behavior) {
                .accept => {},
                .block_data => return error.WouldBlock,
                .fail_data => return error.TestWriteFailure,
            }
        }

        var total_length: usize = 0;
        for (parts) |part| {
            if (part.len > self.write_capacity -| total_length) return error.WouldBlock;
            total_length += part.len;
        }
        if (total_length > self.write_capacity -| self.queued_length) {
            return error.WouldBlock;
        }
        for (parts) |part| {
            if (part.len > self.output.len - self.output_length) return error.OutputTooSmall;
            @memcpy(self.output[self.output_length .. self.output_length + part.len], part);
            self.output_length += part.len;
        }
        self.queued_length += total_length;
    }

    fn dispatch(context: *anyopaque, _: *Request, _: u32) !void {
        const self: *FlowState = @ptrCast(@alignCast(context));
        self.dispatch_count += 1;
    }

    fn stream_closed(context: *anyopaque, stream_id: u32, _: u16) void {
        const self: *FlowState = @ptrCast(@alignCast(context));
        self.closed_stream_count += 1;
        self.last_closed_stream_id = stream_id;
    }

    fn drain(self: *FlowState) void {
        self.queued_length = 0;
    }
};

/// Opens streams and discards handshake output before queue-pressure assertions.
pub fn prime_flow_streams(session: *TestSession, state: *FlowState, stream_ids: []const u32) !void {
    const headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [256]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var length: usize = http2.client_preface.len;
    try append_frame(&input, &length, .settings, 0, 0, "");
    for (stream_ids) |stream_id| try append_frame(&input, &length, .headers, 0x5, stream_id, &headers);
    try session.receive(input[0..length], state.callbacks());
    state.output_length = 0;
    state.drain();
}

fn append_frame(
    output: []u8,
    offset: *usize,
    frame_type: http2.FrameType,
    flags: u8,
    stream_id: u32,
    payload: []const u8,
) !void {
    if (9 + payload.len > output.len - offset.*) return error.OutputTooSmall;
    var frame_header: [9]u8 = undefined;
    try (http2.FrameHeader{
        .payload_length = @intCast(payload.len),
        .frame_type = @backingInt(frame_type),
        .flags = flags,
        .stream_id = stream_id,
    }).encode(&frame_header);
    @memcpy(output[offset.* .. offset.* + 9], &frame_header);
    offset.* += 9;
    @memcpy(output[offset.* .. offset.* + payload.len], payload);
    offset.* += payload.len;
}

pub fn reset_count(
    output: []const u8,
    stream_id: u32,
    code: http2_server.ErrorCode,
) !usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < output.len) {
        if (output.len - offset < 9) return error.IncompleteFrame;
        const header = try http2.FrameHeader.parse(output[offset..][0..9]);
        const frame_length = 9 + header.payload_length;
        if (frame_length > output.len - offset) return error.IncompleteFrame;
        if (header.frame_type == @backingInt(http2.FrameType.rst_stream) and
            header.stream_id == stream_id)
        {
            if (header.payload_length != 4) return error.InvalidFrameSize;
            const payload = output[offset + 9 ..][0..4];
            if (std.mem.readInt(u32, payload, .big) == @backingInt(code)) count += 1;
        }
        offset += frame_length;
    }
    return count;
}

pub fn frame_count(
    output: []const u8,
    frame_type: http2.FrameType,
    stream_id: u32,
) !usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < output.len) {
        if (output.len - offset < 9) return error.IncompleteFrame;
        const header = try http2.FrameHeader.parse(output[offset..][0..9]);
        const frame_length = 9 + header.payload_length;
        if (frame_length > output.len - offset) return error.IncompleteFrame;
        if (header.frame_type == @backingInt(frame_type) and
            header.stream_id == stream_id)
        {
            count += 1;
        }
        offset += frame_length;
    }
    return count;
}

/// Returns the error code of the first GOAWAY frame, or null when absent.
fn goaway_code(output: []const u8) !?u32 {
    var offset: usize = 0;
    while (offset < output.len) {
        if (output.len - offset < 9) return error.IncompleteFrame;
        const header = try http2.FrameHeader.parse(output[offset..][0..9]);
        const frame_length = 9 + header.payload_length;
        if (frame_length > output.len - offset) return error.IncompleteFrame;
        if (header.frame_type == @backingInt(http2.FrameType.goaway)) {
            if (header.payload_length < 8) return error.InvalidFrameSize;
            return std.mem.readInt(u32, output[offset + 9 + 4 ..][0..4], .big);
        }
        offset += frame_length;
    }
    return null;
}

const DataFrames = struct {
    count: usize = 0,
    bytes_length: usize = 0,
    end_stream_count: usize = 0,
    final_end_stream: bool = false,
    empty_count: usize = 0,
};

fn collect_data_frames(
    output: []const u8,
    stream_id: u32,
    bytes: []u8,
) !DataFrames {
    var result = DataFrames{};
    var offset: usize = 0;
    while (offset < output.len) {
        if (output.len - offset < 9) return error.IncompleteFrame;
        const header = try http2.FrameHeader.parse(output[offset..][0..9]);
        const frame_length = 9 + header.payload_length;
        if (frame_length > output.len - offset) return error.IncompleteFrame;
        if (header.frame_type == @backingInt(http2.FrameType.data) and
            header.stream_id == stream_id)
        {
            if (header.payload_length > bytes.len - result.bytes_length) {
                return error.OutputTooSmall;
            }
            const payload = output[offset + 9 .. offset + frame_length];
            @memcpy(bytes[result.bytes_length .. result.bytes_length + payload.len], payload);
            result.bytes_length += payload.len;
            result.count += 1;
            if (header.payload_length == 0) result.empty_count += 1;
            result.final_end_stream = header.flags & 0x1 != 0;
            if (result.final_end_stream) result.end_stream_count += 1;
        }
        offset += frame_length;
    }
    return result;
}

fn middleware(
    context: *anyopaque,
    _: *Request,
    _: *Response,
) radix.MiddlewareResult {
    const state: *TestState = @ptrCast(@alignCast(context));
    state.middleware_count += 1;
    return .continue_dispatch;
}

fn route_handler(context: *anyopaque, request: *Request, response: *Response) void {
    const state: *TestState = @ptrCast(@alignCast(context));
    _ = state;
    const id = request.get_param("id") orelse {
        response.end("500 Internal Server Error", "missing route parameter") catch
            @panic("test fixture response failed");
        return;
    };
    response.end_with_headers("200 OK", "Content-Type: text/plain\r\n", id) catch
        @panic("test fixture response failed");
}

fn async_route_handler(
    context: *anyopaque,
    _: *Request,
    response: support.http_response.AsyncResponse,
) void {
    const state: *TestState = @ptrCast(@alignCast(context));
    state.pending_response = response;
}

fn trailer_route_handler(
    context: *anyopaque,
    request: *Request,
    response: *Response,
) void {
    const state: *TestState = @ptrCast(@alignCast(context));
    if (request.get_header("x-test")) |value| {
        state.saw_dynamic_header = std.mem.eql(u8, value, "value");
    }
    response.end("200 OK", "ok") catch @panic("test fixture response failed");
}

test "http2 server: interleaved streams dispatch router and encode responses" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    try state.router.use(&state, middleware);
    try state.router.route_context(.get, "/items/:id", &state, route_handler);

    const first_headers = [_]u8{
        0x82, 0x86, 0x04, 0x0a,
        '/',  'i',  't',  'e',
        'm',  's',  '/',  'o',
        'n',  'e',
    };
    const third_headers = [_]u8{
        0x82, 0x86, 0x04, 0x0c,
        '/',  'i',  't',  'e',
        'm',  's',  '/',  't',
        'h',  'r',  'e',  'e',
    };
    var input: [256]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &first_headers);
    try append_frame(&input, &input_length, .headers, 0x4, 3, &third_headers);
    try append_frame(&input, &input_length, .data, 0x1, 3, "body-three");
    try append_frame(&input, &input_length, .data, 0x1, 1, "body-one");

    const callbacks = state.callbacks();
    try session.receive(input[0..7], callbacks);
    try session.receive(input[7..41], callbacks);
    try session.receive(input[41..input_length], callbacks);

    try std.testing.expectEqual(@as(usize, 2), state.dispatch_count);
    try std.testing.expectEqualSlices(u32, &.{ 3, 1 }, state.dispatch_order[0..2]);
    try std.testing.expectEqual(@as(usize, 2), state.middleware_count);
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expect(session.connection.streams.find(3) == null);

    var offset: usize = 0;
    var response_headers: usize = 0;
    var response_data: usize = 0;
    var saw_three = false;
    var saw_one = false;
    while (offset < state.output_length) {
        const header = try http2.FrameHeader.parse(state.output[offset..][0..9]);
        const payload = state.output[offset + 9 .. offset + 9 + header.payload_length];
        if (header.frame_type == @backingInt(http2.FrameType.headers) and
            header.stream_id != 0)
        {
            response_headers += 1;
        }
        if (header.frame_type == @backingInt(http2.FrameType.data)) {
            response_data += 1;
            if (header.stream_id == 3) saw_three = std.mem.eql(u8, payload, "three");
            if (header.stream_id == 1) saw_one = std.mem.eql(u8, payload, "one");
        }
        offset += 9 + header.payload_length;
    }
    try std.testing.expectEqual(@as(usize, 2), response_headers);
    try std.testing.expectEqual(@as(usize, 2), response_data);
    try std.testing.expect(saw_three and saw_one);
}

test "http2 server: invalid QUERY metadata bypasses middleware" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    try state.router.use(&state, middleware);

    const request_headers = [_]u8{
        0x02, 0x05, 'Q',  'U', 'E', 'R',  'Y',
        0x87, 0x01, 0x09, 'l', 'o', 'c',  'a',
        'l',  'h',  'o',  's', 't', 0x04, 0x06,
        '/',  'q',  'u',  'e', 'r', 'y',  0x0f,
        0x10, 0x14, 't',  'e', 'x', 't',  '/',
        'p',  'l',  'a',  'i', 'n', ';',  ' ',
        'c',  'h',  'a',  'r', 's', 'e',  't',
        '=',
    };
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqual(@as(usize, 0), state.middleware_count);
    try std.testing.expect(std.mem.indexOf(
        u8,
        state.output[0..state.output_length],
        "QUERY requires a valid Content-Type",
    ) != null);
}

test "http2 server: trailers preserve HPACK dynamic table synchronization" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    try state.router.route_context(.get, "/trail", &state, trailer_route_handler);

    const request_headers = [_]u8{
        0x82, 0x86, 0x04, 0x06, '/', 't', 'r', 'a', 'i', 'l',
    };
    const trailer = [_]u8{
        0x40, 0x06, 'x', '-', 't', 'e', 's', 't', 0x05, 'v', 'a', 'l', 'u', 'e',
    };
    const dynamic_request_headers = [_]u8{
        0x82, 0x86, 0x04, 0x06, '/', 't', 'r', 'a', 'i', 'l', 0xbe,
    };
    var input: [192]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &request_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 1, &trailer);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &dynamic_request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 2), state.dispatch_count);
    try std.testing.expect(state.saw_dynamic_header);
}

test "http2 server: refused END_HEADERS preserves HPACK dynamic table state" {
    var fixture: SingleFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const active_headers = [_]u8{ 0x82, 0x86, 0x84 };
    const refused_headers = [_]u8{
        0x82, 0x86, 0x84, 0x40, 0x06,
        'x',  '-',  't',  'e',  's',
        't',  0x05, 'v',  'a',  'l',
        'u',  'e',
    };
    var input: [160]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &active_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &refused_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqual(@as(u32, 3), session.connection.highest_peer_stream_id);
    try std.testing.expectEqual(@as(usize, 1), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(
            state.output[0..state.output_length],
            3,
            .refused_stream,
        ),
    );

    var late_headers_frame: [64]u8 = undefined;
    var late_headers_length: usize = 0;
    const late_headers = [_]u8{
        0x40, 0x06, 'x', '-', 'l', 'a', 't', 'e',
        0x05, 'l',  'a', 't', 'e', 'r',
    };
    try append_frame(
        &late_headers_frame,
        &late_headers_length,
        .headers,
        0x5,
        3,
        &late_headers,
    );
    try session.receive(late_headers_frame[0..late_headers_length], state.callbacks());
    try std.testing.expectEqual(@as(usize, 2), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(
            state.output[0..state.output_length],
            3,
            .refused_stream,
        ),
    );

    var follow_up: [64]u8 = undefined;
    var follow_up_length: usize = 0;
    const cancel = [_]u8{ 0, 0, 0, 8 };
    try append_frame(&follow_up, &follow_up_length, .rst_stream, 0, 1, &cancel);
    const indexed_headers = [_]u8{ 0x82, 0x86, 0x84, 0xbf };
    try append_frame(&follow_up, &follow_up_length, .headers, 0x5, 5, &indexed_headers);
    try session.receive(follow_up[0..follow_up_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 2), state.dispatch_count);
    try std.testing.expect(state.saw_dynamic_header);
}

test "http2 server: fragmented refused headers reset only after completion" {
    var fixture: SingleFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const active_headers = [_]u8{ 0x82, 0x86, 0x84 };
    const refused_headers = [_]u8{
        0x82, 0x86, 0x84, 0x40, 0x06,
        'x',  '-',  't',  'e',  's',
        't',  0x05, 'v',  'a',  'l',
        'u',  'e',
    };
    const split = 8;
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &active_headers);
    try append_frame(
        &input,
        &input_length,
        .headers,
        0x1,
        3,
        refused_headers[0..split],
    );
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 0), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 0),
        try reset_count(
            state.output[0..state.output_length],
            3,
            .refused_stream,
        ),
    );

    var continuation: [64]u8 = undefined;
    var continuation_length: usize = 0;
    try append_frame(
        &continuation,
        &continuation_length,
        .continuation,
        0x4,
        3,
        refused_headers[split..],
    );
    try session.receive(continuation[0..continuation_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(
            state.output[0..state.output_length],
            3,
            .refused_stream,
        ),
    );
}

test "http2 server: skipped lower stream id is a connection error" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const active_headers = [_]u8{ 0x82, 0x86, 0x84 };
    const skipped_headers = [_]u8{
        0x40, 0x06, 'x', '-', 't', 'e', 's', 't',
        0x05, 'v',  'a', 'l', 'u', 'e',
    };
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 3, &active_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 1, &skipped_headers);
    try session.receive(input[0..input_length], state.callbacks());

    // h2spec 5.1.1: stream 1 was skipped by opening 3, so HEADERS on it is an
    // unexpected stream identifier; the connection fails before decoding.
    try std.testing.expect(session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqual(
        @as(?u32, @backingInt(http2_server.ErrorCode.protocol_error)),
        try goaway_code(state.output[0..state.output_length]),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        try reset_count(state.output[0..state.output_length], 1, .stream_closed),
    );
}

test "http2 server: previously opened closed stream resets without dropping HPACK state" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const active_headers = [_]u8{ 0x82, 0x86, 0x84 };
    const repeated_headers = [_]u8{
        0x40, 0x06, 'x', '-', 't', 'e', 's', 't',
        0x05, 'v',  'a', 'l', 'u', 'e',
    };
    var input: [160]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 3, &active_headers);
    const cancel = [_]u8{ 0, 0, 0, 8 };
    try append_frame(&input, &input_length, .rst_stream, 0, 3, &cancel);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &repeated_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqual(@as(usize, 1), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 3, .stream_closed),
    );
}

test "http2 server: half-closed fragmented headers reset after completion" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const active_headers = [_]u8{ 0x82, 0x86, 0x84 };
    const closed_headers = [_]u8{
        0x40, 0x06, 'x', '-', 't', 'e', 's', 't',
        0x05, 'v',  'a', 'l', 'u', 'e',
    };
    const split = 7;
    var input: [112]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &active_headers);
    try append_frame(
        &input,
        &input_length,
        .headers,
        0,
        1,
        closed_headers[0..split],
    );
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 0), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 0),
        try reset_count(state.output[0..state.output_length], 1, .stream_closed),
    );

    var continuation: [64]u8 = undefined;
    var continuation_length: usize = 0;
    try append_frame(
        &continuation,
        &continuation_length,
        .continuation,
        0x4,
        1,
        closed_headers[split..],
    );
    try session.receive(continuation[0..continuation_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), session.dynamic_table.?.count());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 1, .stream_closed),
    );
}

test "http2 server: duplicate Host and authority mismatch are stream errors" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();

    const duplicate_host = [_]u8{
        0x82, 0x86, 0x84,
        0x00, 0x04, 'h',
        'o',  's',  't',
        0x0b, 'e',  'x',
        'a',  'm',  'p',
        'l',  'e',  '.',
        'c',  'o',  'm',
        0x00, 0x04, 'h',
        'o',  's',  't',
        0x0b, 'e',  'x',
        'a',  'm',  'p',
        'l',  'e',  '.',
        'c',  'o',  'm',
    };
    const mismatched = [_]u8{
        0x82, 0x86, 0x01, 0x0b,
        'e',  'x',  'a',  'm',
        'p',  'l',  'e',  '.',
        'c',  'o',  'm',  0x84,
        0x00, 0x04, 'h',  'o',
        's',  't',  0x0b, 'e',
        'x',  'a',  'm',  'p',
        'l',  'e',  '.',  'n',
        'e',  't',
    };
    var input: [192]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &duplicate_host);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &mismatched);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 0), state.dispatch_count);
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 1, .protocol_error),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 3, .protocol_error),
    );
}

test "http2 server: regular CONNECT receives an ordinary 501 response" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();

    const connect_headers = [_]u8{
        0x02, 0x07, 'C', 'O', 'N', 'N', 'E', 'C', 'T',
        0x01, 0x0b, 'e', 'x', 'a', 'm', 'p', 'l', 'e',
        '.',  'c',  'o', 'm',
    };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &connect_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 0), state.dispatch_count);
    try std.testing.expectEqual(
        @as(usize, 0),
        try frame_count(state.output[0..state.output_length], .rst_stream, 1),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        try frame_count(state.output[0..state.output_length], .headers, 1),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        state.output[0..state.output_length],
        "CONNECT is not supported",
    ) != null);
}

test "http2 server: rejected CONNECT trailers never dispatch a stale stream" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();

    const connect_headers = [_]u8{
        0x02, 0x07, 'C', 'O', 'N', 'N', 'E', 'C', 'T',
        0x01, 0x0b, 'e', 'x', 'a', 'm', 'p', 'l', 'e',
        '.',  'c',  'o', 'm',
    };
    // Valid trailer fields, but no initial request was ever dispatched.
    const trailer = [_]u8{
        0x40, 0x06, 'x', '-', 't', 'e', 's', 't', 0x05, 'v', 'a', 'l', 'u', 'e',
    };
    var input: [160]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &connect_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 1, &trailer);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 0), state.dispatch_count);
    // The stale-slot path must never emit RST_STREAM on stream 0.
    try std.testing.expectEqual(
        @as(usize, 0),
        try frame_count(state.output[0..state.output_length], .rst_stream, 0),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        try frame_count(state.output[0..state.output_length], .rst_stream, 1),
    );
    try std.testing.expect(session.connection.streams.find(1) == null);
}

test "http2 server: 205 responses reject a body" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectError(
        error.BodyNotAllowed,
        session.send_response(
            1,
            "205 Reset Content",
            "",
            "forbidden",
            state.callbacks(),
        ),
    );
    try session.send_response(1, "205 Reset Content", "", "", state.callbacks());
}

test "http2 server: pending body resumes through partial stream credit" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const zero_window = [_]u8{ 0x00, 0x04, 0, 0, 0, 0 };
    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, &zero_window);
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());
    try session.send_response(1, "200 OK", "", "abcdef", state.callbacks());

    const index = session.connection.streams.find(1) orelse return error.MissingStream;
    try std.testing.expect(session.pending_response_active[index]);
    try std.testing.expectEqual(@as(usize, 0), session.pending_body_offsets[index]);
    try std.testing.expectEqual(
        @as(usize, 0),
        try frame_count(state.output[0..state.output_length], .data, 1),
    );

    var update: [32]u8 = undefined;
    var update_length: usize = 0;
    try append_frame(&update, &update_length, .window_update, 0, 1, &.{ 0, 0, 0, 2 });
    try session.receive(update[0..update_length], state.callbacks());
    try std.testing.expectEqual(@as(usize, 2), session.pending_body_offsets[index]);
    try std.testing.expectEqual(
        @as(usize, 1),
        try frame_count(state.output[0..state.output_length], .data, 1),
    );

    update_length = 0;
    try append_frame(&update, &update_length, .window_update, 0, 1, &.{ 0, 0, 0, 4 });
    try session.receive(update[0..update_length], state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expectEqual(
        @as(usize, 2),
        try frame_count(state.output[0..state.output_length], .data, 1),
    );
}

test "http2 server: connection and stream response credit are independent" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());
    session.connection.connection_send_window = 0;
    try session.send_response(1, "200 OK", "", "abc", state.callbacks());

    const index = session.connection.streams.find(1) orelse return error.MissingStream;
    var update: [32]u8 = undefined;
    var update_length: usize = 0;
    try append_frame(&update, &update_length, .window_update, 0, 1, &.{ 0, 0, 0, 5 });
    try session.receive(update[0..update_length], state.callbacks());
    try std.testing.expectEqual(@as(usize, 0), session.pending_body_offsets[index]);

    update_length = 0;
    try append_frame(&update, &update_length, .window_update, 0, 0, &.{ 0, 0, 0, 2 });
    try session.receive(update[0..update_length], state.callbacks());
    try std.testing.expectEqual(@as(usize, 2), session.pending_body_offsets[index]);

    update_length = 0;
    try append_frame(&update, &update_length, .window_update, 0, 0, &.{ 0, 0, 0, 1 });
    try session.receive(update[0..update_length], state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);
}

test "http2 server: stream capacity refuses the next stream without GOAWAY" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [160]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    for ([_]u32{ 1, 3, 5, 7 }) |stream_id| {
        try append_frame(&input, &input_length, .headers, 0x5, stream_id, &request_headers);
    }
    try session.receive(input[0..input_length], state.callbacks());
    try std.testing.expectEqual(@as(usize, 4), session.connection.streams.active_count);

    input_length = 0;
    try append_frame(&input, &input_length, .headers, 0x5, 9, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    // Capacity exhaustion is stream-scoped: the fifth stream is refused while
    // the connection and its four live streams remain usable.
    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 9, .refused_stream),
    );
    try std.testing.expectEqual(
        @as(?u32, null),
        try goaway_code(state.output[0..state.output_length]),
    );
}

test "http2 server: connection credit stacks above per-stream allowances" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    const first = session.connection.streams.find(1) orelse return error.MissingStream;
    const second = session.connection.streams.find(3) orelse return error.MissingStream;
    session.connection.connection_send_window = 0;
    try session.send_response(1, "200 OK", "", "abc", state.callbacks());
    try session.send_response(3, "200 OK", "", "def", state.callbacks());
    try std.testing.expect(session.pending_response_active[first]);
    try std.testing.expect(session.pending_response_active[second]);

    var update: [32]u8 = undefined;
    var update_length: usize = 0;
    try append_frame(&update, &update_length, .window_update, 0, 0, &.{ 0, 0, 0, 3 });
    try session.receive(update[0..update_length], state.callbacks());

    var first_bytes: [16]u8 = undefined;
    var second_bytes: [16]u8 = undefined;
    const first_frames = try collect_data_frames(
        state.output[0..state.output_length],
        1,
        &first_bytes,
    );
    const second_frames = try collect_data_frames(
        state.output[0..state.output_length],
        3,
        &second_bytes,
    );
    try std.testing.expectEqual(@as(usize, 3), first_frames.bytes_length);
    try std.testing.expectEqual(@as(usize, 0), second_frames.bytes_length);

    update_length = 0;
    try append_frame(&update, &update_length, .window_update, 0, 0, &.{ 0, 0, 0, 3 });
    try session.receive(update[0..update_length], state.callbacks());
    const second_resumed = try collect_data_frames(
        state.output[0..state.output_length],
        3,
        &second_bytes,
    );
    try std.testing.expectEqual(@as(usize, 3), second_resumed.bytes_length);
}

test "http2 server: per-stream credit does not consume another stream's allowance" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    const first = session.connection.streams.find(1) orelse return error.MissingStream;
    session.connection.streams.send_windows[first] = 0;
    try session.send_response(1, "200 OK", "", "abc", state.callbacks());
    try session.send_response(3, "200 OK", "", "def", state.callbacks());
    try std.testing.expect(session.pending_response_active[first]);

    var first_bytes: [16]u8 = undefined;
    var second_bytes: [16]u8 = undefined;
    const blocked = try collect_data_frames(
        state.output[0..state.output_length],
        1,
        &first_bytes,
    );
    const open = try collect_data_frames(
        state.output[0..state.output_length],
        3,
        &second_bytes,
    );
    try std.testing.expectEqual(@as(usize, 0), blocked.bytes_length);
    try std.testing.expectEqual(@as(usize, 3), open.bytes_length);

    var update: [32]u8 = undefined;
    var update_length: usize = 0;
    try append_frame(&update, &update_length, .window_update, 0, 1, &.{ 0, 0, 0, 3 });
    try session.receive(update[0..update_length], state.callbacks());
    const resumed = try collect_data_frames(
        state.output[0..state.output_length],
        1,
        &first_bytes,
    );
    try std.testing.expectEqual(@as(usize, 3), resumed.bytes_length);
}

test "http2 server: blocked and failed DATA writes retain offsets and credit" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    const index = session.connection.streams.find(1) orelse return error.MissingStream;
    const connection_window = session.connection.connection_send_window;
    const stream_window = session.connection.streams.send_windows[index];
    state.behavior = .block_data;
    try session.send_response(1, "200 OK", "", "blocked", state.callbacks());
    try std.testing.expectEqual(@as(usize, 0), session.pending_body_offsets[index]);
    try std.testing.expectEqual(connection_window, session.connection.connection_send_window);
    try std.testing.expectEqual(stream_window, session.connection.streams.send_windows[index]);
    try std.testing.expectEqual(
        @as(usize, 0),
        try frame_count(state.output[0..state.output_length], .data, 1),
    );

    state.behavior = .accept;
    try session.flush_pending(state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expectEqual(
        @as(usize, 1),
        try frame_count(state.output[0..state.output_length], .data, 1),
    );

    var failed_fixture: SessionFixture = .{};
    try failed_fixture.init();
    var failed_session = failed_fixture.session;
    var failed_state = FlowState{};
    try failed_session.receive(input[0..input_length], failed_state.callbacks());
    const failed_index = failed_session.connection.streams.find(1) orelse
        return error.MissingStream;
    const failed_connection_window = failed_session.connection.connection_send_window;
    const failed_stream_window = failed_session.connection.streams.send_windows[failed_index];
    failed_state.behavior = .fail_data;
    try std.testing.expectError(
        error.TestWriteFailure,
        failed_session.send_response(
            1,
            "200 OK",
            "",
            "failed",
            failed_state.callbacks(),
        ),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        failed_session.pending_body_offsets[failed_index],
    );
    try std.testing.expectEqual(
        failed_connection_window,
        failed_session.connection.connection_send_window,
    );
    try std.testing.expectEqual(
        failed_stream_window,
        failed_session.connection.streams.send_windows[failed_index],
    );

    failed_state.behavior = .accept;
    try failed_session.flush_pending(failed_state.callbacks());
    try std.testing.expect(failed_session.connection.streams.find(1) == null);
}

test "http2 server: small transport queues make bounded DATA progress" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    var body: [100]u8 = undefined;
    for (&body, 0..) |*byte, index| byte.* = @intCast('a' + index % 26);
    state.output_length = 0;
    state.write_capacity = 64;
    state.max_frame_payload = 55;
    state.drain();
    try session.send_response(1, "200 OK", "", &body, state.callbacks());

    const index = session.connection.streams.find(1) orelse return error.MissingStream;
    try std.testing.expect(session.pending_response_active[index]);
    try std.testing.expectEqual(@as(usize, 0), session.pending_body_offsets[index]);

    state.drain();
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 55), session.pending_body_offsets[index]);

    state.drain();
    try session.flush_pending(state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expectEqual(
        http2.default_window_size - body.len,
        session.connection.connection_send_window,
    );

    var received: [body.len]u8 = undefined;
    const frames = try collect_data_frames(
        state.output[0..state.output_length],
        1,
        &received,
    );
    try std.testing.expectEqual(@as(usize, 2), frames.count);
    try std.testing.expectEqual(body.len, frames.bytes_length);
    try std.testing.expectEqual(@as(usize, 1), frames.end_stream_count);
    try std.testing.expect(frames.final_end_stream);
    try std.testing.expectEqualSlices(u8, &body, &received);
}

test "http2 server: saturated reset retains one frame ahead of a healthy sibling" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{ 1, 3 });
    state.write_capacity = 64;
    state.queued_length = state.write_capacity;

    try session.reset_stream(1, .internal_error, state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expect(session.connection.streams.find(3) != null);
    try std.testing.expectEqual(@as(usize, 1), state.closed_stream_count);
    try session.send_response(3, "200 OK", "", "healthy", state.callbacks());
    state.queued_length = state.write_capacity - 12;
    try session.flush_pending(state.callbacks());
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 0), state.output_length);

    state.queued_length = state.write_capacity - 13;
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 13), state.output_length);
    try std.testing.expectEqual(@as(usize, 1), try reset_count(state.output[0..state.output_length], 1, .internal_error));
    try std.testing.expectEqual(@as(usize, 0), try frame_count(state.output[0..state.output_length], .headers, 3));
    try std.testing.expect(session.connection.streams.find(3) != null);

    state.drain();
    try session.flush_pending(state.callbacks());
    var body: [32]u8 = undefined;
    const sibling = try collect_data_frames(state.output[0..state.output_length], 3, &body);
    try std.testing.expectEqualStrings("healthy", body[0..sibling.bytes_length]);
    try std.testing.expectEqual(@as(usize, 1), sibling.end_stream_count);
    try std.testing.expectEqual(@as(usize, 2), state.closed_stream_count);
    try std.testing.expect(!session.is_closed());
    const length = state.output_length;
    state.drain();
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(length, state.output_length);
}

test "http2 server: pending reset gates smaller application HEADERS and DATA" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{ 1, 3, 5 });
    try session.begin_response(5, "200 OK", "", state.callbacks());
    state.output_length = 0;
    state.write_capacity = 64;
    state.queued_length = state.write_capacity;
    try session.reset_stream(1, .internal_error, state.callbacks());
    state.queued_length = state.write_capacity - 12;

    try std.testing.expectError(error.WouldBlock, session.begin_response(3, "200 OK", "", state.callbacks()));
    const credit = session.connection.connection_send_window;
    try std.testing.expectError(error.WouldBlock, session.write_response_data(5, "x", state.callbacks()));
    try std.testing.expectEqual(credit, session.connection.connection_send_window);
    try std.testing.expectEqual(@as(usize, 0), state.output_length);

    state.drain();
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 13), state.output_length);
    state.drain();
    try session.begin_response(3, "200 OK", "", state.callbacks());
    try session.write_response_data(3, "healthy", state.callbacks());
    try session.finish_response(3, state.callbacks());
    try session.write_response_data(5, "x", state.callbacks());
    try session.finish_response(5, state.callbacks());
    try std.testing.expectEqual(@as(usize, 3), state.closed_stream_count);
    try std.testing.expectEqual(@as(usize, 1), try reset_count(state.output[0..state.output_length], 1, .internal_error));
    var body: [32]u8 = undefined;
    const sibling = try collect_data_frames(state.output[0..state.output_length], 3, &body);
    try std.testing.expectEqualStrings("healthy", body[0..sibling.bytes_length]);
    try std.testing.expectEqual(@as(usize, 1), sibling.end_stream_count);
}

test "http2 server: pending reset keeps its ID across slot reuse and duplicates" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{ 1, 3 });
    const old_index = session.connection.streams.find(1).?;
    state.write_capacity = 64;
    state.queued_length = state.write_capacity;
    try session.reset_stream(1, .internal_error, state.callbacks());

    const headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [64]u8 = undefined;
    var length: usize = 0;
    try append_frame(&input, &length, .headers, 0x5, 5, &headers);
    const self_dependency = [_]u8{ 0, 0, 0, 1, 16 };
    try append_frame(&input, &length, .priority, 0, 1, &self_dependency);
    try session.receive(input[0..length], state.callbacks());
    try std.testing.expectEqual(old_index, session.connection.streams.find(5).?);
    try std.testing.expectEqual(@as(usize, 1), state.closed_stream_count);
    try std.testing.expectEqual(@as(u32, 1), state.last_closed_stream_id);
    state.drain();
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 13), state.output_length);
    try std.testing.expectEqual(@as(usize, 1), try reset_count(state.output[0..state.output_length], 1, .internal_error));
    try std.testing.expectEqual(@as(usize, 0), try frame_count(state.output[0..state.output_length], .rst_stream, 5));
    try std.testing.expectEqual(old_index, session.connection.streams.find(5).?);
}

test "http2 server: reset FIFO refuses bounded exhaustion and recovers in order" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{ 1, 3, 5, 7 });
    state.write_capacity = 64;
    state.queued_length = state.write_capacity;
    for ([_]u32{ 1, 3, 5, 7 }) |stream_id| try session.reset_stream(stream_id, .cancel, state.callbacks());
    const headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [32]u8 = undefined;
    var length: usize = 0;
    try append_frame(&input, &length, .headers, 0x5, 9, &headers);
    try session.receive(input[0..length], state.callbacks());

    try std.testing.expectError(error.PendingResetCapacityReached, session.reset_stream(9, .cancel, state.callbacks()));
    try std.testing.expect(session.connection.streams.find(9) != null);
    try std.testing.expectEqual(@as(usize, 4), state.closed_stream_count);
    state.queued_length = state.write_capacity - 13;
    try session.reset_stream(9, .cancel, state.callbacks());
    try std.testing.expect(session.connection.streams.find(9) == null);
    try std.testing.expectEqual(@as(usize, 5), state.closed_stream_count);
    for (0..4) |_| {
        state.queued_length = state.write_capacity - 13;
        try session.flush_pending(state.callbacks());
    }
    try std.testing.expectEqual(@as(usize, 5 * 13), state.output_length);
    for ([_]u32{ 1, 3, 5, 7, 9 }, 0..) |stream_id, index| {
        const header = try http2.FrameHeader.parse(state.output[index * 13 ..][0..9]);
        try std.testing.expectEqual(stream_id, header.stream_id);
        try std.testing.expectEqual(@as(usize, 1), try reset_count(state.output[0..state.output_length], stream_id, .cancel));
    }
    try std.testing.expect(!session.is_closed());
}

test "http2 server: reset write faults propagate without losing accepted intent" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{1});
    state.reset_write_failure = true;
    try std.testing.expectError(error.TestWriteFailure, session.reset_stream(1, .cancel, state.callbacks()));
    try std.testing.expectEqual(@as(usize, 0), state.output_length);
    try std.testing.expectEqual(@as(usize, 1), state.closed_stream_count);
    state.reset_write_failure = false;
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 1), try reset_count(state.output[0..state.output_length], 1, .cancel));
    try std.testing.expectEqual(@as(usize, 1), state.closed_stream_count);
}

test "http2 server: permanently oversized reset refuses before stream mutation" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{1});
    state.max_frame_payload = 3;
    try std.testing.expectError(error.ResetFrameTooLarge, session.reset_stream(1, .cancel, state.callbacks()));
    try std.testing.expect(session.connection.streams.find(1) != null);
    try std.testing.expectEqual(@as(usize, 0), state.closed_stream_count);
    try std.testing.expectEqual(@as(usize, 0), state.output_length);
    state.max_frame_payload = 4;
    try session.reset_stream(1, .cancel, state.callbacks());
    try std.testing.expectEqual(@as(usize, 1), try reset_count(state.output[0..state.output_length], 1, .cancel));
}

test "http2 server: session reset discards pending reset intents" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{1});
    state.write_capacity = 64;
    state.queued_length = state.write_capacity;
    try session.reset_stream(1, .cancel, state.callbacks());
    try session.reset();
    state.drain();
    try session.flush_pending(state.callbacks());
    try std.testing.expectEqual(@as(usize, 0), state.output_length);
    try std.testing.expectEqual(@as(usize, 1), state.closed_stream_count);
}

test "http2 server: oversized response HEADERS fail before state commit" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    const index = session.connection.streams.find(1) orelse return error.MissingStream;
    state.output_length = 0;
    state.max_frame_payload = 0;
    try std.testing.expectError(
        error.ResponseHeadersTooLarge,
        session.begin_response(1, "200 OK", "", state.callbacks()),
    );
    try std.testing.expect(!session.response_started[index]);
    try std.testing.expect(!session.pending_response_active[index]);
    try std.testing.expectEqual(@as(usize, 0), state.output_length);

    state.max_frame_payload = http2.maximum_frame_size;
    try session.send_response(1, "200 OK", "", "", state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expectEqual(
        @as(usize, 1),
        try frame_count(state.output[0..state.output_length], .headers, 1),
    );
}

test "http2 server: streaming DATA retry precedes END_STREAM" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};

    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());
    try session.begin_response(1, "200 OK", "", state.callbacks());

    const index = session.connection.streams.find(1) orelse return error.MissingStream;
    const connection_window = session.connection.connection_send_window;
    const stream_window = session.connection.streams.send_windows[index];
    state.output_length = 0;
    state.data_write_attempts = 0;
    session.connection.peer_settings.max_frame_size = 4;
    try std.testing.expectError(
        error.ResponseDataTooLarge,
        session.write_response_data(1, "abcdef", state.callbacks()),
    );
    try std.testing.expect(session.stream_write_retry_required[index]);
    try std.testing.expectEqual(@as(usize, 0), state.data_write_attempts);
    try std.testing.expectEqual(connection_window, session.connection.connection_send_window);
    try std.testing.expectEqual(stream_window, session.connection.streams.send_windows[index]);
    try std.testing.expectError(
        error.ResponseWritePending,
        session.finish_response(1, state.callbacks()),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        try frame_count(state.output[0..state.output_length], .data, 1),
    );

    session.connection.peer_settings.max_frame_size = http2.default_max_frame_size;
    try session.write_response_data(1, "abcdef", state.callbacks());
    state.behavior = .block_data;
    try session.finish_response(1, state.callbacks());
    try std.testing.expect(session.pending_stream_end[index]);
    try std.testing.expect(session.connection.streams.find(1) != null);

    state.behavior = .accept;
    try session.flush_pending(state.callbacks());
    try std.testing.expect(session.connection.streams.find(1) == null);

    var received: [6]u8 = undefined;
    const frames = try collect_data_frames(
        state.output[0..state.output_length],
        1,
        &received,
    );
    try std.testing.expectEqual(@as(usize, 2), frames.count);
    try std.testing.expectEqual(@as(usize, 6), frames.bytes_length);
    try std.testing.expectEqual(@as(usize, 1), frames.end_stream_count);
    try std.testing.expect(frames.final_end_stream);
    try std.testing.expectEqualStrings("abcdef", &received);
}

test "http2 server: first peer frame must be non-ack settings" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    var input: [64]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .ping, 0, 0, "12345678");
    try session.receive(input[0..input_length], state.callbacks());
    try std.testing.expect(session.is_closed());

    const settings = try http2.FrameHeader.parse(state.output[0..9]);
    try std.testing.expectEqual(@backingInt(http2.FrameType.settings), settings.frame_type);
    var setting_offset: usize = 9;
    var found_connect_protocol = false;
    while (setting_offset < 9 + settings.payload_length) : (setting_offset += 6) {
        const id = std.mem.readInt(u16, state.output[setting_offset..][0..2], .big);
        if (id == 0x8) {
            found_connect_protocol = true;
            try std.testing.expectEqual(
                @as(u32, 1),
                std.mem.readInt(u32, state.output[setting_offset + 2 ..][0..4], .big),
            );
        }
    }
    try std.testing.expect(found_connect_protocol);
    const goaway_offset = 9 + settings.payload_length;
    const goaway = try http2.FrameHeader.parse(state.output[goaway_offset..][0..9]);
    try std.testing.expectEqual(@backingInt(http2.FrameType.goaway), goaway.frame_type);
    const code_offset = goaway_offset + 9 + 4;
    try std.testing.expectEqual(
        @backingInt(http2_server.ErrorCode.protocol_error),
        std.mem.readInt(u32, state.output[code_offset..][0..4], .big),
    );
}

test "http2 server: deferred response token retains one stream only" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    try state.router.route_async_context(.get, "/async", &state, async_route_handler);

    const headers = [_]u8{
        0x82, 0x86, 0x04, 0x06, '/', 'a', 's', 'y', 'n', 'c',
    };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &headers);
    try session.receive(input[0..input_length], state.callbacks());

    const token = state.pending_response orelse return error.MissingAsyncToken;
    try std.testing.expect(token.is_pending());
    try std.testing.expect(session.connection.streams.find(1) != null);
    try std.testing.expectError(
        error.InvalidHeaders,
        session.send_response(
            1,
            "200 OK",
            "Content-Length: 9\r\n",
            "later",
            state.callbacks(),
        ),
    );
    try std.testing.expectError(
        error.InvalidHeaders,
        session.send_response(
            1,
            "200 OK",
            "Content-Length: 5\r\nContent-Length: 5\r\n",
            "later",
            state.callbacks(),
        ),
    );
    try std.testing.expectError(
        error.InvalidHeaders,
        session.send_response(
            1,
            "200 OK",
            "Connection: close\r\n",
            "",
            state.callbacks(),
        ),
    );
    try std.testing.expectError(
        error.InvalidHeaders,
        token.complete_with_headers("200 OK", "Content-Length: 5\r\n", "later"),
    );
    try std.testing.expect(token.is_pending());
    try std.testing.expect(session.connection.streams.find(1) != null);
    try std.testing.expectEqual(@as(usize, 0), state.wake_count);
    try token.complete("200 OK", "later");
    try std.testing.expect(session.connection.streams.find(1) == null);
    try std.testing.expectEqual(@as(usize, 1), state.wake_count);
    try std.testing.expectError(
        error.AsyncResponseAlreadyCompleted,
        token.complete("200 OK", "again"),
    );
}

test "http2 graceful drain preserves the original async response token" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    const session = &fixture.session;
    var state = TestState{ .session = session };
    state.init_router();
    try state.router.route_async_context(.get, "/async", &state, async_route_handler);
    const callbacks = state.callbacks();
    const headers = "\x82\x86\x04\x06/async";
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(session, callbacks, .settings, 0, 0, "");
    try profile_receive_frame(session, callbacks, .headers, 5, 1, headers);
    const token = state.pending_response orelse return error.MissingAsyncToken;
    try session.begin_drain(callbacks);
    try profile_receive_frame(session, callbacks, .headers, 5, 3, headers);
    try std.testing.expectEqual(1, state.dispatch_count);
    try std.testing.expect(token.is_pending());
    try std.testing.expect(!session.drain_complete());
    try token.complete("200 OK", "later");
    try std.testing.expectEqual(1, state.wake_count);
    try std.testing.expect(session.drain_complete());
}

test "http2 server: peer reset expires a retained async response" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    try state.router.route_async_context(.get, "/async", &state, async_route_handler);

    const headers = [_]u8{
        0x82, 0x86, 0x04, 0x06, '/', 'a', 's', 'y', 'n', 'c',
    };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &headers);
    try session.receive(input[0..input_length], state.callbacks());
    const token = state.pending_response orelse return error.MissingAsyncToken;

    var reset: [16]u8 = undefined;
    var reset_length: usize = 0;
    const cancel = [_]u8{ 0, 0, 0, 8 };
    try append_frame(&reset, &reset_length, .rst_stream, 0, 1, &cancel);
    try session.receive(reset[0..reset_length], state.callbacks());
    try std.testing.expectError(
        error.AsyncResponseExpired,
        token.complete("200 OK", "too late"),
    );
}

test "http2 server: content length is unique numeric and exact" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();

    const length_five = [_]u8{ 0x82, 0x86, 0x84, 0x0f, 0x0d, 0x01, '5' };
    const duplicate = [_]u8{
        0x82, 0x86, 0x84,
        0x0f, 0x0d, 0x01,
        '0',  0x0f, 0x0d,
        0x01, '0',
    };
    const non_numeric = [_]u8{ 0x82, 0x86, 0x84, 0x0f, 0x0d, 0x01, 'x' };
    var input: [192]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &length_five);
    try append_frame(&input, &input_length, .data, 0x1, 1, "four");
    try append_frame(&input, &input_length, .headers, 0x5, 3, &duplicate);
    try append_frame(&input, &input_length, .headers, 0x5, 5, &non_numeric);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 0), state.dispatch_count);
    var output_offset: usize = 0;
    var reset_frame_count: usize = 0;
    while (output_offset < state.output_length) {
        const header = try http2.FrameHeader.parse(state.output[output_offset..][0..9]);
        if (header.frame_type == @backingInt(http2.FrameType.rst_stream)) {
            reset_frame_count += 1;
        }
        output_offset += 9 + header.payload_length;
    }
    try std.testing.expectEqual(@as(usize, 3), reset_frame_count);
}

test "http2 server: configured body limit rejects oversized content length" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    session.request_body_limit = 4;
    var state = TestState{ .session = &session };
    state.init_router();

    const length_five = [_]u8{ 0x82, 0x86, 0x84, 0x0f, 0x0d, 0x01, '5' };
    var input: [96]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &length_five);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 0), state.dispatch_count);
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 1, .enhance_your_calm),
    );
}

test "http2 server: configured body limit bounds streaming bodies" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    session.request_body_limit = 3;
    var state = TestState{ .session = &session };
    state.init_router();

    const headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &headers);
    try append_frame(&input, &input_length, .data, 0x0, 1, "ab");
    try append_frame(&input, &input_length, .data, 0x1, 1, "cd");
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 0), state.dispatch_count);
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 1, .enhance_your_calm),
    );
}

test "http2 server: extended CONNECT with :protocol websocket dispatches to handler" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    try state.router.route_context(.connect, "/ws", &state, route_handler);

    const connect_ws_headers = [_]u8{
        0x02, 0x07, 'C',  'O',  'N', 'N',  'E',  'C', 'T',
        0x87, 0x01, 0x0b, 'e',  'x', 'a',  'm',  'p', 'l',
        'e',  '.',  'c',  'o',  'm', 0x04, 0x03, '/', 'w',
        's',  0x00, 0x09, ':',  'p', 'r',  'o',  't', 'o',
        'c',  'o',  'l',  0x09, 'w', 'e',  'b',  's', 'o',
        'c',  'k',  'e',  't',
    };

    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &connect_ws_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqualStrings("websocket", session.requests[0].protocol);
    try std.testing.expectEqualStrings("/ws", session.requests[0].path);
    try std.testing.expectEqualStrings("CONNECT", session.requests[0].method);
}

test "http2 server: TRACE reaches the registered handler" {
    const Capture = struct {
        method: [8]u8 = undefined,
        method_len: usize = 0,
        path: [32]u8 = undefined,
        path_len: usize = 0,

        fn handle(context: *anyopaque, request: *Request, response: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.method_len = @min(request.method.len, self.method.len);
            @memcpy(self.method[0..self.method_len], request.method[0..self.method_len]);
            self.path_len = @min(request.path.len, self.path.len);
            @memcpy(self.path[0..self.path_len], request.path[0..self.path_len]);
            response.end("200 OK", "ok") catch {};
        }
    };

    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = TestState{ .session = &session };
    state.init_router();
    var capture = Capture{};
    try state.router.route_context(.trace, "/probe", &capture, Capture.handle);

    var block: [160]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "TRACE");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/probe");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");

    var input: [256]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, block[0..block_length]);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqualStrings("TRACE", capture.method[0..capture.method_len]);
    try std.testing.expectEqualStrings("/probe", capture.path[0..capture.path_len]);
}

test "http2 server: extended CONNECT data requires an accepted tunnel" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    const connect_ws_headers = [_]u8{
        0x02, 0x07, 'C',  'O',  'N', 'N',  'E',  'C', 'T',
        0x87, 0x01, 0x0b, 'e',  'x', 'a',  'm',  'p', 'l',
        'e',  '.',  'c',  'o',  'm', 0x04, 0x03, '/', 'w',
        's',  0x00, 0x09, ':',  'p', 'r',  'o',  't', 'o',
        'c',  'o',  'l',  0x09, 'w', 'e',  'b',  's', 'o',
        'c',  'k',  'e',  't',
    };

    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, &connect_ws_headers);
    try session.receive(input[0..input_length], state.callbacks());

    var data_frame: [16]u8 = undefined;
    var data_length: usize = 0;
    try append_frame(&data_frame, &data_length, .data, 0, 1, "frame");
    try session.receive(data_frame[0..data_length], state.callbacks());

    var output_offset: usize = 0;
    var reset_seen = false;
    while (output_offset < state.output_length) {
        const header = try http2.FrameHeader.parse(state.output[output_offset..][0..9]);
        if (header.frame_type == @backingInt(http2.FrameType.rst_stream)) {
            reset_seen = true;
        }
        output_offset += 9 + header.payload_length;
    }
    try std.testing.expect(reset_seen);
}

test "tls: ALPN prefers h2 and falls back to http 1.1" {
    try std.testing.expectEqual(
        support.tls.ApplicationProtocol.http2,
        support.tls.select_http_protocol("\x08http/1.1\x02h2").?,
    );
    try std.testing.expectEqual(
        support.tls.ApplicationProtocol.http1,
        support.tls.select_http_protocol("\x08http/1.1").?,
    );
    try std.testing.expect(support.tls.select_http_protocol("\x03h2") == null);
}

/// Terminal callback behavior exercised by producer lifecycle tests.
const StreamCompletionMode = enum { done, done_without_end, pending_after_end };

/// Drain-driven producer whose chunk schedule is controlled by the test.
const StreamProducerState = struct {
    chunk: [8192]u8 = undefined,
    chunk_length: usize = 64,
    remaining_chunks: usize = 0,
    pending_once: bool = false,
    stall: bool = false,
    fail_immediately: bool = false,
    calls: usize = 0,
    would_block_count: usize = 0,
    saw_non_would_block: bool = false,
    begin_error: ?anyerror = null,
    begin_complete: bool = false,
    completion_mode: StreamCompletionMode = .done,

    fn produce(
        context: *anyopaque,
        response: *Response,
    ) anyerror!support.http_response.StreamStatus {
        const self: *StreamProducerState = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.fail_immediately) return error.ProducerFailure;
        if (self.stall) return .pending;
        if (self.pending_once) {
            self.pending_once = false;
            self.write_next(response) catch |err| return self.on_backpressure(err);
            return .pending;
        }
        while (self.remaining_chunks != 0) {
            self.write_next(response) catch |err| return self.on_backpressure(err);
        }
        if (self.completion_mode == .done_without_end) return .done;
        response.end_chunks() catch |err| return self.on_backpressure(err);
        if (self.completion_mode == .pending_after_end) return .pending;
        return .done;
    }

    /// Records why the producer parked; only `WouldBlock` is recoverable.
    fn on_backpressure(
        self: *StreamProducerState,
        err: anyerror,
    ) anyerror!support.http_response.StreamStatus {
        if (err == error.WouldBlock) {
            self.would_block_count += 1;
            return .pending;
        }
        self.saw_non_would_block = true;
        return err;
    }

    fn write_next(self: *StreamProducerState, response: *Response) !void {
        @memset(&self.chunk, 'a');
        try response.write_chunk(self.chunk[0..self.chunk_length]);
        self.remaining_chunks -= 1;
    }
};

fn stream_route_handler(context: *anyopaque, _: *Request, response: *Response) void {
    const producer: *StreamProducerState = @ptrCast(@alignCast(context));
    response.begin_stream("200 OK", "", producer, StreamProducerState.produce) catch |err| {
        producer.begin_error = err;
    };
    producer.begin_complete = response.is_complete();
}

/// Connection with no live socket whose write ring is the only output sink.
fn producer_connection(ring: []u8, router: *const radix.Router) support.tcp.TcpConnection {
    return .{
        .socket = undefined,
        .router = router,
        .write_queue = ring,
        .is_writing = true,
    };
}

fn producer_request_headers() [11]u8 {
    return .{ 0x82, 0x86, 0x04, 0x07, '/', 's', 't', 'r', 'e', 'a', 'm' };
}

test "http2: producer that fits the write ring completes synchronously" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 1 };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expectEqual(@as(usize, 1), producer.calls);
    try std.testing.expectEqual(@as(usize, 0), producer.remaining_chunks);
    try std.testing.expect(conn.h2.connection.streams.find(1) == null);

    var body: [128]u8 = undefined;
    const frames = try collect_data_frames(ring[0..conn.write_len], 1, &body);
    try std.testing.expectEqual(@as(usize, 64), frames.bytes_length);
    try std.testing.expectEqual(@as(usize, 1), frames.end_stream_count);
    try std.testing.expect(frames.final_end_stream);
}

test "http2: begin_stream fails closed without an arm callback" {
    var context: u8 = 0;
    var response = Response{ .target = .{ .http2 = .{
        .context = &context,
        .router = &context,
        .stream_id = 1,
        .end_fn = undefined,
        .begin_fn = undefined,
        .write_fn = undefined,
        .finish_fn = undefined,
    } } };
    try std.testing.expectError(
        error.ProducerStreamingUnsupported,
        response.begin_stream("200 OK", "", &context, undefined),
    );
    try std.testing.expect(!response.is_started());
}

test "http2: producer resumes when the write ring drains" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 32 };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expect(producer.remaining_chunks != 0);
    try std.testing.expect(conn.h2_stream_producers[0] != null);

    var first_body: [2048]u8 = undefined;
    const first = try collect_data_frames(ring[0..conn.write_len], 1, &first_body);
    try std.testing.expectEqual(@as(usize, 0), first.end_stream_count);

    var total_body: usize = first.bytes_length;
    var iterations: usize = 0;
    while (conn.h2_stream_producers[0] != null and iterations < 64) : (iterations += 1) {
        conn.write_len = 0;
        conn.write_head = 0;
        conn.pump_http2_streams();
        var drained_body: [2048]u8 = undefined;
        const drained = try collect_data_frames(ring[0..conn.write_len], 1, &drained_body);
        total_body += drained.bytes_length;
    }

    try std.testing.expectEqual(@as(usize, 32 * 64), total_body);
    try std.testing.expectEqual(@as(usize, 0), producer.remaining_chunks);
    try std.testing.expect(conn.h2_stream_producers[0] == null);
    try std.testing.expect(conn.h2.connection.streams.find(1) == null);
}

test "http2: producer failure resets the stream and clears the slot" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .fail_immediately = true };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expectEqual(@as(usize, 1), producer.calls);
    try std.testing.expect(conn.h2_stream_producers[0] == null);
    try std.testing.expect(!conn.closing);
    try std.testing.expect(conn.h2.connection.streams.find(1) == null);
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(ring[0..conn.write_len], 1, .internal_error),
    );
}

/// Exercises repeated producer aborts with a native socket for the failure path.
fn expect_idempotent_producer_abort(saturate: bool) !void {
    const Producer = struct {
        connection: *support.tcp.TcpConnection,
        saturate: bool,
        calls: usize = 0,
        stream_index: ?u16 = null,
        begin_error: ?anyerror = null,

        fn produce(context: *anyopaque, response: *Response) anyerror!support.http_response.StreamStatus {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.stream_index = self.connection.h2.connection.streams.find(3);
            if (self.saturate) {
                const available = self.connection.write_queue.len - self.connection.write_len;
                if (available <= 9) return error.TestQueueTooSmall;
                var body: [1024]u8 = undefined;
                @memset(body[0 .. available - 9], 'x');
                try response.write_chunk(body[0 .. available - 9]);
            }
            response.end_best_effort("500 Internal Server Error", "");
            return .done;
        }

        fn handle(context: *anyopaque, _: *Request, response: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            response.begin_stream("200 OK", "", self, produce) catch |err| {
                self.begin_error = err;
            };
        }
    };

    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var event_loop = try support.loop.init();
    defer support.loop.deinit(&event_loop);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const windows = @import("builtin").os.tag == .windows;
    const sockets = if (windows) try loopback.pair() else {};
    defer if (windows) loopback.close(sockets.client);
    var ring: [1024]u8 = undefined;
    var conn = support.tcp.TcpConnection{
        .socket = if (windows) @import("xev").TCP.initFd(sockets.peer) else try @import("xev").TCP.init(address),
        .io = std.testing.io,
        .router = &router,
        .write_queue = &ring,
    };
    conn.loop = event_loop.get_xev_loop();
    defer {
        support.tcp.close_connection(&conn);
        event_loop.xev_loop.run(.until_done) catch @panic("producer abort close did not drain");
    }
    if (windows) {
        const c = @import("c");
        var remote: c.sockaddr_in = undefined;
        var size: c_int = @sizeOf(c.sockaddr_in);
        try std.testing.expectEqual(@as(c_int, 0), c.getpeername(@intFromPtr(@import("xev").tcp_fd(conn.socket)), @ptrCast(&remote), &size));
    }
    // Keep output queued until the test explicitly drives the event loop.
    conn.begin_write_batch();
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());
    var healthy = StreamProducerState{ .stall = true };
    var producer = Producer{ .connection = &conn, .saturate = saturate };
    try router.route_context(.get, "/healthy", &healthy, stream_route_handler);
    try router.route_context(.get, "/stream", &producer, Producer.handle);
    const healthy_headers = [_]u8{ 0x82, 0x86, 0x04, 0x08, '/', 'h', 'e', 'a', 'l', 't', 'h', 'y' };
    const bad_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &healthy_headers);
    try append_frame(&input, &input_length, .headers, 0x5, 3, &bad_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    if (saturate) try std.testing.expectEqual(ring.len, conn.write_len);
    try std.testing.expect(!conn.closing);
    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expect(conn.h2.connection.streams.find(3) == null);
    try std.testing.expect(conn.h2_stream_producers[producer.stream_index.?] == null);
    try std.testing.expectEqual(@as(u16, 0), conn.h2_response_status[producer.stream_index.?]);
    try std.testing.expect(conn.h2.connection.streams.find(1) != null);
    try std.testing.expectError(error.StreamClosed, conn.h2.reset_stream(3, .internal_error, conn.http2_callbacks()));
    const initial_resets = try reset_count(ring[0..conn.write_len], 3, .internal_error);
    try std.testing.expectEqual(@as(usize, if (saturate) 0 else 1), initial_resets);

    conn.write_len = 0;
    conn.write_head = 0;
    try conn.h2.flush_pending(conn.http2_callbacks());
    const reset_length = conn.write_len;
    try conn.h2.flush_pending(conn.http2_callbacks());
    conn.pump_http2_streams();
    try std.testing.expectEqual(reset_length, conn.write_len);
    try std.testing.expectEqual(@as(usize, 1), producer.calls);
    try std.testing.expect(conn.h2.connection.streams.find(1) != null);

    healthy.stall = false;
    healthy.remaining_chunks = 1;
    conn.pump_http2_streams();
    var body: [128]u8 = undefined;
    const sibling = try collect_data_frames(ring[0..conn.write_len], 1, &body);
    try std.testing.expectEqual(@as(usize, 64), sibling.bytes_length);
    try std.testing.expectEqual(@as(usize, 1), sibling.end_stream_count);
    try std.testing.expectEqual(@as(usize, 1), initial_resets + try reset_count(ring[0..conn.write_len], 3, .internal_error));
    try std.testing.expectEqual(@as(usize, 1), producer.calls);
    try std.testing.expect(!conn.closing);
}

test "http2: producer best-effort abort preserves a healthy sibling" {
    try expect_idempotent_producer_abort(false);
}

test "http2: saturated producer best-effort abort retains exactly one reset" {
    try expect_idempotent_producer_abort(true);
}

test "http2: producer completion without end_chunks resets only its stream" {
    const Healthy = struct {
        fn handle(_: *Request, response: *Response) void {
            response.end("200 OK", "healthy") catch @panic("healthy response failed");
        }
    };

    for ([_]bool{ false, true }) |pending_first| {
        var bundle = radix.DefaultBundle{};
        var router = try radix.Router.init(bundle.storage());
        var producer = StreamProducerState{
            .remaining_chunks = 1,
            .pending_once = pending_first,
            .completion_mode = .done_without_end,
        };
        try router.route_context(.get, "/stream", &producer, stream_route_handler);
        try router.get("/healthy", Healthy.handle);
        var ring: [1024]u8 = undefined;
        var conn = producer_connection(&ring, &router);
        var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
        conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

        const request_headers = producer_request_headers();
        const healthy_headers = [_]u8{ 0x82, 0x86, 0x04, 0x08, '/', 'h', 'e', 'a', 'l', 't', 'h', 'y' };
        var input: [128]u8 = undefined;
        @memcpy(input[0..http2.client_preface.len], http2.client_preface);
        var input_length: usize = http2.client_preface.len;
        try append_frame(&input, &input_length, .settings, 0, 0, "");
        try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
        try append_frame(&input, &input_length, .headers, 0x5, 3, &healthy_headers);
        try conn.h2.receive(input[0..input_length], conn.http2_callbacks());
        if (pending_first) conn.pump_http2_streams();

        try std.testing.expect(conn.h2.connection.streams.find(1) == null);
        try std.testing.expect(!conn.closing);
        try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
        try std.testing.expectEqual(@as(usize, 1), try reset_count(ring[0..conn.write_len], 1, .internal_error));
        try std.testing.expectEqual(@as(usize, 0), try frame_count(ring[0..conn.write_len], .rst_stream, 3));
        var body: [32]u8 = undefined;
        const healthy = try collect_data_frames(ring[0..conn.write_len], 3, &body);
        try std.testing.expectEqualStrings("healthy", body[0..healthy.bytes_length]);
        try std.testing.expectEqual(@as(usize, 1), healthy.end_stream_count);
        for (conn.h2_stream_producers) |armed| try std.testing.expect(armed == null);
        const calls = producer.calls;
        const length = conn.write_len;
        conn.pump_http2_streams();
        try std.testing.expectEqual(calls, producer.calls);
        try std.testing.expectEqual(length, conn.write_len);
    }
}

test "http2: end_chunks disarms a producer returning pending" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{
        .remaining_chunks = 1,
        .completion_mode = .pending_after_end,
    };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);
    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expect(producer.begin_complete);
    try std.testing.expect(conn.h2.connection.streams.find(1) == null);
    try std.testing.expect(conn.h2_stream_producers[0] == null);
    const length = conn.write_len;
    conn.pump_http2_streams();
    try std.testing.expectEqual(@as(usize, 1), producer.calls);
    try std.testing.expectEqual(length, conn.write_len);
    var body: [128]u8 = undefined;
    const frames = try collect_data_frames(ring[0..length], 1, &body);
    try std.testing.expectEqual(@as(usize, 64), frames.bytes_length);
    try std.testing.expectEqual(@as(usize, 1), frames.end_stream_count);
    try std.testing.expectEqual(@as(usize, 0), try frame_count(ring[0..length], .rst_stream, 1));
}

test "http2: pending producer keeps the dispatch from force-ending" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 2, .pending_once = true };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expect(conn.h2_stream_producers[0] != null);
    try std.testing.expectEqual(@as(usize, 1), producer.remaining_chunks);

    var first_body: [128]u8 = undefined;
    const first = try collect_data_frames(ring[0..conn.write_len], 1, &first_body);
    try std.testing.expectEqual(@as(usize, 64), first.bytes_length);
    try std.testing.expectEqual(@as(usize, 0), first.end_stream_count);
    try std.testing.expectEqual(
        @as(usize, 1),
        try frame_count(ring[0..conn.write_len], .data, 1),
    );

    conn.write_len = 0;
    conn.write_head = 0;
    conn.pump_http2_streams();

    try std.testing.expect(conn.h2_stream_producers[0] == null);
    try std.testing.expect(conn.h2.connection.streams.find(1) == null);
    var drained_body: [128]u8 = undefined;
    const drained = try collect_data_frames(ring[0..conn.write_len], 1, &drained_body);
    try std.testing.expectEqual(@as(usize, 64), drained.bytes_length);
    try std.testing.expectEqual(@as(usize, 1), drained.end_stream_count);
    try std.testing.expect(drained.final_end_stream);
}

test "http2: reset_protocol clears armed producer slots" {
    var conn = support.tcp.TcpConnection{ .socket = undefined };
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());
    conn.h2_stream_producers[0] = StreamProducerState.produce;
    conn.h2_stream_producer_close[0] = true;

    try conn.reset_protocol();

    try std.testing.expect(conn.h2_stream_producers[0] == null);
    try std.testing.expect(!conn.h2_stream_producer_close[0]);
}

/// Development-log sink bound to a temporary file for HTTP/2 log tests.
const HttpResponseLog = struct {
    tmp: std.testing.TmpDir,
    sink: support.dev_log.Sink = .{},
    file: std.Io.File,

    fn init(self: *HttpResponseLog) !void {
        self.sink = .{};
        self.tmp = std.testing.tmpDir(.{});
        self.file = try self.tmp.dir.createFile(std.testing.io, "dev_log.txt", .{});
        self.sink.enable(std.testing.io, self.file);
    }

    fn read(self: *HttpResponseLog) ![]u8 {
        return self.tmp.dir.readFileAlloc(
            std.testing.io,
            "dev_log.txt",
            std.testing.allocator,
            .limited(support.dev_log.capacity),
        );
    }

    fn deinit(self: *HttpResponseLog) void {
        self.file.close(std.testing.io);
        self.tmp.cleanup();
    }
};

fn sync_log_handler(_: *Request, response: *Response) void {
    response.end("200 OK", "hello") catch @panic("test fixture response failed");
}

/// Asserts exactly one rendered request line naming `method` and `path`.
fn expect_single_request_line(contents: []const u8, method: []const u8, path: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, contents, "\n"));
    var expected_buffer: [support.dev_log.max_line_bytes]u8 = undefined;
    const prefix = try std.fmt.bufPrint(
        &expected_buffer,
        "{s}[{s}]{s} {s} : ",
        .{ support.dev_log.Ansi.cyan, method, support.dev_log.Ansi.reset, path },
    );
    try std.testing.expect(std.mem.find(u8, contents, prefix) != null);
}

test "http2: completed exchange emits one request record and counter" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.get("/stream", sync_log_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    conn.io = std.testing.io;
    var capture: HttpResponseLog = undefined;
    try capture.init();
    defer capture.deinit();
    conn.dev_log = &capture.sink;
    var registry = support.metrics.Registry{};
    conn.metrics = &registry;
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(counted_request, registry.get(.http_requests));
    const contents = try capture.read();
    defer std.testing.allocator.free(contents);
    try expect_single_request_line(contents, "GET", "/stream");
    try std.testing.expect(std.mem.find(u8, contents, "200" ++ support.dev_log.Ansi.reset) != null);

    // Frames after the exchange completes must not add records or counters.
    input_length = 0;
    try append_frame(&input, &input_length, .ping, 0, 0, "12345678");
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());
    try std.testing.expectEqual(counted_request, registry.get(.http_requests));
    const after = try capture.read();
    defer std.testing.allocator.free(after);
    try expect_single_request_line(after, "GET", "/stream");
}

/// Deferred route context that retains the token for explicit completion.
const AsyncLogState = struct {
    pending: ?support.http_response.AsyncResponse = null,

    fn handle(context: *anyopaque, _: *Request, response: support.http_response.AsyncResponse) void {
        const self: *AsyncLogState = @ptrCast(@alignCast(context));
        self.pending = response;
    }
};

test "http2: async completion emits one request record" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var state = AsyncLogState{};
    try router.route_async_context(.get, "/stream", &state, AsyncLogState.handle);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    conn.io = std.testing.io;
    var capture: HttpResponseLog = undefined;
    try capture.init();
    defer capture.deinit();
    conn.dev_log = &capture.sink;
    var registry = support.metrics.Registry{};
    conn.metrics = &registry;
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(counted_request, registry.get(.http_requests));
    const before = try capture.read();
    defer std.testing.allocator.free(before);
    try std.testing.expectEqual(@as(usize, 0), before.len);

    try state.pending.?.complete("200 OK", "async body");

    const after = try capture.read();
    defer std.testing.allocator.free(after);
    try expect_single_request_line(after, "GET", "/stream");
    try std.testing.expect(std.mem.find(u8, after, "200" ++ support.dev_log.Ansi.reset) != null);
}

test "http2: producer completion emits one request record" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 1 };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    conn.io = std.testing.io;
    var capture: HttpResponseLog = undefined;
    try capture.init();
    defer capture.deinit();
    conn.dev_log = &capture.sink;
    var registry = support.metrics.Registry{};
    conn.metrics = &registry;
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expectEqual(counted_request, registry.get(.http_requests));
    const contents = try capture.read();
    defer std.testing.allocator.free(contents);
    try expect_single_request_line(contents, "GET", "/stream");
    try std.testing.expect(std.mem.find(u8, contents, "200" ++ support.dev_log.Ansi.reset) != null);
}

test "http2: stream reset before completion emits no request record" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 1, .stall = true };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    conn.io = std.testing.io;
    var capture: HttpResponseLog = undefined;
    try capture.init();
    defer capture.deinit();
    conn.dev_log = &capture.sink;
    var registry = support.metrics.Registry{};
    conn.metrics = &registry;
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());
    try std.testing.expect(conn.h2_stream_producers[0] != null);

    var cancel: [4]u8 = undefined;
    std.mem.writeInt(u32, &cancel, @backingInt(http2_server.ErrorCode.cancel), .big);
    input_length = 0;
    try append_frame(&input, &input_length, .rst_stream, 0, 1, &cancel);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expect(conn.h2_stream_producers[0] == null);
    try std.testing.expectEqual(counted_request, registry.get(.http_requests));
    const contents = try capture.read();
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqual(@as(usize, 0), contents.len);
}

test "http2: thread sink receives records without a connection log field" {
    var capture: HttpResponseLog = undefined;
    try capture.init();
    defer capture.deinit();
    const previous_sink = support.dev_log.thread_sink().*;
    support.dev_log.thread_sink().* = .{};
    support.dev_log.thread_sink().enable(std.testing.io, capture.file);
    defer support.dev_log.thread_sink().* = previous_sink;

    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.get("/stream", sync_log_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    conn.io = std.testing.io;
    conn.dev_log = null;
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    const contents = try capture.read();
    defer std.testing.allocator.free(contents);
    try expect_single_request_line(contents, "GET", "/stream");
}

/// Send credit granted per scope per flow-control test iteration.
const producer_window_increment: u32 = 16 * 1024;

fn append_window_update(
    output: []u8,
    offset: *usize,
    stream_id: u32,
    increment: u32,
) !void {
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u32, &payload, increment, .big);
    try append_frame(output, offset, .window_update, 0, stream_id, &payload);
}

/// Primes a producer connection with the preface, client settings, and a GET.
fn prime_stream_connection(
    conn: *support.tcp.TcpConnection,
    input: []u8,
) !void {
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(input, &input_length, .settings, 0, 0, "");
    const request_headers = producer_request_headers();
    try append_frame(input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());
    // Routing entry for later WINDOW_UPDATE delivery; the priming above keeps
    // the harness conventions of the existing producer tests.
    conn.protocol_state = .http2;
}

test "http2: streaming pattern matrix replenishes only consumed window credit" {
    var oversized: [64 * 1024]u8 = undefined;
    @memset(&oversized, 0xcc);
    for (stream_pattern.logical_sizes) |logical_size| {
        var bundle = radix.DefaultBundle{};
        var router = try radix.Router.init(bundle.storage());
        var producer = stream_pattern.Producer{ .logical_size = logical_size, .target_size = 2 * logical_size };
        try router.route_context(.get, "/stream", &producer, stream_pattern.Producer.handle);
        var ring: [16 * 1024]u8 = undefined;
        var conn = producer_connection(&ring, &router);
        var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
        conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());
        const queue = conn.write_queue;
        const body_storage = conn.h2.response_body_storage;
        var input: [128]u8 = undefined;
        try prime_stream_connection(&conn, &input);
        try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
        const index = conn.h2.connection.streams.find(1).?;
        const connection_credit = conn.h2.connection.connection_send_window;
        const stream_credit = conn.h2.connection.streams.send_windows[index];
        const queued = conn.write_len;
        const produced = producer.offset;
        try std.testing.expectError(error.ResponseDataTooLarge, conn.h2.write_response_data(1, &oversized, conn.http2_callbacks()));
        try std.testing.expectEqual(queued, conn.write_len);
        try std.testing.expectEqual(produced, producer.offset);
        try std.testing.expectEqual(connection_credit, conn.h2.connection.connection_send_window);
        try std.testing.expectEqual(stream_credit, conn.h2.connection.streams.send_windows[index]);

        var capture = stream_pattern.Capture{ .expected_size = producer.target_size };
        var terminal_count: usize = 0;
        var empty_count: usize = 0;
        var rounds: usize = 0;
        while (rounds < 128) : (rounds += 1) {
            var body: [16 * 1024]u8 = undefined;
            const frames = try collect_data_frames(ring[0..conn.write_len], 1, &body);
            try std.testing.expect(capture.consume(body[0..frames.bytes_length]));
            terminal_count += frames.end_stream_count;
            empty_count += frames.empty_count;
            if (terminal_count != 0) break;
            conn.write_len = 0;
            conn.write_head = 0;
            try conn.h2.flush_pending(conn.http2_callbacks());
            if (frames.bytes_length != 0) {
                var update: [26]u8 = undefined;
                var length: usize = 0;
                try append_window_update(&update, &length, 0, @intCast(frames.bytes_length));
                if (conn.h2.connection.streams.find(1) != null) {
                    try append_window_update(&update, &length, 1, @intCast(frames.bytes_length));
                }
                conn.route_decrypted_data(update[0..length]);
            } else conn.pump_http2_streams();
            try std.testing.expect(conn.h2.connection.connection_send_window <= http2.default_window_size);
        }
        try std.testing.expect(rounds < 128);
        try std.testing.expectEqual(capture.expected_size, capture.offset);
        try std.testing.expectEqual(@as(usize, 1), terminal_count);
        try std.testing.expectEqual(@as(usize, 1), empty_count);
        try std.testing.expectEqual(@as(usize, 2), producer.logical_yields);
        try std.testing.expect(producer.empty_writes >= 3);
        try std.testing.expect(conn.h2.connection.streams.find(1) == null);
        try std.testing.expect(conn.h2_stream_producers[0] == null);
        try std.testing.expectEqual(queue.ptr, conn.write_queue.ptr);
        try std.testing.expectEqual(queue.len, conn.write_queue.len);
        try std.testing.expectEqual(body_storage.ptr, conn.h2.response_body_storage.ptr);
        try std.testing.expectEqual(body_storage.len, conn.h2.response_body_storage.len);
        const calls = producer.calls;
        conn.pump_http2_streams();
        try std.testing.expectEqual(calls, producer.calls);
    }
}

test "http2 server: streaming rejects HEAD and bodyless statuses without output" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = FlowState{};
    try prime_flow_streams(&session, &state, &.{1});
    for ([_][]const u8{ "204 No Content", "205 Reset Content", "304 Not Modified" }) |status| {
        try std.testing.expectError(error.BodyNotAllowed, session.begin_response(1, status, "", state.callbacks()));
    }
    const headers = [_]u8{ 0x02, 0x04, 'H', 'E', 'A', 'D', 0x86, 0x84 };
    var input: [32]u8 = undefined;
    var length: usize = 0;
    try append_frame(&input, &length, .headers, 0x5, 3, &headers);
    try session.receive(input[0..length], state.callbacks());
    try std.testing.expectError(error.BodyNotAllowed, session.begin_response(3, "200 OK", "", state.callbacks()));
    try std.testing.expectEqual(@as(usize, 0), state.output_length);
    try std.testing.expect(session.connection.streams.find(1) != null);
    try std.testing.expect(session.connection.streams.find(3) != null);
}

test "http2: producer completes across flow-control window updates" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{
        .chunk_length = 8192,
        .remaining_chunks = 12,
    };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [128 * 1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var input: [128]u8 = undefined;
    try prime_stream_connection(&conn, &input);

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expect(conn.h2_stream_producers[0] != null);
    try std.testing.expectEqual(@as(usize, 5), producer.remaining_chunks);

    // The default 65,535-byte window fits seven 8 KiB chunks plus 8,191 bytes.
    var first_body: [128 * 1024]u8 = undefined;
    const first = try collect_data_frames(ring[0..conn.write_len], 1, &first_body);
    try std.testing.expectEqual(@as(usize, 7 * 8192), first.bytes_length);
    try std.testing.expectEqual(@as(usize, 0), first.end_stream_count);

    var total_body: usize = first.bytes_length;
    var iterations: usize = 0;
    while (conn.h2_stream_producers[0] != null and iterations < 16) : (iterations += 1) {
        conn.write_len = 0;
        conn.write_head = 0;
        conn.pump_http2_streams();

        // Production WINDOW_UPDATE entry: receive frees credit, then the
        // transport pumps producers that parked on it.
        var update: [32]u8 = undefined;
        var update_length: usize = 0;
        try append_window_update(&update, &update_length, 0, producer_window_increment);
        try append_window_update(&update, &update_length, 1, producer_window_increment);
        conn.route_decrypted_data(update[0..update_length]);

        var drained_body: [128 * 1024]u8 = undefined;
        const drained = try collect_data_frames(ring[0..conn.write_len], 1, &drained_body);
        total_body += drained.bytes_length;
    }

    try std.testing.expectEqual(@as(usize, 96 * 1024), total_body);
    try std.testing.expectEqual(@as(usize, 0), producer.remaining_chunks);
    try std.testing.expect(!producer.saw_non_would_block);
    try std.testing.expect(conn.h2_stream_producers[0] == null);
    try std.testing.expect(conn.h2.connection.streams.find(1) == null);
}

test "http2: write_chunk maps window exhaustion to WouldBlock" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{
        .chunk_length = 8192,
        .remaining_chunks = 8,
    };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [128 * 1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var input: [128]u8 = undefined;
    try prime_stream_connection(&conn, &input);

    // Seven chunks consume 57,344 bytes of the 65,535-byte window; the eighth
    // can only park on the window because the ring still has room.
    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    try std.testing.expectEqual(@as(usize, 1), producer.remaining_chunks);
    try std.testing.expectEqual(@as(usize, 1), producer.would_block_count);
    try std.testing.expect(!producer.saw_non_would_block);
    try std.testing.expect(conn.h2_stream_producers[0] != null);

    // Ring room alone does not make progress while send credit is exhausted.
    conn.write_len = 0;
    conn.write_head = 0;
    conn.pump_http2_streams();

    try std.testing.expectEqual(@as(usize, 1), producer.remaining_chunks);
    try std.testing.expectEqual(@as(usize, 2), producer.would_block_count);
    try std.testing.expect(!producer.saw_non_would_block);
    try std.testing.expect(conn.h2_stream_producers[0] != null);
}

test "http2: stalled producer runs once per pump" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 1, .stall = true };
    try router.route_context(.get, "/stream", &producer, stream_route_handler);

    var ring: [1024]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var input: [128]u8 = undefined;
    try prime_stream_connection(&conn, &input);

    try std.testing.expectEqual(@as(usize, 1), producer.calls);
    try std.testing.expect(conn.h2_stream_producers[0] != null);

    conn.pump_http2_streams();
    try std.testing.expectEqual(@as(usize, 2), producer.calls);

    // An unrelated inbound frame pumps the stalled producer exactly once.
    var ping: [32]u8 = undefined;
    var ping_length: usize = 0;
    try append_frame(&ping, &ping_length, .ping, 0, 0, "12345678");
    conn.route_decrypted_data(ping[0..ping_length]);
    try std.testing.expectEqual(@as(usize, 3), producer.calls);

    try std.testing.expect(conn.h2_stream_producers[0] != null);
    try std.testing.expectEqual(
        @as(usize, 0),
        try reset_count(ring[0..conn.write_len], 1, .internal_error),
    );
}

test "http2: configured response header capacity accepts wide headers" {
    const WideSession = http2_server.server_session(2);
    const wide_capacities = WideSession.Capacities{
        .response_header_size = 8 * 1024,
        .response_header_count = 64,
    };
    var wide_bundle = WideSession.Bundle(wide_capacities){};
    var session = try WideSession.init(wide_bundle.storage());

    const WideState = struct {
        session: *WideSession,
        output: [32 * 1024]u8 = undefined,
        output_length: usize = 0,
        dispatch_count: usize = 0,

        fn callbacks(self: *@This()) http2_server.Callbacks {
            return .{ .context = self, .write_fn = write, .request_fn = dispatch };
        }

        fn write(context: *anyopaque, parts: []const []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (parts) |part| {
                if (part.len > self.output.len - self.output_length) return error.OutputTooSmall;
                @memcpy(self.output[self.output_length .. self.output_length + part.len], part);
                self.output_length += part.len;
            }
        }

        fn dispatch(context: *anyopaque, _: *Request, stream_id: u32) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.dispatch_count += 1;
            var headers: [8 * 1024]u8 = undefined;
            var length: usize = 0;
            for (0..60) |index| {
                const line = try std.fmt.bufPrint(
                    headers[length..],
                    "X-Wide-{d:0>2}: " ++ (@import("test_support").repeat_fixture("v", 100)) ++ "\r\n",
                    .{index},
                );
                length += line.len;
            }
            try self.session.send_response(
                stream_id,
                "200 OK",
                headers[0..length],
                "",
                self.callbacks(),
            );
        }
    };

    var state = WideState{ .session = &session };
    const request_headers = [_]u8{ 0x82, 0x86, 0x84 };
    var input: [80]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expect(!session.is_closed());
    try std.testing.expect(session.connection.streams.find(1) == null);

    var offset: usize = 0;
    var saw_wide_headers = false;
    while (offset < state.output_length) {
        const header = try http2.FrameHeader.parse(state.output[offset..][0..9]);
        if (header.frame_type == @backingInt(http2.FrameType.headers) and
            header.stream_id == 1)
        {
            try std.testing.expect(header.payload_length > 4 * 1024);
            saw_wide_headers = true;
        }
        offset += 9 + header.payload_length;
    }
    try std.testing.expect(saw_wide_headers);
}

test "http2: decoded request headers spill into extras" {
    const SpillSession = http2_server.server_session(2);
    const spill_capacities = SpillSession.Capacities{ .decoded_header_count = 96 };
    var spill_bundle = SpillSession.Bundle(spill_capacities){};
    var session = try SpillSession.init(spill_bundle.storage());

    const SpillState = struct {
        dispatch_count: usize = 0,
        inline_count: usize = 0,
        extra_count: usize = 0,
        first: ?[]const u8 = null,
        last: ?[]const u8 = null,
        entries: usize = 0,

        fn callbacks(self: *@This()) http2_server.Callbacks {
            return .{ .context = self, .write_fn = write, .request_fn = dispatch };
        }

        fn write(context: *anyopaque, parts: []const []const u8) !void {
            const self: *SinkState = @ptrCast(@alignCast(context));
            if (!self.capture_headers) return;
            for (parts) |part| {
                if (part.len > self.output.len - self.output_length) return error.OutputTooSmall;
                @memcpy(self.output[self.output_length..][0..part.len], part);
                self.output_length += part.len;
            }
        }

        fn dispatch(context: *anyopaque, request: *Request, _: u32) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.dispatch_count += 1;
            self.inline_count = request.header_count;
            self.extra_count = request.extra_header_count;
            self.first = request.get_header("x-spill-00");
            self.last = request.get_header("x-spill-69");
            var iterator = request.header_entries();
            while (iterator.next() != null) self.entries += 1;
        }
    };

    var state = SpillState{};
    var block: [1024]u8 = undefined;
    block[0] = 0x82;
    block[1] = 0x86;
    block[2] = 0x84;
    var block_length: usize = 3;
    var name_buffer: [16]u8 = undefined;
    for (0..70) |index| {
        const name = try std.fmt.bufPrint(&name_buffer, "x-spill-{d:0>2}", .{index});
        block[block_length] = 0x00;
        block[block_length + 1] = @intCast(name.len);
        @memcpy(block[block_length + 2 ..][0..name.len], name);
        block[block_length + 2 + name.len] = 0x01;
        block[block_length + 2 + name.len + 1] = 'v';
        block_length += 2 + name.len + 2;
    }

    var input: [1280]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, block[0..block_length]);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(@as(usize, 1), state.dispatch_count);
    try std.testing.expectEqual(@as(usize, 64), state.inline_count);
    try std.testing.expectEqual(@as(usize, 6), state.extra_count);
    try std.testing.expectEqualStrings("v", state.first.?);
    try std.testing.expectEqualStrings("v", state.last.?);
    try std.testing.expectEqual(@as(usize, 70), state.entries);
}

/// Encodes one literal HPACK field without indexing.
fn append_hpack_literal(
    buffer: []u8,
    offset: usize,
    name: []const u8,
    value: []const u8,
) !usize {
    const required = 2 + name.len + 1 + value.len;
    if (required > buffer.len - offset) return error.OutputTooSmall;
    var cursor = offset;
    buffer[cursor] = 0;
    cursor += 1;
    buffer[cursor] = @intCast(name.len);
    cursor += 1;
    @memcpy(buffer[cursor .. cursor + name.len], name);
    cursor += name.len;
    buffer[cursor] = @intCast(value.len);
    cursor += 1;
    @memcpy(buffer[cursor .. cursor + value.len], value);
    return cursor + value.len;
}

/// Encodes an RFC 8441 CONNECT request with zero or more handshake fields.
pub fn connect_ws_header_block(
    buffer: []u8,
    versions: []const []const u8,
    keys: []const []const u8,
) ![]const u8 {
    var offset: usize = 0;
    offset = try append_hpack_literal(buffer, offset, ":method", "CONNECT");
    offset = try append_hpack_literal(buffer, offset, ":scheme", "https");
    offset = try append_hpack_literal(buffer, offset, ":path", "/chat");
    offset = try append_hpack_literal(buffer, offset, ":authority", "example.com");
    offset = try append_hpack_literal(buffer, offset, ":protocol", "websocket");
    for (versions) |value| {
        offset = try append_hpack_literal(buffer, offset, "sec-websocket-version", value);
    }
    for (keys) |value| {
        offset = try append_hpack_literal(buffer, offset, "sec-websocket-key", value);
    }
    return buffer[0..offset];
}

/// Builds one masked client WebSocket frame with a short payload.
fn masked_ws_frame(buffer: []u8, opcode: u8, payload: []const u8, key: [4]u8) []u8 {
    buffer[0] = 0x80 | opcode;
    buffer[1] = 0x80 | @as(u8, @intCast(payload.len));
    @memcpy(buffer[2..6], &key);
    for (payload, 0..) |byte, index| {
        buffer[6 + index] = byte ^ key[index % 4];
    }
    return buffer[0 .. 6 + payload.len];
}

fn find_headers_block(output: []const u8, stream_id: u32) ![]const u8 {
    var offset: usize = 0;
    while (offset < output.len) {
        if (output.len - offset < 9) return error.IncompleteFrame;
        const header = try http2.FrameHeader.parse(output[offset..][0..9]);
        const frame_length = 9 + header.payload_length;
        if (frame_length > output.len - offset) return error.IncompleteFrame;
        if (header.frame_type == @backingInt(http2.FrameType.headers) and
            header.stream_id == stream_id)
        {
            return output[offset + 9 .. offset + frame_length];
        }
        offset += frame_length;
    }
    return error.HeadersNotFound;
}

/// Decodes one response header block into caller storage.
fn decode_response(
    output: []const u8,
    stream_id: u32,
    fields: []hpack.Header,
    storage: []u8,
) ![]const hpack.Header {
    var entries: [8]hpack.DynamicEntry = undefined;
    var dynamic_bytes: [256]u8 = undefined;
    var table = try hpack.DynamicTable.init(&entries, &dynamic_bytes, 256);
    var decoder = hpack.Decoder.init(&table, 1024);
    return decoder.decode_fields(
        try find_headers_block(output, stream_id),
        fields,
        storage,
    );
}

fn response_field(fields: []const hpack.Header, name: []const u8) ?[]const u8 {
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field.value;
    }
    return null;
}

/// Connection with no live socket whose write ring is the only output sink.
fn tunnel_connection(
    ring: []u8,
    message_buffer: []u8,
    router: *const radix.Router,
) support.tcp.TcpConnection {
    return .{
        .socket = undefined,
        .router = router,
        .write_queue = ring,
        .ws_message_buffer = message_buffer,
        .is_writing = true,
    };
}

const tunnel_key = "dGhlIHNhbXBsZSBub25jZQ==";

fn terminate_on_close(ws: *support.ws_socket.WebSocket) void {
    ws.terminate();
}

/// Feeds one client HEADERS frame into an established session.
fn receive_headers_frame(
    conn: *support.tcp.TcpConnection,
    stream_id: u32,
    block: []const u8,
) !void {
    var input: [256]u8 = undefined;
    var input_length: usize = 0;
    try append_frame(&input, &input_length, .headers, 0x4, stream_id, block);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());
}

/// Feeds a client preface, SETTINGS, and one CONNECT header block.
fn receive_connect_request(
    conn: *support.tcp.TcpConnection,
    stream_id: u32,
    block: []const u8,
) !void {
    var input: [512]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, stream_id, block);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());
}

fn expect_response_status(
    output: []const u8,
    stream_id: u32,
    expected: []const u8,
) !void {
    var fields: [16]hpack.Header = undefined;
    var storage: [1024]u8 = undefined;
    const decoded = try decode_response(output, stream_id, &fields, &storage);
    try std.testing.expectEqualStrings(
        expected,
        response_field(decoded, ":status") orelse return error.MissingStatus,
    );
}

test "http2 websocket: CONNECT without version is rejected with 426" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.ws("/chat", .{ .max_frame_size = 64, .max_message_size = 64 });

    var ring: [1024]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var conn = tunnel_connection(&ring, &message_buffer, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var block: [256]u8 = undefined;
    const headers = try connect_ws_header_block(&block, &.{}, &.{tunnel_key});
    try receive_connect_request(&conn, 1, headers);

    try std.testing.expect(!conn.ws.initialized);
    try expect_response_status(ring[0..conn.write_len], 1, "426");

    var fields: [16]hpack.Header = undefined;
    var storage: [1024]u8 = undefined;
    const decoded = try decode_response(ring[0..conn.write_len], 1, &fields, &storage);
    try std.testing.expectEqualStrings(
        "13",
        response_field(decoded, "sec-websocket-version") orelse return error.MissingHeader,
    );
}

test "http2 websocket: CONNECT with version 8 is rejected with 426" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.ws("/chat", .{ .max_frame_size = 64, .max_message_size = 64 });

    var ring: [1024]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var conn = tunnel_connection(&ring, &message_buffer, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var block: [256]u8 = undefined;
    const headers = try connect_ws_header_block(&block, &.{"8"}, &.{tunnel_key});
    try receive_connect_request(&conn, 1, headers);

    try std.testing.expect(!conn.ws.initialized);
    try expect_response_status(ring[0..conn.write_len], 1, "426");
}

test "http2 websocket: duplicate version is rejected and the key is ignored" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.ws("/chat", .{ .max_frame_size = 64, .max_message_size = 64 });

    var ring: [1024]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var conn = tunnel_connection(&ring, &message_buffer, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var block: [256]u8 = undefined;
    const duplicate_version = try connect_ws_header_block(&block, &.{ "13", "13" }, &.{tunnel_key});
    try receive_connect_request(&conn, 1, duplicate_version);
    try std.testing.expect(!conn.ws.initialized);
    try expect_response_status(ring[0..conn.write_len], 1, "426");

    // RFC 8441 Section 5 supersedes Sec-WebSocket-Key processing, so a
    // duplicated key neither rejects the request nor reaches the handshake.
    const duplicate_key = try connect_ws_header_block(&block, &.{"13"}, &.{ tunnel_key, tunnel_key });
    try receive_headers_frame(&conn, 3, duplicate_key);
    try std.testing.expect(conn.ws.initialized);
    try expect_response_status(ring[0..conn.write_len], 3, "200");
}

test "http2 websocket: CONNECT with version 13 opens a tunnel without a key" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.ws("/chat", .{ .max_frame_size = 64, .max_message_size = 64 });

    var ring: [1024]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var conn = tunnel_connection(&ring, &message_buffer, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var block: [256]u8 = undefined;
    const headers = try connect_ws_header_block(&block, &.{"13"}, &.{});
    try receive_connect_request(&conn, 1, headers);

    try std.testing.expect(conn.ws.initialized);
    try expect_response_status(ring[0..conn.write_len], 1, "200");

    // Reset the sink so only the control reply is inspected.
    conn.write_len = 0;
    conn.write_head = 0;

    var ws_frame: [16]u8 = undefined;
    const frame = masked_ws_frame(&ws_frame, 0x9, "p", .{ 1, 2, 3, 4 });
    var data: [32]u8 = undefined;
    var data_length: usize = 0;
    try append_frame(&data, &data_length, .data, 0, 1, frame);
    try conn.h2.receive(data[0..data_length], conn.http2_callbacks());

    var body: [64]u8 = undefined;
    const frames = try collect_data_frames(ring[0..conn.write_len], 1, &body);
    // The WebSocket frame header and payload may arrive as separate DATA
    // frames; only the concatenated WebSocket bytes are contractual.
    try std.testing.expectEqual(@as(usize, 3), frames.bytes_length);
    try std.testing.expectEqualSlices(u8, &.{ 0x8a, 0x01, 'p' }, body[0..frames.bytes_length]);
    try std.testing.expect(!conn.closing);
}

test "http2 websocket: terminate in the close callback keeps the connection" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.ws("/chat", .{
        .close = terminate_on_close,
        .max_frame_size = 64,
        .max_message_size = 64,
    });

    var ring: [1024]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var conn = tunnel_connection(&ring, &message_buffer, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    var block: [256]u8 = undefined;
    const headers = try connect_ws_header_block(&block, &.{"13"}, &.{tunnel_key});
    try receive_connect_request(&conn, 1, headers);
    try std.testing.expect(conn.ws.initialized);

    conn.write_len = 0;
    conn.write_head = 0;

    var ws_frame: [16]u8 = undefined;
    const frame = masked_ws_frame(&ws_frame, 0x8, &.{ 0x03, 0xe8 }, .{ 1, 2, 3, 4 });
    var data: [32]u8 = undefined;
    var data_length: usize = 0;
    try append_frame(&data, &data_length, .data, 0, 1, frame);
    try conn.h2.receive(data[0..data_length], conn.http2_callbacks());

    // The close callback reset only the tunnel; the TCP connection survives.
    try std.testing.expect(!conn.ws.initialized);
    try std.testing.expect(!conn.close_when_drained);
    try std.testing.expect(!conn.closing);
}

/// Counts open and close callback deliveries for the pairing regression.
const PairingCapture = struct {
    var opens: usize = 0;
    var closes: usize = 0;

    fn on_open(_: *support.ws_socket.WebSocket) void {
        opens += 1;
    }

    fn on_close(_: *support.ws_socket.WebSocket) void {
        closes += 1;
    }
};

test "http2 websocket: failed 200 commit reports neither open nor close" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    try router.ws("/chat", .{
        .open = PairingCapture.on_open,
        .close = PairingCapture.on_close,
        .max_frame_size = 64,
        .max_message_size = 64,
    });

    // A ring that fits the SETTINGS ack but not the committed 200 headers.
    var ring: [18]u8 = undefined;
    var message_buffer: [64]u8 = undefined;
    var conn = tunnel_connection(&ring, &message_buffer, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    PairingCapture.opens = 0;
    PairingCapture.closes = 0;

    var block: [256]u8 = undefined;
    const headers = try connect_ws_header_block(&block, &.{"13"}, &.{tunnel_key});
    receive_connect_request(&conn, 1, headers) catch |err| {
        try std.testing.expectEqual(error.WouldBlock, err);
    };

    try std.testing.expect(!conn.ws.initialized);
    try std.testing.expectEqual(@as(usize, 0), PairingCapture.opens);
    try std.testing.expectEqual(@as(usize, 0), PairingCapture.closes);
}

test "http2 server: advertises the configured dynamic table capacity" {
    const SizedSession = http2_server.server_session(1);
    const sized_capacities = SizedSession.Capacities{
        .header_block_size = 4096,
        .request_header_size = 4096,
        .body_size = 1024,
        .dynamic_table_size = 8192,
    };
    const SizedBundle = SizedSession.Bundle(sized_capacities);
    var bundle: SizedBundle = .{};
    var session = try SizedSession.init(bundle.storage());
    var state = RefusalState{};
    try session.receive(http2.client_preface, state.callbacks());

    const settings = try http2.FrameHeader.parse(state.output[0..9]);
    try std.testing.expectEqual(
        @backingInt(http2.FrameType.settings),
        settings.frame_type,
    );
    var offset: usize = 9;
    var table_size: ?u32 = null;
    while (offset < 9 + settings.payload_length) : (offset += 6) {
        const id = std.mem.readInt(u16, state.output[offset..][0..2], .big);
        if (id == 0x1) {
            table_size = std.mem.readInt(u32, state.output[offset + 2 ..][0..4], .big);
        }
    }
    try std.testing.expectEqual(@as(?u32, 8192), table_size);
    try std.testing.expectEqual(@as(usize, 8192), session.dynamic_table.?.maximum_size());

    // The default capacity stays wire-compatible with the HTTP/2 default.
    var fixture: SessionFixture = .{};
    try fixture.init();
    var default_session = fixture.session;
    var default_state = RefusalState{};
    try default_session.receive(http2.client_preface, default_state.callbacks());
    const default_settings = try http2.FrameHeader.parse(default_state.output[0..9]);
    offset = 9;
    table_size = null;
    while (offset < 9 + default_settings.payload_length) : (offset += 6) {
        const id = std.mem.readInt(u16, default_state.output[offset..][0..2], .big);
        if (id == 0x1) {
            table_size = std.mem.readInt(
                u32,
                default_state.output[offset + 2 ..][0..4],
                .big,
            );
        }
    }
    try std.testing.expectEqual(@as(?u32, 4096), table_size);
}

test "http2 server: priority self-dependency resets only the stream" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var session = fixture.session;
    var state = RefusalState{};

    var input: [64]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    const self_dependency = [_]u8{ 0, 0, 0, 1, 16 };
    try append_frame(&input, &input_length, .priority, 0, 1, &self_dependency);
    try session.receive(input[0..input_length], state.callbacks());

    try std.testing.expect(!session.is_closed());
    try std.testing.expectEqual(
        @as(usize, 1),
        try reset_count(state.output[0..state.output_length], 1, .protocol_error),
    );
    try std.testing.expectEqual(
        @as(?u32, null),
        try goaway_code(state.output[0..state.output_length]),
    );
}

/// Streams one response after queueing a header through the response API.
fn queued_header_stream_route_handler(context: *anyopaque, _: *Request, response: *Response) void {
    const producer: *StreamProducerState = @ptrCast(@alignCast(context));
    response.append_header("X-Pending", "yes") catch |err| {
        producer.begin_error = err;
        return;
    };
    response.begin_stream(
        "200 OK",
        "Content-Type: text/plain\r\n",
        producer,
        StreamProducerState.produce,
    ) catch |err| {
        producer.begin_error = err;
    };
}

test "http2: begin_stream carries pending headers into the response block" {
    var bundle = radix.DefaultBundle{};
    var router = try radix.Router.init(bundle.storage());
    var producer = StreamProducerState{ .remaining_chunks = 0 };
    try router.route_context(.get, "/stream", &producer, queued_header_stream_route_handler);

    var ring: [2048]u8 = undefined;
    var conn = producer_connection(&ring, &router);
    var h2_bundle = support.tcp.Http2Session.Bundle(support.tcp.Http2Session.default_capacities){};
    conn.h2 = try support.tcp.Http2Session.init(h2_bundle.storage());

    const request_headers = producer_request_headers();
    var input: [128]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x5, 1, &request_headers);
    try conn.h2.receive(input[0..input_length], conn.http2_callbacks());

    try std.testing.expectEqual(@as(?anyerror, null), producer.begin_error);
    var fields: [16]hpack.Header = undefined;
    var storage: [1024]u8 = undefined;
    const decoded = try decode_response(ring[0..conn.write_len], 1, &fields, &storage);
    try std.testing.expectEqualStrings(
        "yes",
        response_field(decoded, "x-pending") orelse return error.MissingPendingHeader,
    );
    try std.testing.expectEqualStrings(
        "text/plain",
        response_field(decoded, "content-type") orelse return error.MissingContentType,
    );
}

const CaptureState = struct {
    router: *const radix.Router = undefined,
    matched: bool = false,

    fn callbacks(self: *CaptureState) http2_server.Callbacks {
        return .{
            .context = self,
            .write_fn = write,
            .request_fn = dispatch,
            .request_head_fn = head,
        };
    }

    fn write(_: *anyopaque, _: []const []const u8) !void {}
    fn dispatch(_: *anyopaque, _: *Request, _: u32) !void {}

    fn head(context: *anyopaque, request: *Request, _: u32, _: ?u64) !http2_server.RequestHeadDisposition {
        const self: *CaptureState = @ptrCast(@alignCast(context));
        const match = self.router.match_request(request, .post) orelse return .buffered;
        const handler = match.handler orelse return .buffered;
        switch (handler) {
            .streaming => {
                self.matched = request.get_param("p19") != null and
                    request.extra_param_count != 0;
                return .streaming;
            },
            else => return .buffered,
        }
    }
};

const CaptureSink = struct {
    fn begin(context: *anyopaque, _: *const support.streaming_request.StreamingRequest, _: support.request_body.BodyControl) !support.request_body.BodyBinding {
        return .{ .context = context, .readiness = .ready };
    }
    fn chunk(_: *anyopaque, input: []const u8) !support.request_body.BodyProgress {
        return .{ .consumed = input.len, .readiness = .ready };
    }
    fn end(_: *anyopaque, _: *const support.streaming_request.StreamingRequest, _: *Response) !void {}
    fn cancel(_: *anyopaque, _: support.request_body.BodyCancelReason) void {}
};

test "http2 server: streaming routes resolve per-stream overflow captures" {
    var fixture: CaptureFixture = .{};
    try fixture.init();
    var capture = CaptureState{};
    const pattern = "/:p0/:p1/:p2/:p3/:p4/:p5/:p6/:p7/:p8/:p9/:p10/:p11/:p12/:p13/:p14/:p15/:p16/:p17/:p18/:p19";
    var router_bundle: radix.Bundle(.{ .max_route_params = 24 }) = .{};
    var router = try radix.Router.init(router_bundle.storage());
    var sink: u8 = 0;
    var route = support.request_body.BodyRoute{
        .sink = .{
            .context = &sink,
            .begin = CaptureSink.begin,
            .chunk = CaptureSink.chunk,
            .end = CaptureSink.end,
            .cancel = CaptureSink.cancel,
        },
        .limits = .{ .max_body_bytes = 64, .max_active = 1 },
        .middleware_policy = .headers_only,
    };
    try router.route_stream(.post, pattern, &route);
    capture.router = &router;

    var block: [512]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "POST");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/a0/a1/a2/a3/a4/a5/a6/a7/a8/a9/a10/a11/a12/a13/a14/a15/a16/a17/a18/a19");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");

    var input: [1024]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, block[0..block_length]);
    try fixture.session.receive(input[0..input_length], capture.callbacks());

    try std.testing.expect(capture.matched);
}

const SinkState = struct {
    const Binding = struct { sink: *SinkState = undefined };
    session: *TestSession = undefined,
    route: support.request_body.BodyRoute = undefined,
    state: support.request_body.BodyState = .{},
    begins: usize = 0,
    ends: usize = 0,
    bytes: usize = 0,
    control: ?support.request_body.BodyControl = null,
    pause_first: bool = true,
    partial_first: bool = false,
    begin_paused: bool = false,
    paused_once: bool = false,
    binding: Binding = .{},
    capture_headers: bool = false,
    output: [256]u8 = undefined,
    output_length: usize = 0,

    fn callbacks(self: *SinkState) http2_server.Callbacks {
        return .{
            .context = self,
            .write_fn = write,
            .request_fn = dispatch,
            .request_head_fn = head,
            .body_chunk_fn = chunk,
        };
    }

    fn write(context: *anyopaque, parts: []const []const u8) !void {
        const self: *SinkState = @ptrCast(@alignCast(context));
        if (!self.capture_headers) return;
        for (parts) |part| {
            if (part.len > self.output.len - self.output_length) return error.OutputTooSmall;
            @memcpy(self.output[self.output_length..][0..part.len], part);
            self.output_length += part.len;
        }
    }

    fn dispatch(_: *anyopaque, _: *Request, _: u32) !void {}

    fn head(context: *anyopaque, request: *Request, stream_id: u32, declared: ?u64) !http2_server.RequestHeadDisposition {
        const self: *SinkState = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, request.method, "POST")) return .buffered;
        if (!std.mem.eql(u8, request.path, "/upload")) return .buffered;
        const control = try self.state.arm(.{
            .context = self,
            .resume_fn = resume_body,
            .cancel_fn = cancel_control,
        }, self.route.limits, declared);
        self.control = control;
        const binding = try self.route.sink.begin(self.route.sink.context, &request_view(self), control);
        self.begins += 1;
        _ = self.state.accept_begin(binding);
        if (request.header_has_token("Expect", "100-continue")) {
            try self.session.send_continue(stream_id, self.callbacks());
        }
        return .streaming;
    }

    fn request_view(_: *SinkState) support.streaming_request.StreamingRequest {
        return .{
            .method = "POST",
            .target = "/upload",
            .path = "/upload",
            .protocol = "HTTP/1.1",
            .query = "",
            .headers = .{ .names = &.{}, .values = &.{} },
            .params = .{ .names = &.{}, .values = &.{} },
        };
    }

    fn from(context: *anyopaque) *SinkState {
        const binding: *Binding = @ptrCast(@alignCast(context));
        return binding.sink;
    }

    fn chunk(context: *anyopaque, _: u32, input: []const u8, end_stream: bool) !http2_server.BodyChunkResult {
        const self: *SinkState = @ptrCast(@alignCast(context));
        if (self.state.readiness == .paused) {
            return .{ .consumed = 0, .paused = true };
        }
        if (input.len != 0) {
            try self.state.prepare_chunk(input.len);
            const binding = self.state.binding orelse return error.StreamClosed;
            const progress = try self.route.sink.chunk(binding.context, input);
            const pause = (self.pause_first and !self.paused_once) or progress.readiness == .paused;
            if (pause) self.paused_once = true;
            const effective = support.request_body.BodyProgress{
                .consumed = progress.consumed,
                .readiness = if (pause) .paused else .ready,
            };
            _ = try self.state.accept_chunk(effective);
            self.bytes += progress.consumed;
            if (pause) return .{ .consumed = progress.consumed, .paused = true };
        }
        if (end_stream) {
            const terminal = try self.state.take_end(true, 0);
            var response: Response = undefined;
            try self.route.sink.end(terminal.end.context, &self.request_view(), &response);
            _ = self.state.finish_terminal();
            self.ends += 1;
        }
        return .{ .consumed = input.len, .paused = false };
    }

    fn resume_body(context: *anyopaque) error{BodyDeliveryFailed}!void {
        const self: *SinkState = @ptrCast(@alignCast(context));
        self.session.resume_stream_body(1, self.callbacks()) catch return error.BodyDeliveryFailed;
    }
    fn cancel_control(_: *anyopaque) void {}
    fn sink_begin(context: *anyopaque, _: *const support.streaming_request.StreamingRequest, _: support.request_body.BodyControl) !support.request_body.BodyBinding {
        const self: *SinkState = @ptrCast(@alignCast(context));
        self.binding.sink = self;
        return .{ .context = &self.binding, .readiness = if (self.begin_paused) .paused else .ready };
    }
    fn sink_chunk(context: *anyopaque, input: []const u8) !support.request_body.BodyProgress {
        const self = from(context);
        if (self.partial_first and !self.paused_once) {
            return .{ .consumed = @min(input.len, 2), .readiness = .paused };
        }
        return .{ .consumed = input.len, .readiness = .ready };
    }
    fn sink_end(context: *anyopaque, _: *const support.streaming_request.StreamingRequest, _: *Response) !void {
        _ = from(context);
    }
    fn sink_cancel(context: *anyopaque, _: support.request_body.BodyCancelReason) void {
        _ = from(context);
    }
};

test "http2 server: 100 MB logical upload stays bounded through the sink" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var state = SinkState{ .session = &fixture.session, .pause_first = false };
    state.route = .{
        .sink = .{
            .context = &state,
            .begin = SinkState.sink_begin,
            .chunk = SinkState.sink_chunk,
            .end = SinkState.sink_end,
            .cancel = SinkState.sink_cancel,
        },
        .limits = .{ .max_body_bytes = 100 * 1024 * 1024, .max_active = 1 },
        .middleware_policy = .headers_only,
    };

    var block: [192]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "POST");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/upload");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");
    block_length = try append_hpack_literal(&block, block_length, "content-length", "104857600");

    var head_input: [512]u8 = undefined;
    @memcpy(head_input[0..http2.client_preface.len], http2.client_preface);
    var head_length: usize = http2.client_preface.len;
    try append_frame(&head_input, &head_length, .settings, 0, 0, "");
    try append_frame(&head_input, &head_length, .headers, 0x4, 1, block[0..block_length]);
    try fixture.session.receive(head_input[0..head_length], state.callbacks());

    var payload: [1024]u8 = undefined;
    @memset(&payload, 0x5a);
    var frame: [9 + payload.len]u8 = undefined;
    const total: usize = 100 * 1024 * 1024;
    var sent: usize = 0;
    while (sent < total) {
        const count = @min(payload.len, total - sent);
        var frame_length: usize = 0;
        try append_frame(&frame, &frame_length, .data, 0, 1, payload[0..count]);
        try fixture.session.receive(frame[0..frame_length], state.callbacks());
        sent += count;
    }
    var end_frame: [9]u8 = undefined;
    var end_length: usize = 0;
    try append_frame(&end_frame, &end_length, .data, 0x1, 1, "");
    try fixture.session.receive(end_frame[0..end_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.begins);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try std.testing.expectEqual(total, state.bytes);
}

test "http2 server: streaming expect sends an interim 100 response" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var state = SinkState{ .session = &fixture.session, .capture_headers = true, .pause_first = false };
    state.route = .{
        .sink = .{
            .context = &state,
            .begin = SinkState.sink_begin,
            .chunk = SinkState.sink_chunk,
            .end = SinkState.sink_end,
            .cancel = SinkState.sink_cancel,
        },
        .limits = .{ .max_body_bytes = 64, .max_active = 1 },
        .middleware_policy = .headers_only,
    };

    var block: [256]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "POST");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/upload");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");
    block_length = try append_hpack_literal(&block, block_length, "content-length", "5");
    block_length = try append_hpack_literal(&block, block_length, "expect", "100-continue");

    var input: [512]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, block[0..block_length]);
    try fixture.session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.begins);
    var offset: usize = 0;
    var interim = false;
    while (offset + 9 <= state.output_length) {
        const header = try support.http2.FrameHeader.parse(state.output[offset..][0..9]);
        if (header.frame_type == @backingInt(support.http2.FrameType.headers) and header.stream_id == 1) {
            interim = true;
            break;
        }
        offset += 9 + header.payload_length;
    }
    try std.testing.expect(interim);
}

test "http2 server: begin-paused sink retains DATA until explicit resume" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var state = SinkState{ .session = &fixture.session, .pause_first = false, .begin_paused = true };
    state.route = .{
        .sink = .{
            .context = &state,
            .begin = SinkState.sink_begin,
            .chunk = SinkState.sink_chunk,
            .end = SinkState.sink_end,
            .cancel = SinkState.sink_cancel,
        },
        .limits = .{ .max_body_bytes = 64, .max_active = 1 },
        .middleware_policy = .headers_only,
    };

    var block: [192]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "POST");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/upload");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");
    block_length = try append_hpack_literal(&block, block_length, "content-length", "5");

    var input: [512]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, block[0..block_length]);
    try append_frame(&input, &input_length, .data, 0, 1, "hello");
    try append_frame(&input, &input_length, .data, 0x1, 1, "");
    try fixture.session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.begins);
    try std.testing.expectEqual(@as(usize, 0), state.ends);
    try std.testing.expectEqual(@as(usize, 0), state.bytes);
    try std.testing.expect(fixture.session.streaming[0]);
    try std.testing.expect(fixture.session.streaming_paused[0]);
    try std.testing.expectEqual(@as(usize, 5), fixture.session.streaming_pending_lengths[0]);
    try state.control.?.@"resume"();

    try std.testing.expectEqual(@as(usize, 5), state.bytes);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try std.testing.expectEqual(@as(usize, 5), state.state.observed);
    try std.testing.expectEqual(@as(usize, 5), state.state.consumed);
    try std.testing.expectEqual(@as(usize, 0), fixture.session.streaming_pending_lengths[0]);
}

test "http2 server: paused sink retains and retries a partial DATA suffix" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var state = SinkState{ .session = &fixture.session, .pause_first = false, .partial_first = true };
    state.route = .{
        .sink = .{
            .context = &state,
            .begin = SinkState.sink_begin,
            .chunk = SinkState.sink_chunk,
            .end = SinkState.sink_end,
            .cancel = SinkState.sink_cancel,
        },
        .limits = .{ .max_body_bytes = 64, .max_active = 1 },
        .middleware_policy = .headers_only,
    };

    var block: [192]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "POST");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/upload");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");
    block_length = try append_hpack_literal(&block, block_length, "content-length", "5");

    var input: [512]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, block[0..block_length]);
    try append_frame(&input, &input_length, .data, 0, 1, "hello");
    try append_frame(&input, &input_length, .data, 0x1, 1, "");
    try fixture.session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.begins);
    try std.testing.expectEqual(@as(usize, 0), state.ends);
    try std.testing.expectEqual(@as(usize, 2), state.bytes);
    try std.testing.expect(fixture.session.streaming[0]);
    try std.testing.expect(fixture.session.streaming_paused[0]);
    try std.testing.expectEqual(@as(usize, 3), fixture.session.streaming_pending_lengths[0]);
    try std.testing.expect(state.control != null);
    try state.control.?.@"resume"();

    try std.testing.expectEqual(@as(usize, 5), state.bytes);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try std.testing.expectEqual(@as(usize, 5), state.state.observed);
    try std.testing.expectEqual(@as(usize, 5), state.state.consumed);
    try std.testing.expectEqual(@as(usize, 0), fixture.session.streaming_pending_lengths[0]);
}

test "http2 server: request-head callback streams DATA without body collection" {
    var fixture: SessionFixture = .{};
    try fixture.init();
    var state = SinkState{ .session = &fixture.session };
    state.route = .{
        .sink = .{
            .context = &state,
            .begin = SinkState.sink_begin,
            .chunk = SinkState.sink_chunk,
            .end = SinkState.sink_end,
            .cancel = SinkState.sink_cancel,
        },
        .limits = .{ .max_body_bytes = 1024, .max_active = 1 },
        .middleware_policy = .headers_only,
    };

    var block: [160]u8 = undefined;
    var block_length: usize = 0;
    block_length = try append_hpack_literal(&block, block_length, ":method", "POST");
    block_length = try append_hpack_literal(&block, block_length, ":scheme", "https");
    block_length = try append_hpack_literal(&block, block_length, ":path", "/upload");
    block_length = try append_hpack_literal(&block, block_length, ":authority", "example.com");

    var input: [512]u8 = undefined;
    @memcpy(input[0..http2.client_preface.len], http2.client_preface);
    var input_length: usize = http2.client_preface.len;
    try append_frame(&input, &input_length, .settings, 0, 0, "");
    try append_frame(&input, &input_length, .headers, 0x4, 1, block[0..block_length]);
    try append_frame(&input, &input_length, .data, 0, 1, "hello");
    try append_frame(&input, &input_length, .data, 0x1, 1, "");
    try fixture.session.receive(input[0..input_length], state.callbacks());

    try std.testing.expectEqual(@as(usize, 1), state.begins);
    try std.testing.expectEqual(@as(usize, 0), state.ends);
    try std.testing.expectEqual(@as(usize, 5), state.bytes);
    try std.testing.expect(state.control != null);
    const index = fixture.session.connection.streams.find(1).?;
    try std.testing.expectEqual(http2.default_window_size - 5, fixture.session.connection.streams.receive_windows[index]);
    try state.control.?.@"resume"();
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try std.testing.expectEqual(http2.default_window_size, fixture.session.connection.streams.receive_windows[index]);
}

const profile = support.public_api.http2_profile;
pub const ProfileBundle = TestSession.Bundle(.{
    .header_block_size = 4096,
    .request_header_size = 4096,
    .body_size = 8,
    .profile_state_size = 3,
});

pub const ProfileProbe = struct {
    flow: FlowState = .{},
    binding: profile.Profile = undefined,
    token: ?profile.Stream = null,
    initial_error: ?anyerror = null,
    terminal_error: ?anyerror = null,
    terminal_on_writable: bool = false,
    terminal_at_open: bool = false,
    close_during_open: bool = false,
    request_valid_after_open_write: bool = false,
    pause_once: bool = false,
    observed: [16]u8 = undefined,
    observed_len: usize = 0,
    ends: usize = 0,
    closes: usize = 0,
    reason: ?profile.CloseReason = null,

    pub fn callbacks(self: *ProfileProbe) http2_server.Callbacks {
        self.binding = .{
            .context = self,
            .state_size = 3,
            .matches = matches,
            .open = open,
            .data = data,
            .writable = writable,
            .close = close,
        };
        var callbacks_ = self.flow.callbacks();
        callbacks_.profile = &self.binding;
        return callbacks_;
    }

    fn matches(_: *anyopaque, request: *const Request) bool {
        return std.mem.eql(u8, request.path, "/profile");
    }

    fn open(call: profile.Call, request: *const Request) void {
        const self: *ProfileProbe = @ptrCast(@alignCast(call.context));
        self.token = call.stream;
        @memcpy(call.state, "new");
        const initial = if (self.terminal_at_open)
            call.stream.finish_only(200, &.{.{ .name = "result", .value = "rejected" }})
        else
            call.stream.begin(200, &.{.{ .name = "content-type", .value = "application/octet-stream" }});
        initial catch |err| {
            self.initial_error = err;
        };
        self.close_during_open = self.closes != 0;
        self.request_valid_after_open_write = std.mem.eql(u8, request.method, "POST") and
            std.mem.eql(u8, request.path, "/profile");
    }

    fn data(call: profile.Call, bytes: []const u8, end_stream: bool) profile.DataResult {
        const self: *ProfileProbe = @ptrCast(@alignCast(call.context));
        if (end_stream) {
            self.ends += 1;
            return .{ .consumed = 0 };
        }
        const count = if (self.pause_once) @min(bytes.len, 1) else bytes.len;
        const end = self.observed_len + count;
        @memcpy(self.observed[self.observed_len..end], bytes[0..count]);
        self.observed_len = end;
        self.pause_once = false;
        return .{ .consumed = count, .paused = count < bytes.len };
    }

    fn writable(call: profile.Call) void {
        const self: *ProfileProbe = @ptrCast(@alignCast(call.context));
        if (!self.terminal_on_writable) return;
        call.stream.finish(&.{.{ .name = "result", .value = "done" }}) catch |err| {
            self.terminal_error = err;
        };
    }

    fn close(call: profile.Call, reason: profile.CloseReason) void {
        const self: *ProfileProbe = @ptrCast(@alignCast(call.context));
        if (!std.mem.eql(u8, call.state, "new")) @panic("profile lost its state before close");
        self.closes += 1;
        self.reason = reason;
    }
};

pub fn profile_request_block(buffer: []u8) ![]const u8 {
    var offset = try append_hpack_literal(buffer, 0, ":method", "POST");
    offset = try append_hpack_literal(buffer, offset, ":scheme", "http");
    offset = try append_hpack_literal(buffer, offset, ":path", "/profile");
    offset = try append_hpack_literal(buffer, offset, ":authority", "localhost");
    return buffer[0..offset];
}

pub fn profile_receive_frame(
    session: *TestSession,
    callbacks: http2_server.Callbacks,
    frame_type: http2.FrameType,
    flags: u8,
    stream_id: u32,
    payload: []const u8,
) !void {
    var input: [160]u8 = undefined;
    var length: usize = 0;
    try append_frame(&input, &length, frame_type, flags, stream_id, payload);
    try session.receive(input[0..length], callbacks);
}

test "http2 profile: DATA is duplex and terminal trailers retry without duplicating the status" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{};
    const callbacks = state.callbacks();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, &.{ 0, 4, 0, 0, 0, 2 });
    var block: [128]u8 = undefined;
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, try profile_request_block(&block));

    try std.testing.expectEqual(@as(?anyerror, null), state.initial_error);
    const stream = state.token.?;
    try std.testing.expectEqual(@as(usize, 2), try stream.write("abc"));
    try std.testing.expectError(error.WouldBlock, stream.write("c"));
    const index = session.connection.streams.find(1).?;
    try std.testing.expectEqual(@as(i64, 0), session.connection.streams.send_windows[index]);
    try profile_receive_frame(&session, callbacks, .window_update, 0, 1, &.{ 0, 0, 0, 1 });
    try std.testing.expectEqual(@as(usize, 1), try stream.write("c"));

    try profile_receive_frame(&session, callbacks, .data, 0x1, 1, "request");
    try std.testing.expectEqualStrings("request", state.observed[0..state.observed_len]);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try std.testing.expectEqual(@as(usize, 0), state.closes);
    try std.testing.expectError(error.InvalidHeaders, stream.finish(&.{.{ .name = ":status", .value = "200" }}));

    state.flow.output_length = 0;
    state.flow.write_capacity = 0;
    try std.testing.expectError(error.WouldBlock, stream.finish(&.{.{ .name = "result", .value = "done" }}));
    try std.testing.expectEqual(@as(usize, 0), state.flow.output_length);
    state.flow.write_capacity = 128;
    state.flow.drain();
    state.terminal_on_writable = true;
    try session.pump_profiles(callbacks);
    try std.testing.expectEqual(@as(?anyerror, null), state.terminal_error);

    const output = state.flow.output[0..state.flow.output_length];
    const headers = try http2.FrameHeader.parse(output[0..9]);
    try std.testing.expectEqual(@as(u8, 0x5), headers.flags);
    try std.testing.expectEqual(@as(usize, 1), try frame_count(output, .headers, 1));
    var fields: [4]hpack.Header = undefined;
    var field_storage: [128]u8 = undefined;
    const trailers = try decode_response(output, 1, &fields, &field_storage);
    try std.testing.expectEqual(@as(?[]const u8, null), response_field(trailers, ":status"));
    try std.testing.expectEqualStrings("done", response_field(trailers, "result").?);
    try std.testing.expectEqual(@as(?profile.CloseReason, .completed), state.reason);
    try std.testing.expectEqual(@as(usize, 1), state.closes);
    try std.testing.expectError(error.StreamClosed, stream.write("late"));
}

test "http2 profile: pause only restores accepted stream credit and retains remote end" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{ .pause_once = true };
    const callbacks = state.callbacks();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    var block: [128]u8 = undefined;
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, try profile_request_block(&block));
    try profile_receive_frame(&session, callbacks, .data, 0, 1, "ab");
    const initial = http2.default_window_size;
    const index = session.connection.streams.find(1).?;
    try std.testing.expectEqual(initial, session.connection.connection_receive_window);
    try std.testing.expectEqual(initial - 1, session.connection.streams.receive_windows[index]);
    try profile_receive_frame(&session, callbacks, .data, 0x1, 1, "cd");
    try std.testing.expectEqualStrings("a", state.observed[0..state.observed_len]);
    try std.testing.expectEqual(@as(usize, 0), state.ends);

    try session.pump_profiles(callbacks);
    try std.testing.expectEqualStrings("abcd", state.observed[0..state.observed_len]);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try session.pump_profiles(callbacks);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    session.close_profiles();
    session.close_profiles();
    try std.testing.expectEqual(@as(usize, 1), state.closes);
    try std.testing.expectEqual(@as(?profile.CloseReason, .connection_closed), state.reason);
}

test "http2 profile: RST_STREAM and connection reuse invalidate output tokens exactly once" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{};
    const callbacks = state.callbacks();
    var block_buffer: [128]u8 = undefined;
    const block = try profile_request_block(&block_buffer);
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, block);
    const first = state.token.?;
    const canceled = [4]u8{ 0, 0, 0, @backingInt(http2_server.ErrorCode.cancel) };
    try profile_receive_frame(&session, callbacks, .rst_stream, 0, 1, &canceled);
    try std.testing.expectEqual(@as(usize, 1), state.closes);
    try std.testing.expectEqual(@as(?profile.CloseReason, .reset), state.reason);
    try std.testing.expectError(error.StreamClosed, first.finish(&.{}));

    try session.reset();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    try profile_receive_frame(&session, callbacks, .headers, 0x5, 1, block);
    try std.testing.expectEqual(first.index, state.token.?.index);
    try std.testing.expectEqual(first.id, state.token.?.id);
    try std.testing.expectError(error.StreamClosed, first.finish(&.{}));
    try state.token.?.finish(&.{});
    try std.testing.expectEqual(@as(usize, 2), state.closes);
    try std.testing.expectEqual(@as(?profile.CloseReason, .completed), state.reason);
}

test "http2 profile: storage reuse invalidates the previous connection token" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{};
    const callbacks = state.callbacks();
    var block_buffer: [128]u8 = undefined;
    const block = try profile_request_block(&block_buffer);
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, block);
    const stale = state.token.?;

    var reused = try TestSession.init_with_generation(
        bundle.storage(),
        session.profile_runtime.?.generation,
    );
    var next_state: ProfileProbe = .{};
    const next_callbacks = next_state.callbacks();
    try reused.receive(http2.client_preface, next_callbacks);
    try profile_receive_frame(&reused, next_callbacks, .settings, 0, 0, "");
    try profile_receive_frame(&reused, next_callbacks, .headers, 0x4, 1, block);

    try std.testing.expectError(error.StreamClosed, stale.finish(&.{}));
    try next_state.token.?.finish(&.{.{ .name = "result", .value = "done" }});
}

test "http2 profile: blocked WINDOW_UPDATE restores each window once after drain" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{};
    const callbacks = state.callbacks();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    var block: [128]u8 = undefined;
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, try profile_request_block(&block));

    state.flow.output_length = 0;
    state.flow.write_capacity = 0;
    try profile_receive_frame(&session, callbacks, .data, 0, 1, "abc");
    const index = session.connection.streams.find(1).?;
    const initial = http2.default_window_size;
    try std.testing.expectEqual(initial - 3, session.connection.streams.receive_windows[index]);
    try std.testing.expectEqual(initial - 3, session.connection.connection_receive_window);
    try std.testing.expectEqual(@as(usize, 0), state.flow.output_length);
    state.flow.drain();
    state.flow.write_capacity = 128;
    try session.pump_profiles(callbacks);
    try session.pump_profiles(callbacks);
    try std.testing.expectEqual(initial, session.connection.streams.receive_windows[index]);
    try std.testing.expectEqual(initial, session.connection.connection_receive_window);
    const output = state.flow.output[0..state.flow.output_length];
    try std.testing.expectEqual(@as(usize, 1), try frame_count(output, .window_update, 0));
    try std.testing.expectEqual(@as(usize, 1), try frame_count(output, .window_update, 1));
}

test "http2 profile: terminal initial HEADERS discard inbound DATA without reopening" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{ .terminal_at_open = true };
    const callbacks = state.callbacks();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    var block_buffer: [128]u8 = undefined;
    const block = try profile_request_block(&block_buffer);
    state.flow.output_length = 0;
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, block);
    try std.testing.expectEqual(@as(?anyerror, null), state.initial_error);
    const header = try http2.FrameHeader.parse(state.flow.output[0..9]);
    try std.testing.expectEqual(@as(u8, 0x5), header.flags);
    try std.testing.expectEqual(@as(usize, 0), state.closes);
    try profile_receive_frame(&session, callbacks, .data, 0x1, 1, "discard");
    try std.testing.expectEqual(@as(usize, 0), state.observed_len);
    try std.testing.expectEqual(@as(usize, 0), state.ends);
    try std.testing.expectEqual(@as(usize, 1), state.closes);
    try std.testing.expectEqual(@as(?profile.CloseReason, .completed), state.reason);

    state.closes = 0;
    try profile_receive_frame(&session, callbacks, .headers, 0x5, 3, block);
    try std.testing.expect(!state.close_during_open);
    try std.testing.expect(state.request_valid_after_open_write);
    try std.testing.expectEqual(@as(usize, 1), state.closes);
}

test "http2 profile: SETTINGS ACK applies the smaller receive window without rejecting empty END_STREAM" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{};
    const callbacks = state.callbacks();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    var block_buffer: [128]u8 = undefined;
    const block = try profile_request_block(&block_buffer);
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, block);
    const index = session.connection.streams.find(1).?;
    const initial = http2.default_window_size;
    try std.testing.expectEqual(initial, session.connection.streams.receive_windows[index]);

    state.flow.write_capacity = 0;
    try profile_receive_frame(&session, callbacks, .data, 0, 1, "abcdefghijk");
    try std.testing.expectEqual(initial - 11, session.connection.streams.receive_windows[index]);
    try profile_receive_frame(&session, callbacks, .settings, 0x1, 0, "");
    try std.testing.expectEqual(@as(u32, 8), session.connection.local_settings.initial_window_size);
    try std.testing.expectEqual(@as(i64, -3), session.connection.streams.receive_windows[index]);
    try std.testing.expectEqual(initial - 11, session.connection.connection_receive_window);

    try profile_receive_frame(&session, callbacks, .data, 0x1, 1, "");
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    state.flow.drain();
    state.flow.write_capacity = 128;
    try session.pump_profiles(callbacks);
    try state.token.?.finish(&.{});
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 3, block);
    const new_index = session.connection.streams.find(3).?;
    try std.testing.expectEqual(@as(i64, 8), session.connection.streams.receive_windows[new_index]);
}

test "http2 profile: pre-ACK buffer admission preserves sibling connection credit" {
    var bundle: ProfileBundle = .{};
    var session = try TestSession.init(bundle.storage());
    var state: ProfileProbe = .{ .pause_once = true };
    const callbacks = state.callbacks();
    try session.receive(http2.client_preface, callbacks);
    try profile_receive_frame(&session, callbacks, .settings, 0, 0, "");
    var block_buffer: [128]u8 = undefined;
    const block = try profile_request_block(&block_buffer);
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 1, block);
    try profile_receive_frame(&session, callbacks, .headers, 0x4, 3, block);
    try profile_receive_frame(&session, callbacks, .data, 0, 1, "ab");
    try profile_receive_frame(&session, callbacks, .data, 0, 1, "cdefghijk");
    const output = state.flow.output[0..state.flow.output_length];
    try std.testing.expectEqual(@as(usize, 1), try reset_count(output, 1, .flow_control_error));
    try std.testing.expectEqual(http2.default_window_size, session.connection.connection_receive_window);
    try std.testing.expectEqual(@as(usize, 1), state.closes);
    try std.testing.expectEqual(@as(?profile.CloseReason, .reset), state.reason);

    try profile_receive_frame(&session, callbacks, .data, 0x1, 3, "sibling");
    try std.testing.expectEqualStrings("asibling", state.observed[0..state.observed_len]);
    try std.testing.expectEqual(@as(usize, 1), state.ends);
    try state.token.?.finish(&.{});
}

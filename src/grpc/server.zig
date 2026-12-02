const std = @import("std");
const uz = @import("uWebZockets");
const proto = @import("uz.proto");
const h2 = uz.http2_profile;
const frame = @import("frame.zig");
const status = @import("status.zig");
const Status = status.Status;

const content_type = h2.Header{ .name = "content-type", .value = "application/grpc" };
const max_methods = 256;

/// Request and response cardinality of a registered RPC method.
pub const Mode = enum {
    unary,
    client_streaming,
    server_streaming,
    bidirectional,

    fn single_request(mode: Mode) bool {
        return mode == .unary or mode == .server_streaming;
    }

    fn single_response(mode: Mode) bool {
        return mode == .unary or mode == .client_streaming;
    }
};

/// Handler inputs borrow request, payload and call storage for the callback.
pub const Event = union(enum) {
    open: *const uz.Request,
    message: []const u8,
    half_close,
    writable,
    completed,
    cancelled: h2.CloseReason,
};

/// Worker-confined RPC executor. It can stage one reply for each callback.
pub const Handler = *const fn (*Call, Event) void;

/// Immutable method registration with an optional application context.
pub const Method = struct {
    path: []const u8,
    mode: Mode,
    handle: Handler,
    context: ?*anyopaque = null,
};

pub const CodecError = error{ MalformedMessage, MessageTooLarge };

/// Operates on one independent message and returns the bytes written to output.
pub const CodecFn = *const fn ([]const u8, []u8) CodecError!usize;

/// Optional caller-provided codec. The encoding token is advertised verbatim.
pub const Codec = struct {
    name: []const u8,
    decompress: CodecFn,
    compress: ?CodecFn = null,
};

pub const ConfigError = error{ InvalidMethods, InvalidCodec, InvalidLimits };
pub const SendError = CodecError || error{
    WouldBlock,
    StreamClosed,
    RequestIncomplete,
    TooManyMessages,
    CompressionUnavailable,
};
pub const SendProtoError = SendError || proto.Error;

/// Immutable service configuration, borrowed until the listener is destroyed.
pub const Service = struct {
    methods: []const Method,
    max_message_bytes: u32 = 4096,
    max_messages_per_stream: u32 = 1024,
    context_bytes: usize = 0,
    codec: ?Codec = null,

    /// Build the profile and give the application its required per-stream stride.
    pub fn profile(service: *const Service) ConfigError!h2.Profile {
        if (service.methods.len == 0 or service.methods.len > max_methods) return error.InvalidMethods;
        for (service.methods, 0..) |method, index| {
            if (!valid_path(method.path) or find_method(service.methods[0..index], method.path) != null) {
                return error.InvalidMethods;
            }
        }
        if (service.codec) |codec| {
            if (!valid_codec_name(codec.name)) return error.InvalidCodec;
        }
        if (service.max_message_bytes == 0 or service.max_messages_per_stream == 0) return error.InvalidLimits;
        const copies: usize = if (service.codec == null) 2 else 3;
        const buffers = std.math.mul(usize, service.max_message_bytes, copies) catch return error.InvalidLimits;
        const state_bytes = std.math.add(usize, context_offset + frame.header_size, service.context_bytes) catch
            return error.InvalidLimits;
        const state_size = std.math.add(usize, state_bytes, buffers) catch return error.InvalidLimits;
        return .{
            // The transport treats the pointer as opaque. Every reader keeps it const.
            .context = @constCast(service),
            .state_size = state_size,
            .matches = matches,
            .open = open,
            .data = data,
            .writable = drive,
            .close = close,
        };
    }
};

/// A callback-scoped call view. State is zeroed and aligned for application use.
pub const Call = struct {
    state: []align(h2.state_alignment) u8,
    method: *const Method,
    runtime: *Runtime,
    service: *const Service,
    output: []u8,

    /// Copies one uncompressed protobuf message into the bounded output slot.
    pub fn send(call: *Call, bytes: []const u8) SendError!void {
        const output = try send_buffer(call);
        if (bytes.len > output.len) return error.MessageTooLarge;
        @memcpy(output[0..bytes.len], bytes);
        commit_message(call.runtime, call.output, bytes.len, false);
    }

    /// Compresses one message directly into the output slot when negotiated.
    pub fn send_compressed(call: *Call, bytes: []const u8) SendError!void {
        const output = try send_buffer(call);
        const codec = call.service.codec orelse return error.CompressionUnavailable;
        const compress = codec.compress orelse return error.CompressionUnavailable;
        if (!call.runtime.encode_compressed) return error.CompressionUnavailable;
        if (bytes.len > output.len) return error.MessageTooLarge;
        const len = try compress(bytes, output);
        if (len > output.len) return error.MessageTooLarge;
        commit_message(call.runtime, call.output, len, true);
    }

    /// Encodes an explicit protobuf schema directly into the output slot.
    pub fn send_proto(call: *Call, comptime T: type, message: *const T, limits: proto.Limits) SendProtoError!void {
        const output = try send_buffer(call);
        const bytes = try proto.encode(T, message, output, limits);
        commit_message(call.runtime, call.output, bytes.len, false);
    }

    /// Requests terminal status after existing DATA. The first status wins.
    pub fn finish(call: *Call, code: Status, message: []const u8) void {
        const runtime = call.runtime;
        if (runtime.closed or runtime.terminal != null) return;
        if (code == .ok and call.method.mode.single_request() and !runtime.request_delivered) {
            runtime.terminal = status.Terminal.init(.internal, "request has not completed");
            return;
        }
        if (code == .ok and call.method.mode.single_response() and runtime.sent_messages != 1) {
            runtime.terminal = status.Terminal.init(.internal, "expected one response message");
            return;
        }
        runtime.terminal = status.Terminal.init(code, message);
    }
};

/// Per-slot status and offsets. Variable-size message storage follows this header.
const Runtime = struct {
    method: ?*const Method = null,
    reader: frame.Reader = .{},
    terminal: ?status.Terminal = null,
    sent_messages: u32 = 0,
    output_len: usize = 0,
    output_pos: usize = 0,
    single_len: usize = 0,
    http_status: u16 = 200,
    decode_compressed: bool = false,
    encode_compressed: bool = false,
    single_compressed: bool = false,
    headers_sent: bool = false,
    need_credit: bool = false,
    request_ended: bool = false,
    request_delivered: bool = false,
    reset_pending: bool = false,
    closed: bool = false,
};

const context_offset = std.mem.alignForward(usize, @sizeOf(Runtime), h2.state_alignment);

fn send_buffer(call: *Call) SendError![]u8 {
    const runtime = call.runtime;
    if (runtime.closed or runtime.terminal != null or runtime.reset_pending) return error.StreamClosed;
    if (call.method.mode.single_request() and !runtime.request_delivered) return error.RequestIncomplete;
    if (runtime.output_len != 0) return error.WouldBlock;
    if (runtime.sent_messages >= call.service.max_messages_per_stream or
        (call.method.mode.single_response() and runtime.sent_messages == 1)) return error.TooManyMessages;
    return call.output[frame.header_size..];
}

fn commit_message(runtime: *Runtime, output: []u8, len: usize, compressed: bool) void {
    frame.write_header(output[0..frame.header_size], compressed, @intCast(len));
    runtime.output_len = frame.header_size + len;
    runtime.sent_messages += 1;
    runtime.need_credit = true;
}

/// Layout shared by the frame machine and the executor, carved from H2 storage.
const View = struct {
    service: *const Service,
    runtime: *Runtime,
    context: []align(h2.state_alignment) u8,
    input: []u8,
    output: []u8,
    decompressed: []u8,
};

fn view(raw: h2.Call) View {
    const service: *const Service = @ptrCast(@alignCast(raw.context));
    const tail = raw.state[context_offset + service.context_bytes ..];
    const bytes = service.max_message_bytes;
    return .{
        .service = service,
        .runtime = @ptrCast(raw.state.ptr),
        .context = raw.state[context_offset..][0..service.context_bytes],
        .input = tail[0..bytes],
        .output = tail[bytes..][0 .. @as(usize, bytes) + frame.header_size],
        .decompressed = tail[2 * @as(usize, bytes) + frame.header_size ..][0..if (service.codec != null) bytes else 0],
    };
}

fn find_method(methods: []const Method, path: []const u8) ?*const Method {
    for (methods) |*method| {
        if (std.mem.eql(u8, method.path, path)) return method;
    }
    return null;
}

fn valid_path(path: []const u8) bool {
    if (path.len < 4 or path[0] != '/') return false;
    const slash = std.mem.indexOfScalarPos(u8, path, 1, '/') orelse return false;
    if (slash == 1 or slash + 1 == path.len) return false;
    for (path[1..slash]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.') return false;
    }
    for (path[slash + 1 ..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn valid_codec_name(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or std.mem.eql(u8, name, "identity")) return false;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn media_type(value: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return std.mem.trim(u8, value[0..end], " \t");
}

fn matches(context: *anyopaque, request: *const uz.Request) bool {
    var headers = request.header_entries();
    while (headers.next()) |field| {
        if (!std.ascii.eqlIgnoreCase(field.name, "content-type")) continue;
        const media = media_type(field.value);
        if (std.ascii.eqlIgnoreCase(media, content_type.value)) return true;
        if (media.len > content_type.value.len and media[content_type.value.len] == '+' and
            std.ascii.eqlIgnoreCase(media[0..content_type.value.len], content_type.value)) return true;
    }
    const service: *const Service = @ptrCast(@alignCast(context));
    return find_method(service.methods, request.path) != null;
}

fn accepts_encoding(request: *const uz.Request, name: []const u8) bool {
    var headers = request.header_entries();
    while (headers.next()) |field| {
        if (!std.ascii.eqlIgnoreCase(field.name, "grpc-accept-encoding")) continue;
        var tokens = std.mem.splitScalar(u8, field.value, ',');
        while (tokens.next()) |token| {
            if (std.mem.eql(u8, std.mem.trim(u8, token, " \t"), name)) return true;
        }
    }
    return false;
}

fn open(raw: h2.Call, request: *const uz.Request) void {
    const slot = view(raw);
    slot.runtime.* = .{};
    admit(slot, request);
    drive(raw);
}

fn admit(slot: View, request: *const uz.Request) void {
    const runtime = slot.runtime;
    const media = media_type(request.get_unique_header("content-type") orelse "");
    if (!std.ascii.eqlIgnoreCase(media, content_type.value) and
        !std.ascii.eqlIgnoreCase(media, "application/grpc+proto"))
    {
        runtime.http_status = 415;
        runtime.terminal = status.Terminal.init(.invalid_argument, "");
        return;
    }
    if (!std.mem.eql(u8, request.method, "POST") or
        (request.target.len != 0 and !std.mem.eql(u8, request.target, request.path)))
    {
        runtime.terminal = status.Terminal.init(.invalid_argument, "invalid method or path");
        return;
    }
    const method = find_method(slot.service.methods, request.path) orelse {
        runtime.terminal = status.Terminal.init(.unimplemented, "unknown method");
        return;
    };
    if (request.count_headers("grpc-encoding") > 1) {
        runtime.terminal = status.Terminal.init(.invalid_argument, "duplicate grpc-encoding");
        return;
    }
    const encoding = request.get_header("grpc-encoding") orelse "identity";
    const codec_name = if (slot.service.codec) |codec| codec.name else "";
    if (!std.mem.eql(u8, encoding, "identity")) {
        if (codec_name.len == 0 or !std.mem.eql(u8, encoding, codec_name)) {
            runtime.terminal = status.Terminal.init(.unimplemented, "unsupported grpc-encoding");
            return;
        }
        runtime.decode_compressed = true;
    }
    if (slot.service.codec) |codec| {
        runtime.encode_compressed = codec.compress != null and accepts_encoding(request, codec.name);
    }
    runtime.method = method;
    @memset(slot.context, 0);
    notify(slot, method, .{ .open = request });
}

fn notify(slot: View, method: *const Method, event: Event) void {
    var call = Call{
        .state = slot.context,
        .method = method,
        .runtime = slot.runtime,
        .service = slot.service,
        .output = slot.output,
    };
    method.handle(&call, event);
}

fn data(raw: h2.Call, bytes: []const u8, end_stream: bool) h2.DataResult {
    const slot = view(raw);
    const runtime = slot.runtime;
    if (end_stream) {
        runtime.request_ended = true;
        drive(raw);
        return .{ .consumed = 0 };
    }
    const method = runtime.method orelse return .{ .consumed = bytes.len };
    const options = frame.Options{
        .max_message_bytes = slot.service.max_message_bytes,
        .max_messages = slot.service.max_messages_per_stream,
        .allow_compressed = runtime.decode_compressed,
    };
    var pos: usize = 0;
    while (pos < bytes.len) {
        if (runtime.terminal != null or runtime.reset_pending or runtime.closed) return .{ .consumed = bytes.len };
        if (runtime.output_len != 0) return .{ .consumed = pos, .paused = true };
        if (method.mode.single_request() and runtime.reader.messages != 0) {
            runtime.terminal = status.Terminal.init(.unimplemented, "expected one request message");
            drive(raw);
            return .{ .consumed = bytes.len };
        }
        const progress = runtime.reader.consume(bytes[pos..], slot.input, options) catch |err| {
            reject_frame(runtime, err);
            drive(raw);
            return .{ .consumed = bytes.len };
        };
        pos += progress.consumed;
        const message = progress.message orelse continue;
        if (method.mode.single_request()) {
            runtime.single_len = message.bytes.len;
            runtime.single_compressed = message.compressed;
        } else {
            deliver_message(slot, method, message);
            drive(raw);
        }
    }
    return .{ .consumed = pos, .paused = runtime.output_len != 0 and !runtime.closed };
}

fn reject_frame(runtime: *Runtime, err: frame.Error) void {
    runtime.terminal = switch (err) {
        error.MessageTooLarge => status.Terminal.init(.resource_exhausted, "message size limit exceeded"),
        error.TooManyMessages => status.Terminal.init(.resource_exhausted, "message count limit exceeded"),
        error.TruncatedMessage => status.Terminal.init(.internal, "truncated message"),
        error.InvalidCompressionFlag, error.CompressionDisabled => status.Terminal.init(.internal, "invalid compression flag"),
    };
}

fn deliver_message(slot: View, method: *const Method, message: frame.Message) void {
    if (!message.compressed) {
        notify(slot, method, .{ .message = message.bytes });
        return;
    }
    const codec = slot.service.codec orelse {
        reject_frame(slot.runtime, error.CompressionDisabled);
        return;
    };
    const len = codec.decompress(message.bytes, slot.decompressed) catch |err| {
        slot.runtime.terminal = switch (err) {
            error.MessageTooLarge => status.Terminal.init(.resource_exhausted, "uncompressed message size limit exceeded"),
            error.MalformedMessage => status.Terminal.init(.internal, "invalid compressed message"),
        };
        return;
    };
    if (len > slot.decompressed.len) {
        slot.runtime.terminal = status.Terminal.init(.resource_exhausted, "uncompressed message size limit exceeded");
        return;
    }
    notify(slot, method, .{ .message = slot.decompressed[0..len] });
}

fn deliver_end(slot: View, method: *const Method) void {
    const runtime = slot.runtime;
    runtime.request_delivered = true;
    runtime.reader.finish() catch |err| {
        reject_frame(runtime, err);
        return;
    };
    if (method.mode.single_request()) {
        if (runtime.reader.messages == 0) {
            runtime.terminal = status.Terminal.init(.unimplemented, "expected one request message");
            return;
        }
        deliver_message(slot, method, .{
            .bytes = slot.input[0..runtime.single_len],
            .compressed = runtime.single_compressed,
        });
    }
    if (runtime.terminal == null) notify(slot, method, .half_close);
}

fn drive(raw: h2.Call) void {
    const slot = view(raw);
    const runtime = slot.runtime;
    while (!runtime.closed) {
        if (runtime.reset_pending) return reset(raw.stream, runtime);
        if (runtime.output_len != 0 and !write_message(raw.stream, slot)) return;
        if (runtime.terminal != null) return write_status(raw.stream, slot);
        const method = runtime.method orelse return;
        if (runtime.request_ended and !runtime.request_delivered) {
            deliver_end(slot, method);
            continue;
        }
        if (!runtime.need_credit) return;
        runtime.need_credit = false;
        notify(slot, method, .writable);
    }
}

fn begin_response(stream: h2.Stream, slot: View) bool {
    const runtime = slot.runtime;
    if (runtime.headers_sent) return true;
    var headers: [3]h2.Header = undefined;
    const count = response_headers(slot, &headers);
    stream.begin(200, headers[0..count]) catch |err| {
        write_error(stream, runtime, err);
        return false;
    };
    runtime.headers_sent = true;
    return true;
}

fn write_message(stream: h2.Stream, slot: View) bool {
    if (!begin_response(stream, slot)) return false;
    const runtime = slot.runtime;
    while (runtime.output_pos < runtime.output_len) {
        const consumed = stream.write(slot.output[runtime.output_pos..runtime.output_len]) catch |err| {
            write_error(stream, runtime, err);
            return false;
        };
        runtime.output_pos += consumed;
    }
    runtime.output_len = 0;
    runtime.output_pos = 0;
    return true;
}

fn response_headers(slot: View, headers: *[3]h2.Header) usize {
    headers[0] = content_type;
    const codec = slot.service.codec orelse return 1;
    headers[1] = .{ .name = "grpc-accept-encoding", .value = codec.name };
    if (!slot.runtime.encode_compressed) return 2;
    headers[2] = .{ .name = "grpc-encoding", .value = codec.name };
    return 3;
}

fn write_status(stream: h2.Stream, slot: View) void {
    const runtime = slot.runtime;
    const terminal = if (runtime.terminal) |*terminal| terminal else return;
    if (runtime.http_status != 200) {
        stream.finish_only(runtime.http_status, &.{}) catch |err| return write_error(stream, runtime, err);
        runtime.closed = true;
        return;
    }
    if (terminal.code == .ok and !begin_response(stream, slot)) return;
    var headers: [5]h2.Header = undefined;
    var count: usize = if (runtime.headers_sent) 0 else response_headers(slot, headers[0..3]);
    headers[count] = .{ .name = "grpc-status", .value = status.wire_value(terminal.code) };
    count += 1;
    if (terminal.len != 0) {
        headers[count] = .{ .name = "grpc-message", .value = terminal.bytes[0..terminal.len] };
        count += 1;
    }
    const result = if (runtime.headers_sent) stream.finish(headers[0..count]) else stream.finish_only(200, headers[0..count]);
    result catch |err| return write_error(stream, runtime, err);
    runtime.closed = true;
}

fn write_error(stream: h2.Stream, runtime: *Runtime, err: h2.WriteError) void {
    switch (err) {
        error.WouldBlock => {},
        error.StreamClosed => runtime.closed = true,
        error.InvalidHeaders => {
            runtime.reset_pending = true;
            reset(stream, runtime);
        },
    }
}

fn reset(stream: h2.Stream, runtime: *Runtime) void {
    stream.reset() catch |err| switch (err) {
        error.WouldBlock => return,
        // Reset has no headers to validate; either failure leaves no writable stream.
        error.InvalidHeaders, error.StreamClosed => {},
    };
    runtime.closed = true;
}

fn close(raw: h2.Call, reason: h2.CloseReason) void {
    const slot = view(raw);
    const method = slot.runtime.method orelse return;
    slot.runtime.method = null;
    slot.runtime.closed = true;
    notify(slot, method, if (reason == .completed) .completed else .{ .cancelled = reason });
}

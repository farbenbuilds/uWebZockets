//! Single JSON-RPC messages for the 2025-11-25 and 2025-06-18 MCP transports.
const std = @import("std");
const rpc = @import("../rpc/json_rpc.zig");
const Scanner = std.json.Scanner;
const Allocator = std.mem.Allocator;

pub const max_id_bytes = 128;
pub const max_document_bytes = 64 * 1024;
pub const max_message_bytes = 1024;
const max_fields = 32;
pub const ParseError = error{ ParseError, InvalidRequest, BatchNotAllowed, InvalidParams };
pub const Method = enum {
    initialize,
    initialized,
    cancelled,
    progress,
    ping,
    tools_list,
    tools_call,
    unknown,
};
const methods = std.StaticStringMap(Method).initComptime(.{
    .{ "initialize", .initialize },
    .{ "notifications/initialized", .initialized },
    .{ "notifications/cancelled", .cancelled },
    .{ "notifications/progress", .progress },
    .{ "ping", .ping },
    .{ "tools/list", .tools_list },
    .{ "tools/call", .tools_call },
});

/// Escaped strings and canonical identifiers expire on the next parse.
pub const Scratch = struct {
    bytes: [4096]u8 = undefined,
    id: ?[]const u8 = null,
};

/// The original ID and progress token are JSON fragments borrowed from input.
/// Compare request_id and cancel_id for cancellation, preserving string vs integer.
pub const Message = struct {
    id: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
    cancel_id: ?[]const u8 = null,
    progress_token: ?[]const u8 = null,
    message: ?[]const u8 = null,
    version: []const u8 = "",
    name: []const u8 = "",
    arguments: []const u8 = "{}",
    total: ?f64 = null,
    progress: f64 = 0,
    method: Method,
};

/// The returned static string may be retained for the session lifetime.
pub fn negotiated_version(requested: []const u8) ?[]const u8 {
    const supported = [_][]const u8{ @import("root.zig").protocol_version, "2025-06-18" };
    for (supported) |version| {
        if (std.mem.eql(u8, requested, version)) return version;
    }
    return null;
}

/// MCP Streamable HTTP permits exactly one JSON-RPC message per POST.
/// On InvalidParams, scratch.id retains the validated ID for the error reply.
pub fn parse(input: []const u8, scratch: *Scratch) ParseError!Message {
    scratch.id = null;
    if (input.len > max_document_bytes) return error.InvalidRequest;
    var buffer = std.heap.FixedBufferAllocator.init(&scratch.bytes);
    const allocator = buffer.allocator();
    const request = rpc.parse_single(input, &buffer) catch |err| switch (err) {
        error.BatchNotAllowed => return error.BatchNotAllowed,
        error.SyntaxError, error.UnexpectedEndOfInput => return error.ParseError,
        else => return error.InvalidRequest,
    };
    const method = methods.get(request.method) orelse .unknown;
    switch (method) {
        .initialize, .tools_call, .tools_list, .ping => if (request.id == null)
            return error.InvalidRequest,
        .initialized, .cancelled, .progress => if (request.id != null)
            return error.InvalidRequest,
        .unknown => {},
    }
    var msg = Message{ .method = method, .id = request.id };
    if (request.id) |id| {
        msg.request_id = canonical_id(id, allocator) catch return error.InvalidRequest;
        scratch.id = id;
    }
    parse_params(&msg, request.params orelse "{}", allocator) catch return error.InvalidParams;
    return msg;
}

fn parse_params(msg: *Message, input: []const u8, allocator: Allocator) !void {
    var params: Fields = undefined;
    try params.read(input, allocator);
    if (params.get("task") != null) return error.InvalidParams;
    if (params.get("_meta")) |raw| {
        var meta: Fields = undefined;
        try meta.read(raw, allocator);
        if (msg.id != null) msg.progress_token = meta.get("progressToken");
        if (msg.progress_token) |token| {
            if (!valid_id(token)) return error.InvalidParams;
        }
    }
    switch (msg.method) {
        .initialize => {
            msg.version = try string(try params.require("protocolVersion"), allocator, 64);
            var fields: Fields = undefined;
            try fields.read(try params.require("capabilities"), allocator);
            try fields.read(try params.require("clientInfo"), allocator);
            _ = try string(try fields.require("name"), allocator, 255);
            _ = try string(try fields.require("version"), allocator, 255);
        },
        .tools_call => {
            msg.name = try string(try params.require("name"), allocator, rpc.max_method_length);
            if (msg.name.len == 0) return error.InvalidParams;
            if (params.get("arguments")) |raw| {
                var arguments: Fields = undefined;
                try arguments.read(raw, allocator);
                msg.arguments = raw;
            }
        },
        .tools_list => {
            // A single-page catalogue never issues cursors.
            if (params.get("cursor") != null) return error.InvalidParams;
        },
        .cancelled => {
            msg.cancel_id = try canonical_id(try params.require("requestId"), allocator);
            if (params.get("reason")) |raw| {
                _ = try string(raw, allocator, max_message_bytes);
            }
        },
        .progress => {
            const token = try params.require("progressToken");
            if (!valid_id(token)) return error.InvalidParams;
            msg.progress_token = token;
            msg.progress = try number(try params.require("progress"));
            if (params.get("total")) |raw| msg.total = try number(raw);
            if (params.get("message")) |raw| {
                msg.message = try string(raw, allocator, max_message_bytes);
            }
        },
        .initialized, .ping, .unknown => {},
    }
}

/// Only the current object's decoded keys and borrowed raw values are retained.
/// Nested application values are checked against their schema before dispatch.
const Fields = struct {
    names: [max_fields][]const u8,
    values: [max_fields][]const u8,
    count: usize,

    fn read(fields: *Fields, input: []const u8, allocator: Allocator) !void {
        fields.count = 0;
        var scanner = Scanner.initCompleteInput(allocator, input);
        defer scanner.deinit();
        if (try scanner.next() != .object_begin) return error.InvalidParams;
        while (try scanner.peekNextTokenType() != .object_end) {
            if (fields.count == max_fields) return error.InvalidParams;
            const name = try next_string(&scanner, allocator, rpc.max_member_name_length);
            if (fields.get(name) != null) return error.InvalidParams;
            _ = try scanner.peekNextTokenType();
            const start = scanner.cursor;
            try scanner.skipValue();
            fields.names[fields.count] = name;
            fields.values[fields.count] = input[start..scanner.cursor];
            fields.count += 1;
        }
        _ = try scanner.next();
        if (try scanner.next() != .end_of_document) return error.InvalidParams;
    }

    fn get(fields: *const Fields, key: []const u8) ?[]const u8 {
        for (fields.names[0..fields.count], 0..) |name, index| {
            if (std.mem.eql(u8, key, name)) return fields.values[index];
        }
        return null;
    }

    fn require(fields: *const Fields, key: []const u8) ![]const u8 {
        return fields.get(key) orelse error.InvalidParams;
    }
};

fn next_string(scanner: *Scanner, allocator: Allocator, limit: usize) ![]const u8 {
    const value = switch (try scanner.nextAllocMax(allocator, .alloc_if_needed, limit)) {
        .string, .allocated_string => |value| value,
        else => return error.InvalidParams,
    };
    // Scanner borrows unescaped strings without applying its allocation limit.
    if (value.len > limit) return error.InvalidParams;
    return value;
}

fn string(raw: []const u8, allocator: Allocator, limit: usize) ![]const u8 {
    var scanner = Scanner.initCompleteInput(allocator, raw);
    defer scanner.deinit();
    return next_string(&scanner, allocator, limit);
}

fn number(raw: []const u8) !f64 {
    if (raw.len > std.fmt.float.bufferSize(.decimal, f64)) return error.InvalidParams;
    const value = try std.fmt.parseFloat(f64, raw);
    if (!std.math.isFinite(value)) return error.InvalidParams;
    return value;
}

/// MCP limits IDs and progress tokens to strings or integers. Validate even
/// caller-supplied fragments before any writer includes them in a response.
pub fn valid_id(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > max_id_bytes) return false;
    switch (raw[0]) {
        '"' => if (raw[raw.len - 1] != '"') return false,
        '-', '0'...'9' => {
            for (raw[1..]) |byte| if (!std.ascii.isDigit(byte)) return false;
        },
        else => return false,
    }
    var buffer = std.heap.FixedBufferAllocator.init(&.{});
    return Scanner.validate(buffer.allocator(), raw) catch false;
}

fn canonical_id(raw: []const u8, allocator: Allocator) ![]const u8 {
    if (!valid_id(raw)) return error.InvalidParams;
    if (std.mem.eql(u8, raw, "-0")) return "0";
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    const decoded = try string(raw, allocator, max_id_bytes);
    var writer = std.Io.Writer.fixed(try allocator.alloc(u8, max_id_bytes));
    try std.json.Stringify.encodeJsonString(decoded, .{}, &writer);
    return writer.buffered();
}

/// Handler output and RPC parameters must be complete JSON values before
/// being embedded in an envelope. Depth is bounded by the fixed scanner stack.
pub fn valid_json(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > max_document_bytes) return false;
    var bytes: [rpc.scanner_scratch_capacity]u8 = undefined;
    var buffer = std.heap.FixedBufferAllocator.init(&bytes);
    return Scanner.validate(buffer.allocator(), raw) catch false;
}

/// The tool registry supplies the method. Only the params value comes from
/// the caller, and the private RPC ID never enters MCP session state.
pub fn rpc_request(
    output: []u8,
    method: []const u8,
    arguments: []const u8,
) error{ InvalidParams, WriteFailed }![]const u8 {
    if (method.len == 0 or method.len > rpc.max_method_length) return error.InvalidParams;
    if (!std.unicode.utf8ValidateSlice(method)) return error.InvalidParams;
    if (std.mem.startsWith(u8, method, "rpc.")) return error.InvalidParams;
    if (arguments.len > max_document_bytes) return error.InvalidParams;
    const params = std.mem.trim(u8, arguments, " \r\n\t");
    if (params.len == 0 or (params[0] != '{' and params[0] != '[')) return error.InvalidParams;
    if (!valid_json(params)) return error.InvalidParams;
    var writer = std.Io.Writer.fixed(output);
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":");
    try std.json.Stringify.encodeJsonString(method, .{}, &writer);
    try writer.writeAll(",\"params\":");
    try writer.writeAll(params);
    try writer.writeByte('}');
    return writer.buffered();
}

/// Only the result crosses the RPC boundary. Diagnostics remain private.
pub fn rpc_response(
    input: []const u8,
) error{ InternalError, ApplicationError, InvalidParams }![]const u8 {
    if (input.len > max_document_bytes) return error.InternalError;
    var bytes: [rpc.scanner_scratch_capacity]u8 = undefined;
    var buffer = std.heap.FixedBufferAllocator.init(&bytes);
    var fields: Fields = undefined;
    fields.read(input, buffer.allocator()) catch return error.InternalError;
    if (fields.count != 3) return error.InternalError;
    if (!std.mem.eql(u8, fields.get("jsonrpc") orelse "", "\"2.0\"")) return error.InternalError;
    if (!std.mem.eql(u8, fields.get("id") orelse "", "1")) return error.InternalError;
    if (fields.get("result")) |result| return result;
    const fault = fields.get("error") orelse return error.InternalError;
    fields.read(fault, buffer.allocator()) catch return error.InternalError;
    const message = fields.get("message") orelse return error.InternalError;
    if (message[0] != '"') return error.InternalError;
    const raw = fields.get("code") orelse return error.InternalError;
    const code = std.fmt.parseInt(i32, raw, 10) catch return error.InternalError;
    return switch (code) {
        rpc.StandardError.invalid_params => error.InvalidParams,
        rpc.StandardError.parse_error,
        rpc.StandardError.invalid_request,
        rpc.StandardError.method_not_found,
        rpc.StandardError.internal_error,
        => error.InternalError,
        else => error.ApplicationError,
    };
}

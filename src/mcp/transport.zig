//! The HTTP boundary shares header negotiation and request views with the router.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const negotiate = @import("../http/negotiate.zig");
const HttpMethod = @import("../router/radix.zig").HttpMethod;
const max_path_bytes = @import("../router/radix_pattern.zig").max_route_path_size;

pub const max_request_bytes = 16 * 1024;
pub const max_response_bytes = 32 * 1024;
pub const max_result_bytes = 8 * 1024;
pub const max_header_bytes = 16 * 1024;
/// Leave space for a terminal error with a maximum-length request ID.
pub const min_event_bytes = 512;

/// Runtime budgets can narrow, but never grow, the worker's fixed buffers.
pub const Limits = struct {
    request_bytes: usize = max_request_bytes,
    header_bytes: usize = max_header_bytes,
    argument_bytes: usize = 8192,
    result_bytes: usize = max_result_bytes,
    response_bytes: usize = max_response_bytes,
    event_bytes: usize = max_response_bytes,

    pub fn valid(self: Limits) bool {
        if (self.request_bytes == 0 or self.request_bytes > max_request_bytes) return false;
        if (self.header_bytes == 0 or self.header_bytes > max_header_bytes) return false;
        if (self.argument_bytes == 0 or self.argument_bytes > self.request_bytes) return false;
        if (self.result_bytes == 0 or self.result_bytes > max_result_bytes) return false;
        if (self.response_bytes < 512 or self.response_bytes > max_response_bytes) return false;
        return self.event_bytes >= min_event_bytes and self.event_bytes <= max_response_bytes;
    }
};

pub const Rejection = error{ HeadersTooLarge, PayloadTooLarge, MethodNotAllowed, UnsupportedMediaType, NotAcceptable };

pub fn check(req: *const Request, limits: Limits) Rejection!void {
    if (req.body.len > limits.request_bytes) return error.PayloadTooLarge;
    var remaining = limits.header_bytes;
    var headers = req.headers().entries();
    while (headers.next()) |field| {
        const size = field.name.len +| field.value.len +| 4;
        if (size > remaining) return error.HeadersTooLarge;
        remaining -= size;
    }
    if (std.mem.eql(u8, req.method, "DELETE")) return;
    const post = std.mem.eql(u8, req.method, "POST");
    if (!post and !std.mem.eql(u8, req.method, "GET")) return error.MethodNotAllowed;
    if (post and !has_json_type(req)) return error.UnsupportedMediaType;
    if (!accepts(req, post)) return error.NotAcceptable;
}

fn has_json_type(req: *const Request) bool {
    if (req.count_headers("content-type") != 1 or req.has_header("content-encoding")) return false;
    var parts = std.mem.splitScalar(u8, req.get_header("content-type") orelse return false, ';');
    const mime = std.mem.trim(u8, parts.next() orelse return false, " \t");
    if (!std.ascii.eqlIgnoreCase(mime, "application/json")) return false;
    const param = std.mem.trim(u8, parts.next() orelse return true, " \t");
    if (parts.next() != null) return false;
    return std.ascii.eqlIgnoreCase(param, "charset=utf-8") or std.ascii.eqlIgnoreCase(param, "charset=\"utf-8\"");
}

fn accepts(req: *const Request, post: bool) bool {
    var json = false;
    var stream = false;
    var count: usize = 0;
    var fields = req.headers().entries();
    while (fields.next()) |field| {
        if (!std.ascii.eqlIgnoreCase(field.name, "accept")) continue;
        const n = 1 + std.mem.countScalar(u8, field.value, ',');
        count += n;
        if (count > negotiate.max_entries) return false;
        const parsed = negotiate.parse(field.value);
        if (parsed.count != n) return false;
        for (parsed.entries[0..parsed.count]) |entry| {
            const is_stream = offers(entry, "text", "event-stream");
            const is_json = offers(entry, "application", "json");
            if ((is_stream or (post and is_json)) and entry.quality == 0) return false;
            json = json or is_json;
            stream = stream or is_stream;
        }
    }
    return stream and (json or !post);
}

fn offers(entry: negotiate.Entry, kind: []const u8, subtype: []const u8) bool {
    return std.ascii.eqlIgnoreCase(entry.type, kind) and std.ascii.eqlIgnoreCase(entry.subtype, subtype);
}

/// Only method, target and payload come from a resolved, opt-in operation.
/// The outer credentials and policy headers remain visible to the real middleware.
pub const Synthetic = struct {
    request: Request,
    target: [max_path_bytes]u8,
    length: [20]u8,

    pub fn prepare(
        self: *Synthetic,
        outer: *const Request,
        method: HttpMethod,
        path: []const u8,
        args: []const u8,
        body: []const u8,
    ) !*Request {
        const target = expand(&self.target, path, args) catch return error.InvalidArguments;
        self.request = .{ .method = method.name(), .target = target, .path = target, .body = body };
        var headers = outer.headers().entries();
        while (headers.next()) |header| {
            if (forward(header.name)) try self.request.add_header(header.name, header.value);
        }
        try self.request.add_header("Content-Type", "application/json");
        try self.request.add_header("Content-Length", try std.fmt.bufPrint(&self.length, "{d}", .{body.len}));
        try self.request.add_header("Accept", "application/json");
        return &self.request;
    }
};

/// HTTP/1 may recycle the outer request while the POST event stream is open.
/// A deferred callback keeps its own payload and forwarded header bytes.
pub const Retained = struct {
    // Allow room for the three synthetic representation headers.
    bytes: [max_header_bytes + max_request_bytes + 128]u8 = undefined,
    used: usize = 0,

    pub fn retain(self: *Retained, request: *Request) error{BufferOverflow}!void {
        std.debug.assert(self.used == 0 and request.extra_header_count == 0);
        errdefer self.clear();
        request.body = try self.copy(request.body);
        for (0..request.header_count) |i| {
            request.header_names[i] = try self.copy(request.header_names[i]);
            request.header_values[i] = try self.copy(request.header_values[i]);
        }
    }

    fn copy(self: *Retained, source: []const u8) error{BufferOverflow}![]const u8 {
        if (source.len > self.bytes.len - self.used) return error.BufferOverflow;
        const dst = self.bytes[self.used..][0..source.len];
        @memcpy(dst, source);
        self.used += source.len;
        return dst;
    }

    pub fn clear(self: *Retained) void {
        std.crypto.secureZero(u8, self.bytes[0..self.used]);
        self.used = 0;
    }
};

fn forward(name: []const u8) bool {
    const remove = [_][]const u8{
        "accept",        "accept-encoding", "connection", "transfer-encoding",   "upgrade",    "expect",
        "last-event-id", "te",              "trailer",    "proxy-authorization", "keep-alive",
    };
    if (std.ascii.startsWithIgnoreCase(name, "mcp-") or std.ascii.startsWithIgnoreCase(name, "content-")) return false;
    for (remove) |field| {
        if (std.ascii.eqlIgnoreCase(name, field)) return false;
    }
    return true;
}

fn expand(out: []u8, template: []const u8, args: []const u8) ![]const u8 {
    if (template.len == 0 or template[0] != '/') return error.InvalidArguments;
    var writer = std.Io.Writer.fixed(out);
    var parts = std.mem.splitScalar(u8, template[1..], '/');
    while (parts.next()) |part| {
        try writer.writeByte('/');
        if (part.len > 0 and (part[0] == ':' or part[0] == '*')) {
            try parameter(&writer, args, part[1..]);
        } else {
            try writer.writeAll(part);
        }
    }
    return writer.buffered();
}

// Each capture is one unreserved segment. No escapes or dot-segments reach routing.
fn parameter(writer: *std.Io.Writer, args: []const u8, key: []const u8) !void {
    var storage: [4096]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    var scanner = std.json.Scanner.initCompleteInput(scratch.allocator(), args);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return error.InvalidArguments;
    var found = false;
    while (try scanner.peekNextTokenType() != .object_end) {
        const name = switch (try scanner.nextAllocMax(scratch.allocator(), .alloc_if_needed, 64)) {
            .string, .allocated_string => |name| name,
            else => return error.InvalidArguments,
        };
        if (!std.mem.eql(u8, key, name)) {
            try scanner.skipValue();
            continue;
        }
        if (found) return error.InvalidArguments;
        found = true;
        const value = switch (try scanner.nextAllocMax(scratch.allocator(), .alloc_if_needed, max_path_bytes)) {
            .string, .allocated_string => |text| text,
            .number, .allocated_number => |raw| number: {
                const integer = @import("schema.zig").integer_value(raw) catch break :number raw;
                try writer.print("{d}", .{integer});
                continue;
            },
            else => return error.InvalidArguments,
        };
        if (value.len == 0 or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return error.InvalidArguments;
        for (value) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-_.~", byte) == null) return error.InvalidArguments;
        }
        try writer.writeAll(value);
    }
    if (!found) return error.InvalidArguments;
}

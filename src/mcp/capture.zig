//! A bounded response sink for the existing HTTP handler ABI. No route-owned
//! slices, cookies, diagnostic headers or error bodies escape the dispatch.
const std = @import("std");
const Response = @import("../http/response.zig").Response;
const status_code = @import("../http/response_fields.zig").status_code;
const transport = @import("transport.zig");
const Tool = @import("registry.zig").Tool;
const results = @import("results.zig");
const wire = @import("wire.zig");
const Progress = @import("context.zig").Progress;

/// Fixed audit categories only. Handler text and payloads stay private.
pub const Failure = error{
    IncompleteResponse,
    HandlerStatus,
    InvalidHeaders,
    ResultTooLarge,
    InvalidRpcResponse,
    InvalidOutput,
    UnsupportedMediaType,
    InvalidPayload,
    ResponseTooLarge,
};

/// Owned on the synchronous dispatch stack. Async completion borrows its body
/// directly for the duration of the completion callback.
pub const Capture = struct {
    limit: usize,
    progress: ?Progress,
    code: u16 = 0,
    mime: [255]u8 = undefined,
    mime_len: usize = 0,
    bytes: [transport.max_result_bytes]u8 = undefined,
    len: usize = 0,
    done: bool = false,
    failure: ?Failure = null,

    pub fn response(self: *Capture) Response {
        return .{ .target = .{ .http3 = .{
            .context = self,
            .begin_fn = begin,
            .write_fn = write,
            .finish_fn = finish,
            .end_fn = end,
            .abort_fn = abort,
        } } };
    }

    pub fn result(self: *const Capture, tool: *const Tool) Failure!results.Value {
        if (self.failure) |err| return err;
        if (!self.done) return error.IncompleteResponse;
        return classify(tool, self.code, self.mime[0..self.mime_len], self.bytes[0..self.len]);
    }

    fn begin(ctx: *anyopaque, status: []const u8, headers: []const u8) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.code = status_code(status) orelse return error.InvalidStatus;
        const mime = content_type(headers) orelse {
            self.failure = error.InvalidHeaders;
            return error.InvalidHeaders;
        };
        std.debug.assert(mime.len <= self.mime.len);
        @memcpy(self.mime[0..mime.len], mime);
        self.mime_len = mime.len;
    }

    fn append(self: *Capture, data: []const u8) !void {
        if (self.failure != null) return error.BufferOverflow;
        if (data.len > self.limit - self.len) {
            self.failure = error.ResultTooLarge;
            return error.BufferOverflow;
        }
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
    }

    fn write(ctx: *anyopaque, data: []const u8) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        try self.append(data);
        if (self.code < 200 or self.code >= 300 or data.len == 0) return;
        if (self.progress) |progress| try progress.report(@intCast(self.len), null);
    }

    fn finish(ctx: *anyopaque) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.done = true;
    }

    fn end(ctx: *anyopaque, status: []const u8, headers: []const u8, data: []const u8) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        try begin(ctx, status, headers);
        try self.append(data);
        try finish(ctx);
    }

    fn abort(ctx: *anyopaque) void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        if (self.failure == null) self.failure = error.IncompleteResponse;
    }
};

pub fn deferred(
    tool: *const Tool,
    limit: usize,
    status: []const u8,
    headers: []const u8,
    data: []const u8,
) Failure!results.Value {
    if (data.len > limit) return error.ResultTooLarge;
    const mime = content_type(headers) orelse return error.InvalidHeaders;
    return classify(tool, status_code(status) orelse return error.HandlerStatus, mime, data);
}

fn content_type(headers: []const u8) ?[]const u8 {
    var fields = std.mem.tokenizeAny(u8, headers, "\r\n");
    var mime: ?[]const u8 = null;
    while (fields.next()) |field| {
        const colon = std.mem.indexOfScalar(u8, field, ':') orelse return null;
        if (!std.ascii.eqlIgnoreCase(field[0..colon], "content-type")) continue;
        if (mime != null) return null;
        const raw = field[colon + 1 ..];
        const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
        mime = std.mem.trim(u8, raw[0..end], " \t");
        if (mime.?.len == 0 or mime.?.len > 255) return null;
    }
    return mime orelse "text/plain";
}

fn classify(tool: *const Tool, code: u16, mime: []const u8, data: []const u8) Failure!results.Value {
    if (code == 401 or code == 403) return .{ .defined_error = "Access denied" };
    if (code == 404) return .{ .defined_error = "Not found" };
    if (code == 429) return .{ .defined_error = "Rate limit exceeded" };
    if (code >= 400 and code < 500) return .{ .defined_error = "Request rejected" };
    if (code < 200 or code >= 300) return error.HandlerStatus;
    const rpc = tool.metadata.mcp.?.procedure != null;
    if (rpc or (data.len > 0 and std.ascii.eqlIgnoreCase(mime, "application/json"))) {
        const value = if (rpc) wire.rpc_response(data) catch |err| switch (err) {
            error.ApplicationError => return .{ .defined_error = "Application error" },
            error.InvalidParams => return .{ .defined_error = "Invalid arguments" },
            error.InternalError => return error.InvalidRpcResponse,
        } else data;
        try tool.validate_output(value);
        return .{ .json = value };
    }
    if (tool.metadata.output_schema != null) return error.InvalidOutput;
    if (data.len == 0) return .empty;
    if (std.ascii.startsWithIgnoreCase(mime, "text/")) return .{ .text = data };
    if (std.ascii.startsWithIgnoreCase(mime, "image/") or std.ascii.startsWithIgnoreCase(mime, "audio/") or
        std.ascii.eqlIgnoreCase(mime, "application/octet-stream"))
    {
        return .{ .binary = .{ .mime_type = mime, .data = data } };
    }
    return error.UnsupportedMediaType;
}

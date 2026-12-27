//! HTTP and SSE framing. Only complete, bounded JSON-RPC documents are sent.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const sse = @import("../http/sse.zig");
const results = @import("results.zig");
const transport = @import("transport.zig");
const Limits = transport.Limits;

const private = "Cache-Control: no-store\r\n";
const json_fields = private ++ "Content-Type: application/json\r\n";

pub fn empty(res: *Response, status: []const u8) void {
    const fields = if (std.mem.eql(u8, status, "401 Unauthorized"))
        private ++ "WWW-Authenticate: Bearer\r\n"
    else
        private;
    res.end_with_headers_best_effort(status, fields, "");
}

pub fn json(res: *Response, data: []const u8) void {
    res.end_with_headers_best_effort("200 OK", json_fields, data);
}

pub fn initialized(res: *Response, sid: []const u8, data: []const u8) !void {
    var headers: [256]u8 = undefined;
    const fields = try std.fmt.bufPrint(&headers, json_fields ++ "Mcp-Session-Id: {s}\r\n", .{sid});
    try res.end_with_headers("200 OK", fields, data);
}

pub fn failure(res: *Response, id: ?[]const u8, code: i32, message: []const u8) void {
    var bytes: [512]u8 = undefined;
    const data = results.failure(&bytes, id, code, message) catch return empty(res, "500 Internal Server Error");
    json(res, data);
}

pub fn supports_events(res: *const Response) bool {
    const pool = res.sse_pool orelse return false;
    if (pool.record_capacity() < transport.min_event_bytes) return false;
    return switch (res.target) {
        .tcp => |connection| connection.sse_http1_record_capacity() >= transport.min_event_bytes,
        .http2 => |target| target.sse_connection != null,
        .http3 => false,
    };
}

pub fn stream(req: *const Request, res: *Response, limits: Limits) ?sse.Session {
    if (!supports_events(res)) {
        empty(res, "503 Service Unavailable");
        return null;
    }
    // Event IDs are deliberately absent. There is no per-session replay buffer.
    if (req.has_header("last-event-id")) {
        empty(res, "400 Bad Request");
        return null;
    }
    return res.begin_sse(req, .{
        .overflow = .disconnect,
        .max_record_bytes = limits.event_bytes,
    }) catch {
        if (!res.is_started()) empty(res, "503 Service Unavailable");
        return null;
    };
}

pub fn send(session: sse.Session, data: []const u8) bool {
    const outcome = session.send_event(null, data, null) catch return false;
    return outcome == .queued;
}

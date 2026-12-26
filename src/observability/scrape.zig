//! One worker-owned response buffer. A backpressured scrape keeps it until
//! the producer finishes or the owning request aborts.
const http = @import("../http/response.zig");
const Request = @import("../http/request.zig").Request;
const metrics = @import("metrics.zig");
const negotiate = @import("../http/negotiate.zig");

pub const Pending = struct {
    bytes: [metrics.render_capacity]u8 = undefined,
    owner: ?*const Request = null,
    length: usize = 0,
    offset: usize = 0,
};

pub fn select(request: *const Request) ?metrics.Format {
    const fields = request.headers();
    const plain = negotiate.score_versioned_text(fields, "text/plain", "0.0.4");
    const open = negotiate.score_versioned_text(fields, "application/openmetrics-text", "1.0.0");
    if (plain == 0 and open == 0) return null;
    return if (open > plain) .openmetrics else .prometheus;
}

/// All three transports reject an oversized buffered response before sending
/// headers. Use their drain-driven producers for that case.
pub fn send(
    pending: *Pending,
    request: *Request,
    response: *http.Response,
    format: metrics.Format,
    length: usize,
) void {
    const headers = switch (format) {
        .prometheus => "Content-Type: text/plain; version=0.0.4; charset=utf-8\r\nVary: Accept\r\n",
        .openmetrics => "Content-Type: application/openmetrics-text; version=1.0.0; charset=utf-8\r\nVary: Accept\r\n",
    };
    response.end_with_headers("200 OK", headers, pending.bytes[0..length]) catch |err| {
        if (err != error.WouldBlock and err != error.ResponseBodyTooLarge) {
            return response.end_best_effort("503 Service Unavailable", "");
        }
        pending.owner = request;
        pending.length = length;
        pending.offset = 0;
        response.begin_stream("200 OK", headers, pending, produce) catch {
            pending.owner = null;
            response.end_best_effort("503 Service Unavailable", "");
        };
    };
}

fn produce(context: *anyopaque, response: *http.Response) !http.StreamStatus {
    const pending: *Pending = @ptrCast(@alignCast(context));
    var limit: usize = 2048;
    while (pending.offset < pending.length) {
        const count = @min(limit, pending.length - pending.offset);
        const chunk = pending.bytes[pending.offset..][0..count];
        response.write_chunk(chunk) catch |err| {
            if (err != error.WouldBlock and err != error.ResponseDataTooLarge) return err;
            // A tiny ring or flow-control window can be smaller than one chunk.
            if (count == 1) return .pending;
            limit = count / 2;
            continue;
        };
        pending.offset += count;
    }
    response.end_chunks() catch |err| {
        if (err == error.WouldBlock) return .pending;
        return err;
    };
    pending.owner = null;
    return .done;
}

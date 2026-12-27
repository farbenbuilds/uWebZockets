//! Compare fragmented S3 response framing with a single buffered parse.
const std = @import("std");
const assert = std.debug.assert;
const http = @import("../client/http1.zig");
const retry_after_ms = @import("../client/retry_after.zig").retry_after_ms;

const max_input = 4096;
const max_wire = max_input + 128;

/// Counts survive the parser's borrowed view. The fixture clock starts at epoch.
pub const Summary = struct {
    streamed: usize,
    buffered: usize,
    retry_ms: ?u64,
};

/// Synthetic envelopes keep arbitrary binary bodies on the successful parsing path.
pub fn check(input: []const u8) void {
    if (input.len == 0 or input.len > max_input) return;
    const width = 1 + input[input.len - 1] % 31;
    if (std.mem.startsWith(u8, input, "HTTP/")) {
        _ = compare(input, width);
        return;
    }
    const mode = input[0] % 4;
    var storage: [max_wire]u8 = undefined;
    const wire = switch (mode) {
        0 => std.fmt.bufPrint(&storage, "HTTP/1.1 503 Busy\r\nRetry-After: {d}\r\n\r\n{s}", .{ input.len, input }),
        1 => std.fmt.bufPrint(&storage, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ input.len, input }),
        2 => std.fmt.bufPrint(&storage, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ input.len, input }),
        else => std.fmt.bufPrint(&storage, "HTTP/1.1 200 OK\r\n\r\n{s}", .{input}),
    } catch @panic("bounded HTTP response envelope");
    const result = compare(wire, width) orelse @panic("valid response rejected");
    if (mode == 0) {
        assert(result.buffered == input.len);
        assert(result.retry_ms == input.len * std.time.ms_per_s);
        return;
    }
    assert(result.streamed == input.len);
    if (mode == 1 or mode == 2) assert(compare(wire[0 .. wire.len - 1], width) == null);
}

/// Every emitted prefix must agree with buffered decoding before compaction.
pub fn compare(wire: []const u8, width: usize) ?Summary {
    assert(wire.len <= max_wire);
    assert(width > 0);
    var reference: [max_wire]u8 = undefined;
    @memcpy(reference[0..wire.len], wire);
    var buffered = http.Parser.init(max_wire, false);
    var expected = buffered.consume(&reference, wire.len);
    if (expected == .need_more) expected = buffered.finish_eof(&reference, wire.len);

    var parser = http.Parser.init(max_wire, false);
    parser.stream_limit = max_wire;
    var storage: [max_wire]u8 = undefined;
    var remaining = wire;
    var used: usize = 0;
    var sent: usize = 0;
    var result: http.Progress = .need_more;
    while (remaining.len != 0 and result == .need_more) {
        const size = @min(remaining.len, width);
        @memcpy(storage[used..][0..size], remaining[0..size]);
        used += size;
        remaining = remaining[size..];
        result = parser.consume(&storage, used);
        const bytes = parser.take_streamed(&storage);
        if (parser.status != 200) assert(bytes.len == 0);
        if (expected == .complete and bytes.len != 0) {
            assert(std.mem.startsWith(u8, expected.complete.body[sent..], bytes));
        }
        sent += bytes.len;
        assert(parser.take_streamed(&storage).len == 0);
        if (result == .need_more) used = parser.compact(&storage, used);
    }
    if (result == .need_more) result = parser.finish_eof(&storage, used);
    assert((result == .complete) == (expected == .complete));
    if (result != .complete) return null;
    const view = result.complete;
    assert(view.status == expected.complete.status);
    const delay = retry_after_ms(view.headers, 0);
    assert(delay == retry_after_ms(expected.complete.headers, 0));
    if (view.status == 200) {
        assert(view.body.len == 0);
        assert(sent == expected.complete.body.len);
    } else {
        assert(sent == 0);
        assert(std.mem.eql(u8, view.body, expected.complete.body));
    }
    return .{ .streamed = sent, .buffered = view.body.len, .retry_ms = delay };
}

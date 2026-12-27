const std = @import("std");
const trace = @import("fuzz_support").trace;
const assert = std.debug.assert;

const parent = "00-11111111111111111111111111111111-2222222222222222-01";

pub fn fuzz_one(input: []const u8) void {
    if (input.len > trace.max_tracestate + 1) return;
    if (trace.inbound(input, null)) |parsed| {
        const encoded = trace.format_traceparent(parsed.context) catch @panic("accepted invalid IDs");
        const decoded = trace.parse_traceparent(&encoded) catch @panic("invalid canonical traceparent");
        assert(std.mem.eql(u8, &parsed.context.trace_id, &decoded.trace_id));
        assert(std.mem.eql(u8, &parsed.context.span_id, &decoded.span_id));
        assert(parsed.context.flags == decoded.flags);
    }

    // Joining repeated state fields must agree with parsing the whole list.
    var headers = trace.Headers{};
    trace.add_header(&headers, "traceparent", parent);
    var members = std.mem.splitScalar(u8, input, ',');
    while (members.next()) |member| trace.add_header(&headers, "tracestate", member);
    const parsed = trace.extract(&headers) orelse @panic("tracestate invalidated the parent");
    var storage: [trace.max_tracestate]u8 = undefined;
    const state = trace.format_tracestate(input, &storage) catch |err| switch (err) {
        error.InvalidTracestate => "",
        error.NoSpaceLeft => @panic("valid state exceeds the header capacity"),
    };
    assert(std.mem.eql(u8, state, parsed.tracestate));
    trace.add_header(&headers, "Traceparent", input);
    assert(trace.extract(&headers) == null);
}

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    fuzz_one(data[0..size]);
    return 0;
}

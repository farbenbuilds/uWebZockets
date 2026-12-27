//! One outcome per fetch, including setup errors and terminal loop failures.
const std = @import("std");
const features = @import("module_options");
const types = @import("types.zig");
const method_name = @import("request.zig").method_name;
const metrics = @import("../observability/metrics.zig");
const trace = @import("../observability/trace.zig");
const clock = @import("../observability/clock.zig");

/// Only the wire copy carries the client span as the next hop's parent.
pub fn begin(io: std.Io, request: types.Request) types.Request {
    if (features.metrics) {
        if (request.metrics) |registry| metrics.add(registry, .client_calls, 1);
    }
    if (!features.trace) return request;
    const parent = request.trace_parent orelse return request;
    var outgoing = request;
    outgoing.trace_parent = trace.start(parent.worker, .{
        .name = method_name(request.method),
        .kind = .client,
        .parent = trace.parent(parent),
        .start_ns = clock.unix_ns(io),
    }) catch null; // Tracing is best effort. Never reuse the caller's span on failure.
    if (outgoing.trace_parent) |span| {
        _ = trace.attribute(span, "http.request.method", method_name(request.method));
        const length = if (request.source) |source| source.length else request.body.len;
        _ = trace.attribute_int(span, "http.request.body.size", length);
    }
    return outgoing;
}

/// Only bounded method, status and byte counts enter the trace.
pub fn finish(
    io: std.Io,
    outgoing: types.Request,
    response: ?types.ResponseView,
    drained_length: u64,
) void {
    const failed = if (response) |view| view.status >= 400 else true;
    if (features.metrics and failed) {
        if (outgoing.metrics) |registry| metrics.add(registry, .client_errors, 1);
    }
    if (!features.trace) return;
    const span = outgoing.trace_parent orelse return;
    if (response) |view| {
        _ = trace.attribute_int(span, "http.response.status_code", view.status);
        _ = trace.attribute_int(span, "http.response.body.size", drained_length + view.body.len);
    }
    trace.set_status(span, if (failed) .failed else .ok);
    trace.end(span, clock.unix_ns(io));
}

/// A rejection before slot ownership still counts as one failed attempt.
pub fn reject(io: std.Io, request: types.Request) void {
    finish(io, begin(io, request), null, 0);
}

//! A request owns one observation until completion or cancellation. Each
//! transport supplies the actual body bytes accepted by its response writer.
const std = @import("std");
const options = @import("module_options");
const Request = @import("../http/request.zig").Request;
const HttpMethod = @import("../router/radix.zig").HttpMethod;
const clock = @import("clock.zig");
const logging = @import("logging.zig");
const metrics = @import("metrics.zig");
const trace = @import("trace.zig");

/// Stable per-worker bindings. Absent on a router without instrumentation.
pub const Worker = struct {
    io: std.Io,
    registry: ?*metrics.Registry = null,
    scrape: ?*@import("scrape.zig").Pending = null,
    access_log: ?*logging.Ring = null,
    tracer: if (options.trace) ?*trace.Worker else void = if (options.trace) null else {},
};

/// Bounded request state retained by the stream, never by an owned clone.
pub const Exchange = struct {
    worker: ?*const Worker = null,
    started_ns: u64 = 0,
    bytes_sent: u64 = 0,
    span: if (options.trace) ?trace.Handle else void = if (options.trace) null else {},
    status: u16 = 0,
    protocol: Protocol = .http1,
};

/// The transport decides which lifetime owns the observation.
pub const Protocol = enum { http1, http2, http3 };

/// Never resolve host or interface names on the event loop.
pub fn format_ip(address: std.Io.net.IpAddress, storage: []u8) []const u8 {
    if (std.Io.net.Ip4Address.fromAny(address)) |ipv4| {
        const b = ipv4.bytes;
        return std.fmt.bufPrint(storage, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch "";
    }
    const ip: std.Io.net.Ip6Address.Unresolved = .{ .bytes = address.ip6.bytes, .interface_name = null };
    return std.fmt.bufPrint(storage, "{f}", .{ip}) catch "";
}

pub fn begin(observer: ?*const Worker, request: *Request, protocol: Protocol) void {
    const worker = observer orelse return;
    const exchange = &request.observation;
    if (exchange.worker != null) return;
    exchange.* = .{
        .worker = worker,
        .started_ns = clock.monotonic_ns(worker.io),
        .protocol = protocol,
    };
    if (options.metrics) {
        if (worker.registry) |registry| count_request(registry, protocol);
    }
    if (options.trace) {
        const tracer = worker.tracer orelse return;
        exchange.span = start_server(tracer, worker.io, request, protocol);
    }
}

fn count_request(registry: *metrics.Registry, protocol: Protocol) void {
    registry.add(.http_requests, 1);
    switch (protocol) {
        .http1 => {},
        .http2 => {
            metrics.add(registry, .http2_streams, 1);
            metrics.add(registry, .http2_streams_active, 1);
        },
        .http3 => metrics.add(registry, .http3_requests, 1),
    }
}

fn start_server(tracer: *trace.Worker, io: std.Io, request: *const Request, protocol: Protocol) ?trace.Handle {
    var fields: trace.Headers = .{};
    var entries = request.header_entries();
    while (entries.next()) |entry| trace.add_header(&fields, entry.name, entry.value);
    const method = if (HttpMethod.parse(request.method)) |known| known.name() else "_OTHER";
    // Invalid parent headers start a new root. A local entropy failure must
    // never reject traffic or synthesize a predictable ID.
    const handle = trace.start(tracer, .{
        .parent = trace.extract(&fields),
        .name = method,
        .kind = .server,
        .start_ns = clock.unix_ns(io),
    }) catch return null;
    _ = trace.attribute(handle, "http.request.method", method);
    _ = trace.attribute(handle, "http.route", "unmatched");
    _ = trace.attribute(handle, "network.protocol.version", switch (protocol) {
        .http1 => "1.1",
        .http2 => "2",
        .http3 => "3",
    });
    // Reserve completion attributes before handing the span to user code.
    _ = trace.attribute_int(handle, "http.response.status_code", 0);
    _ = trace.attribute_int(handle, "http.response.body.size", 0);
    _ = trace.attribute_int(handle, "uwz.latency_us", 0);
    return handle;
}

/// The caller passes only a matched route template, never a raw target.
pub fn route(request: *Request, template: []const u8) void {
    if (!options.trace) return;
    const span = request.observation.span orelse return;
    _ = trace.attribute(span, "http.route", template);
}

pub fn sent(request: *Request, count: u64) void {
    if (request.observation.worker == null) return;
    request.observation.bytes_sent +|= count;
}

/// Clear the owner before publishing, so a reset after completion is inert.
pub fn finish(request: *Request, status: u16, peer_ip: []const u8) void {
    complete(request, status, peer_ip, false);
}

/// Keep a committed response code. Use 499 for a close before any response.
pub fn abort(request: *Request, peer_ip: []const u8) void {
    const status = request.observation.status;
    complete(request, if (status == 0) 499 else status, peer_ip, true);
}

fn complete(request: *Request, status: u16, peer_ip: []const u8, aborted: bool) void {
    const worker = request.observation.worker orelse return;
    const exchange = request.observation;
    request.observation = .{};
    const now = clock.monotonic_ns(worker.io);
    const latency = (now -| exchange.started_ns) / std.time.ns_per_us;
    if (options.metrics) {
        if (worker.scrape) |pending| {
            if (pending.owner == request) pending.owner = null;
        }
        if (worker.registry) |registry| {
            metrics.observe_http(registry, status, latency, now / std.time.ns_per_us);
            if (exchange.protocol == .http2) metrics.subtract(registry, .http2_streams_active, 1);
        }
    }
    if (worker.access_log == null and (!options.trace or exchange.span == null)) return;
    const end_ns = clock.unix_ns(worker.io);
    if (worker.access_log) |ring| {
        const accepted = logging.enqueue(ring, .{
            .timestamp = @intCast(end_ns / std.time.ns_per_ms),
            .client_ip = peer_ip,
            .method = request.method,
            .path = request.path,
            .status = status,
            .bytes_sent = exchange.bytes_sent,
            .latency_us = latency,
            .trace_id = if (options.trace and exchange.span != null) exchange.span.?.context.trace_id else null,
            .span_id = if (options.trace and exchange.span != null) exchange.span.?.context.span_id else null,
        });
        if (options.metrics and !accepted) {
            if (worker.registry) |registry| metrics.add(registry, .access_log_drops, 1);
        }
    }
    if (!options.trace) return;
    const span = exchange.span orelse return;
    _ = trace.attribute_int(span, "http.response.status_code", status);
    _ = trace.attribute_int(span, "http.response.body.size", exchange.bytes_sent);
    _ = trace.attribute_int(span, "uwz.latency_us", latency);
    if (aborted) _ = trace.event(span, "cancelled", end_ns);
    trace.set_status(span, if (aborted or status >= 500) .failed else .ok);
    trace.end(span, end_ns);
}

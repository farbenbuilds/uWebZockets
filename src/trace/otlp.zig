//! Bounded OTLP/HTTP tracing. One exporter consumes one worker's span queue.
const std = @import("std");
const client = @import("../client/client.zig");
const tls = @import("../crypto/tls_client.zig");
const retry_after_ms = @import("../client/retry_after.zig").retry_after_ms;
const modules = @import("../modules/service.zig");
const clock = @import("../observability/clock.zig");
const trace = @import("../observability/trace.zig");
const codec = @import("codec.zig");
const log = std.log.scoped(.otlp);
const Http = client.client(1);
const Counter = std.atomic.Value(u64);

pub const Resource = codec.Resource;
pub const max_batch_size = codec.max_batch_size;
pub const max_request_bytes = codec.max_request_bytes;
pub const max_response_bytes = codec.max_response_bytes;
pub const encode = codec.encode;
pub const decode_response = codec.decode_response;

/// The TCP address is numeric. Host, SNI and verification use the same authority.
pub const Endpoint = struct {
    host: []const u8,
    authority: []const u8,
    ca_path: [:0]const u8,
    path: []const u8 = "/v1/traces",
    port: u16 = 4318,
};

/// The log destination omits request attributes and collector responses.
pub const Destination = union(enum) { https: Endpoint, development };

/// All strings remain borrowed through service deinitialization.
pub const Config = struct {
    resource: Resource,
    destination: Destination,
    flush_interval_ms: u32 = 1000,
    request_timeout_ms: u32 = 1000,
    shutdown_timeout_ms: u32 = 2000,
    initial_backoff_ms: u32 = 50,
    /// Limit local retries. Longer Retry-After delays still apply to later batches.
    max_backoff_ms: u32 = 5000,
    max_retries: u8 = 3,
    batch_size: u8 = max_batch_size,
};

/// Keep this value and the queue stable. Only the consumer updates the counters.
/// The worker can read attempts, accepted spans and trace.dropped concurrently.
pub const Exporter = struct {
    queue: *trace.Queue,
    config: Config,
    attempts: Counter = .init(0),
    sent: Counter = .init(0),
    thread: ?std.Thread = null,
    stopping: std.Io.Event = .unset,
    producers_done: std.Io.Event = .unset,
    io: std.Io = undefined,
    deadline_ms: u64 = 0,
};

/// A static discard sink. No service, client or thread is needed.
pub inline fn noop(_: []const trace.Span) void {}

/// Register before span-producing services so their stop hooks run first.
/// The export thread is independent of the server scheduler and event loop.
pub fn hooks(exporter: *Exporter) modules.ServiceHooks {
    return .{
        .name = "otlp",
        .context = exporter,
        .start = start,
        .stop = stop,
        .deinit = deinit,
    };
}

fn valid_endpoint(endpoint: Endpoint) bool {
    if (endpoint.port == 0 or endpoint.host.len > 64) return false;
    _ = std.Io.net.IpAddress.parse(endpoint.host, endpoint.port) catch return false;
    if (!client.request_writer.valid_authority(endpoint.authority)) return false;
    if (endpoint.ca_path.len == 0 or endpoint.ca_path.len > tls.max_ca_path_bytes) return false;
    if (std.mem.findScalar(u8, endpoint.ca_path, 0) != null) return false;
    if (endpoint.path.len > 2048) return false;
    return client.request_writer.valid_path(endpoint.path);
}

fn valid_config(config: Config) bool {
    if (!codec.valid_resource(config.resource)) return false;
    if (config.batch_size == 0 or config.batch_size > max_batch_size) return false;
    if (config.max_retries > 16 or config.flush_interval_ms == 0) return false;
    if (config.initial_backoff_ms == 0 or config.initial_backoff_ms > config.max_backoff_ms) {
        return false;
    }
    // The client has separate connect and post-connect timers.
    if (config.shutdown_timeout_ms < 2 or config.request_timeout_ms < 2) return false;
    return switch (config.destination) {
        .https => |endpoint| valid_endpoint(endpoint),
        .development => true,
    };
}

fn start(context: *anyopaque, worker: *const modules.WorkerContext) modules.ServiceError!void {
    const exporter: *Exporter = @ptrCast(@alignCast(context));
    if (exporter.thread != null or exporter.stopping.isSet()) return error.ServiceAlreadyStarted;
    if (exporter.queue.storage.len == 0) return error.InvalidConfiguration;
    if (!valid_config(exporter.config)) return error.InvalidConfiguration;
    exporter.io = worker.io;
    exporter.thread = std.Thread.spawn(.{}, consume, .{ exporter, worker.io }) catch |err| {
        log.warn("export thread startup failed: {s}", .{@errorName(err)});
        return error.Unexpected;
    };
}

fn stop(context: *anyopaque, worker: *const modules.WorkerContext) void {
    const exporter: *Exporter = @ptrCast(@alignCast(context));
    if (exporter.thread == null or exporter.stopping.isSet()) return;
    // Event.set publishes the deadline and interrupts any idle or retry wait.
    exporter.deadline_ms = now_ms(worker.io) +| exporter.config.shutdown_timeout_ms;
    exporter.stopping.set(worker.io);
}

fn deinit(context: *anyopaque) void {
    const exporter: *Exporter = @ptrCast(@alignCast(context));
    const thread = exporter.thread orelse return;
    std.debug.assert(exporter.stopping.isSet());
    // Service stop initiates cancellation. Only deinit follows the worker's
    // last completion, which can still have published a final query span.
    exporter.producers_done.set(exporter.io);
    thread.join();
    exporter.thread = null;
    // The thread may have hit its deadline before those callbacks ran.
    add(&exporter.queue.export_drops, trace.discard_pending(exporter.queue));
}

fn now_ms(io: std.Io) u64 {
    return clock.monotonic_ns(io) / std.time.ns_per_ms;
}

fn add(counter: *Counter, value: usize) void {
    counter.store(counter.load(.monotonic) +| value, .monotonic);
}

/// Return at the next poll or service lifecycle transition.
fn wait(event: *std.Io.Event, io: std.Io, duration_ms: u32) bool {
    event.waitTimeout(io, .{ .duration = .{
        .raw = .fromMilliseconds(duration_ms),
        .clock = .awake,
    } }) catch |err| switch (err) {
        error.Timeout => return true,
        error.Canceled => return false,
    };
    return true;
}

/// Collector throttling survives retries, exhausted batches and client recreation.
const Receiver = struct {
    http: ?Http = null,
    not_before_ms: u64 = 0,
};

fn consume(exporter: *Exporter, io: std.Io) void {
    var receiver: Receiver = .{};
    defer if (receiver.http) |*instance| instance.deinit();
    const config = exporter.config;
    const queue = exporter.queue;
    const limit = @min(config.batch_size, queue.storage.len);
    var spans: [max_batch_size]trace.Span = undefined;
    var flush_at = now_ms(io) +| config.flush_interval_ms;
    // This is the sole consumer loop. Service stop publishes its exit deadline.
    while (true) {
        // Acquire the final publication before sampling the queue, then
        // check the deadline against the batch that could actually be sent.
        const done = exporter.producers_done.isSet();
        const available = trace.pending(queue);
        const stopping = exporter.stopping.isSet();
        const now = now_ms(io);
        if (stopping and now >= exporter.deadline_ms) break;
        if (stopping and available == 0) {
            if (done) return;
            const remaining = exporter.deadline_ms - now;
            if (!wait(&exporter.producers_done, io, @intCast(@min(10, remaining)))) break;
            continue;
        }
        if (available != 0 and now < receiver.not_before_ms) {
            if (!wait_until(exporter, io, receiver.not_before_ms)) break;
            continue;
        }
        if (!stopping and available < limit and (available == 0 or now < flush_at)) {
            if (now >= flush_at) flush_at = now +| config.flush_interval_ms;
            // Poll full batches without adding a wakeup syscall to span completion.
            if (!wait(&exporter.stopping, io, @intCast(@min(10, flush_at - now)))) break;
            continue;
        }
        const batch = spans[0..@min(available, limit)];
        for (batch) |*span| {
            const found = trace.pop(queue, span);
            std.debug.assert(found);
        }
        const rejected = switch (config.destination) {
            .https => |endpoint| deliver(exporter, io, &receiver, endpoint, batch),
            .development => development(batch),
        };
        std.debug.assert(rejected <= batch.len);
        add(&queue.export_drops, rejected);
        add(&exporter.sent, batch.len - rejected);
        flush_at = now_ms(io) +| config.flush_interval_ms;
    }
    add(&queue.export_drops, trace.discard_pending(queue));
}

fn development(batch: []const trace.Span) usize {
    for (batch) |*span| {
        log.info("trace_id={s} span_id={s} name=\"{f}\" status={s} duration_ns={d}", .{
            std.fmt.bytesToHex(span.context.trace_id, .lower),
            std.fmt.bytesToHex(span.context.span_id, .lower),
            std.zig.fmtString(span.name[0..span.name_len]),
            @tagName(span.status),
            span.end_ns - span.start_ns,
        });
    }
    return 0;
}

/// An HTTP response can complete only part of a batch. Retrying that response
/// would duplicate the accepted spans. Retry-After takes precedence over jitter.
const Result = union(enum) {
    rejected: usize,
    retry: ?u64,
    permanent,
};

/// Holds only data independent of the client's borrowed response view.
const Capture = struct {
    io: std.Io,
    count: usize,
    result: Result = .permanent,
};

fn success_result(view: client.ResponseView, count: usize) Result {
    for (view.headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "Content-Type")) continue;
        if (!std.ascii.eqlIgnoreCase(header.value, "application/x-protobuf")) return .permanent;
        const rejected = decode_response(view.body, count) catch return .permanent;
        return .{ .rejected = rejected };
    }
    return .permanent;
}

fn complete(context: *anyopaque, outcome: client.FetchOutcome) void {
    const capture: *Capture = @ptrCast(@alignCast(context));
    capture.result = switch (outcome) {
        .response => |view| switch (view.status) {
            429, 502, 503, 504 => .{
                .retry = retry_after_ms(view.headers, clock.unix_ns(capture.io) / std.time.ns_per_ms),
            },
            200 => success_result(view, capture.count),
            else => .permanent,
        },
        .failure => |failure| switch (failure.kind) {
            .connect, .timeout, .closed => .{ .retry = null },
            .capacity, .tls, .protocol => .permanent,
        },
    };
}

fn request_budget(exporter: *const Exporter, now: u64) u32 {
    const config = exporter.config;
    // Even an already in-flight request must fit inside a new shutdown budget.
    const budget = @min(config.request_timeout_ms, config.shutdown_timeout_ms);
    if (!exporter.stopping.isSet()) return budget;
    return @intCast(@min(budget, exporter.deadline_ms -| now));
}

fn wait_until(exporter: *Exporter, io: std.Io, due: u64) bool {
    // A stop notification interrupts the first wait. Only sleep through a
    // retry that can still begin within the published shutdown budget.
    while (true) {
        const stopping = exporter.stopping.isSet();
        if (stopping and due >= exporter.deadline_ms) return false;
        const remaining = due -| now_ms(io);
        if (remaining == 0) return true;
        const duration: u32 = @intCast(@min(remaining, std.math.maxInt(u32)));
        if (!stopping) {
            if (!wait(&exporter.stopping, io, duration)) return false;
            continue;
        }
        std.Io.sleep(io, .fromMilliseconds(duration), .awake) catch return false;
    }
}

fn backoff_ms(io: std.Io, base_ms: u32, limit_ms: u32) u32 {
    var random: u32 = undefined;
    io.random(std.mem.asBytes(&random));
    const jitter_ms = random % (base_ms / 4 + 1);
    return @min(limit_ms, base_ms +| jitter_ms);
}

fn deliver(
    exporter: *Exporter,
    io: std.Io,
    receiver: *Receiver,
    endpoint: Endpoint,
    batch: []const trace.Span,
) usize {
    var payload: [max_request_bytes]u8 = undefined;
    const body = encode(batch, exporter.config.resource, &payload) catch return batch.len;
    const request = client.Request{
        .method = .post,
        .host = endpoint.host,
        .authority = endpoint.authority,
        .path = endpoint.path,
        .headers = &.{.{ .name = "Content-Type", .value = "application/x-protobuf" }},
        .body = body,
    };
    if (receiver.http == null) receiver.http = Http.init(io) catch return batch.len;
    const instance = &receiver.http.?;
    const config = exporter.config;
    var base_ms = config.initial_backoff_ms;
    for (0..config.max_retries + 1) |attempt| {
        const budget = request_budget(exporter, now_ms(io));
        if (budget < 2) break;
        const connect_ms = @max(1, budget / 4);
        var capture = Capture{ .io = io, .count = batch.len };
        add(&exporter.attempts, 1);
        instance.fetch(request, .{
            .port = endpoint.port,
            .tls = .{
                .verify = true,
                .ca_path = endpoint.ca_path,
                .server_name = endpoint.authority,
            },
            .connect_timeout_ms = connect_ms,
            .read_timeout_ms = budget - connect_ms,
            .response_body_capacity = max_response_bytes,
        }, &capture, complete) catch return batch.len;
        instance.run() catch {
            // A terminal loop failure invalidates the client, including its TLS cache.
            instance.deinit();
            receiver.http = null;
            return batch.len;
        };
        switch (capture.result) {
            .rejected => |count| return count,
            .permanent => return batch.len,
            .retry => |after| {
                if (after == null and attempt == config.max_retries) break;
                const delay = after orelse backoff_ms(io, base_ms, config.max_backoff_ms);
                // Round up to keep a fractional millisecond from shortening the delay.
                const now = clock.monotonic_ns(io);
                const due = ((now +| (std.time.ns_per_ms - 1)) / std.time.ns_per_ms) +| delay;
                if (after != null) receiver.not_before_ms = due;
                if (attempt == config.max_retries or delay > config.max_backoff_ms) break;
                if (!wait_until(exporter, io, due)) break;
                base_ms = @min(config.max_backoff_ms, base_ms *| 2);
            },
        }
    }
    return batch.len;
}

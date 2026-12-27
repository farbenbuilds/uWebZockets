//! Each worker owns one fixed registry. A scrape reads each scalar atomically
//! without making the worker wait for a reader or retry a contested update.
//! Like other live counters, adjacent samples can describe different instants.

const std = @import("std");
const options = @import("module_options");

pub const cache_line = 64;
/// Covers full-width integers, every enabled module and 64 finite packet buckets.
pub const render_capacity = if (S3Storage == void) 12 * 1024 else 16 * 1024;

/// Counter declarations differ between the two text protocols.
pub const Format = enum { prometheus, openmetrics };

/// Named counters exposed through the Prometheus rendering.
pub const Slot = enum(u8) {
    connections_accepted,
    connections_closed,
    http_requests,
    http_rejections,
    ws_messages,
    ws_compressed_messages,
    datagrams_received,
    datagrams_sent,
    datagrams_dropped,
    xdp_frames_received,
    xdp_frames_sent,
    xdp_kernel_bypass_fallbacks,
    kernel_bypass_active,
    sql_active,
    sql_idle,
    sql_waiting,
    sql_failed,
    sql_reconnects,
};

const slot_fields = std.meta.tags(Slot);

/// Additional scalar series. Slot and its storage retain their original shape
/// for callers which iterate the legacy development log or size a small scrape.
pub const Metric = enum(u8) {
    bytes_received,
    bytes_sent,
    write_queue_depth,
    http2_streams,
    http2_streams_active,
    quic_connections,
    http3_requests,
    sql_queries,
    sql_query_errors,
    client_calls,
    client_errors,
    s3_calls,
    s3_errors,
    jwks_calls,
    jwks_errors,
    jobs_enqueued,
    jobs_completed,
    jobs_failed,
    cache_hits,
    cache_misses,
    cache_evictions,
    trace_export_drops,
    access_log_drops,
    last_request_monotonic_us,
};

/// Capacity zero disables a module's pool series.
pub const Pool = enum(u8) { slab, ring, sql, s3, jobs };

/// The worker warning survives aggregation even when peers are idle.
const Occupancy = struct {
    active: u64 = 0,
    capacity: u64 = 0,
    worker_warning: u64 = 0,
};

/// Percent rounds down. The warning compares the exact ratio against 85%.
pub const Diagnostics = struct {
    active: u64,
    capacity: u64,
    percent: u8,
    enabled: bool,
    warning: bool,
};

const metric_fields = std.meta.tags(Metric);
const pool_fields = std.meta.tags(Pool);
// Pointer-only users of Registry need its layout even when the collector is
// disabled. Keep the rendering tables out of those binaries.
const status_class_count = 6;
const latency_bound_count = 16;
const ResponseCounts = [status_class_count]u64;
const LatencyBounds = [latency_bound_count]u64;
const status_classes: [status_class_count][]const u8 = .{ "1xx", "2xx", "3xx", "4xx", "5xx", "other" };
const latency_bounds_us: LatencyBounds = .{
    10,     25,     50,     100,     250,     500,     1_000,     2_500, 5_000,
    10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000,
};
// Large transfers and backoff can take several seconds.
const s3_latency_bounds_us: LatencyBounds = .{
    100,    250,     500,     1_000,   2_500,     5_000,     10_000,     25_000,
    50_000, 100_000, 250_000, 500_000, 1_000_000, 5_000_000, 30_000_000, 120_000_000,
};

/// Counts are disjoint on the request path. Rendering derives both cumulative
/// buckets and count from the same samples so +Inf always equals count.
const Histogram = struct {
    buckets: [latency_bound_count + 1]u64 = @splat(0),
    sum: u64 = 0,
};

/// The only permitted values of the S3 operation label.
pub const S3Operation = enum(u8) {
    get_object,
    put_object,
    delete_object,
    head_object,
    list_objects_v2,
    copy_object,
    create_multipart_upload,
    upload_part,
    complete_multipart_upload,
    abort_multipart_upload,
};

/// One logical operation including retries. Zero status means no HTTP response.
pub const S3Stats = struct {
    bytes_sent: u64,
    bytes_received: u64,
    elapsed_ns: u64,
    status: u16,
    retries: u8,
};

// A type-only switch keeps the disabled registry free of data symbols in debug builds.
const S3Storage = if (options.metrics and options.s3) S3Series else void;

/// Independent labels avoid multiplying the operation and status dimensions.
const S3Series = struct {
    operations: [std.meta.tags(S3Operation).len]u64 = @splat(0),
    responses: ResponseCounts = @splat(0),
    latency: Histogram = .{},
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    retries: u64 = 0,
};

/// Worker events beyond the existing enqueue and execution outcomes.
pub const JobEvent = enum(u8) { claimed, retried, dead, lease_expired };

/// One worker's latest observation of the shared database queue.
pub const JobQueue = struct {
    depth: u64,
    oldest_age_ms: u64,
};

const JobsStorage = if (options.metrics and options.jobs) JobsSeries else void;

/// Fixed series keep job IDs, kinds and payloads out of the scrape.
const JobsSeries = struct {
    events: [std.meta.tags(JobEvent).len]u64 = @splat(0),
    queue: JobQueue = .{ .depth = 0, .oldest_age_ms = 0 },
};

/// Fixed labels keep tool names, session identifiers and arguments out of scrapes.
pub const McpEvent = enum(u8) {
    session_opened,
    session_closed,
    call,
    failed,
    cancelled,
    dropped,
    rate_limited,
};

const McpStorage = if (options.metrics and options.mcp) [std.meta.tags(McpEvent).len]u64 else void;

/// One writer per registry. After publishing its address, use the accessors
/// below instead of copying live fields. Multiple scrapers can read in parallel.
pub const Registry = struct {
    counters: [std.meta.tags(Slot).len]u64 align(cache_line) = @splat(0),
    values: [std.meta.tags(Metric).len]u64 = @splat(0),
    responses: ResponseCounts = @splat(0),
    latency: Histogram = .{},
    s3: S3Storage = if (S3Storage == void) {} else .{},
    pools: [std.meta.tags(Pool).len]Occupancy = @splat(.{}),
    jobs: JobsStorage = if (JobsStorage == void) {} else .{},
    mcp: McpStorage = if (McpStorage == void) {} else @splat(0),

    pub fn add(self: *Registry, comptime which: Slot, delta: u64) void {
        increment(&self.counters[@backingInt(which)], delta);
    }

    pub fn set(self: *Registry, comptime which: Slot, value: u64) void {
        store(&self.counters[@backingInt(which)], value);
    }

    pub fn get(self: *const Registry, comptime which: Slot) u64 {
        return load(&self.counters[@backingInt(which)]);
    }

    /// Preserves the original Slot-only wire format. Use render for a full scrape.
    pub fn write_prometheus(
        self: *const Registry,
        histogram_buckets: ?[]const u64,
        buffer: []u8,
    ) error{NoSpaceLeft}![]const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        write_slots(&writer, self, .prometheus) catch return error.NoSpaceLeft;
        if (histogram_buckets) |buckets| {
            writer.writeAll("# TYPE uwz_latency_packets_bucket histogram\n") catch
                return error.NoSpaceLeft;
            write_packets(&writer, buckets, .legacy) catch return error.NoSpaceLeft;
        }
        return writer.buffered();
    }
};

fn load(value: *const u64) u64 {
    if (@import("builtin").single_threaded) return value.*;
    return @atomicLoad(u64, value, .monotonic);
}

fn store(target: *u64, value: u64) void {
    if (@import("builtin").single_threaded) {
        target.* = value;
        return;
    }
    @atomicStore(u64, target, value, .monotonic);
}

// The worker is the only writer. A saturating load and store avoid a CAS loop.
fn increment(target: *u64, delta: u64) void {
    store(target, load(target) +| delta);
}

pub fn add(registry: *Registry, comptime metric: Metric, delta: u64) void {
    increment(&registry.values[@backingInt(metric)], delta);
}

pub fn subtract(registry: *Registry, comptime metric: Metric, delta: u64) void {
    if (comptime !is_gauge(metric) or metric == .last_request_monotonic_us) {
        @compileError("Only occupancy gauges can decrease");
    }
    set(registry, metric, get(registry, metric) -| delta);
}

pub fn set(registry: *Registry, comptime metric: Metric, value: u64) void {
    const target = &registry.values[@backingInt(metric)];
    if (metric == .last_request_monotonic_us and value <= load(target)) return;
    store(target, value);
}

pub fn get(registry: *const Registry, comptime metric: Metric) u64 {
    return load(&registry.values[@backingInt(metric)]);
}

fn is_gauge(comptime metric: Metric) bool {
    return switch (metric) {
        .write_queue_depth, .http2_streams_active, .last_request_monotonic_us => true,
        else => false,
    };
}

/// The transport counts a request on receipt. This records completion only.
pub fn observe_http(registry: *Registry, status: u16, latency_us: u64, now_us: u64) void {
    observe_result(&registry.responses, &registry.latency, status, latency_us, &latency_bounds_us);
    set(registry, .last_request_monotonic_us, now_us);
}

/// A retry is part of one completion. Leave the server's idle clock untouched.
pub fn observe_s3(registry: *Registry, operation: S3Operation, stats: S3Stats) void {
    if (S3Storage == void) return;
    const s3 = &registry.s3;
    increment(&s3.operations[@backingInt(operation)], 1);
    increment(&s3.bytes_sent, stats.bytes_sent);
    increment(&s3.bytes_received, stats.bytes_received);
    increment(&s3.retries, stats.retries);
    const latency_us = stats.elapsed_ns / std.time.ns_per_us;
    observe_result(&s3.responses, &s3.latency, stats.status, latency_us, &s3_latency_bounds_us);
}

// Inline both updates to erase disabled calls even in debug builds.
/// A single recovery batch can account for several expired leases.
pub inline fn add_jobs(registry: *Registry, event: JobEvent, delta: u64) void {
    if (JobsStorage == void) return;
    increment(&registry.jobs.events[@backingInt(event)], delta);
}

/// A worker can close multiple sessions in one expiry or shutdown pass.
pub inline fn add_mcp(registry: *Registry, event: McpEvent, delta: u64) void {
    if (McpStorage == void) return;
    increment(&registry.mcp[@backingInt(event)], delta);
}

/// Replace the last poll's gauges, clearing stale age when the queue drains.
pub inline fn set_jobs_queue(registry: *Registry, queue: JobQueue) void {
    if (JobsStorage == void) return;
    store(&registry.jobs.queue.depth, queue.depth);
    store(&registry.jobs.queue.oldest_age_ms, if (queue.depth == 0) 0 else queue.oldest_age_ms);
}

fn observe_result(
    responses: *ResponseCounts,
    latency: *Histogram,
    status: u16,
    latency_us: u64,
    bounds: *const LatencyBounds,
) void {
    const class = switch (status) {
        100...599 => status / 100 - 1,
        else => status_classes.len - 1,
    };
    increment(&responses[class], 1);
    const bucket = for (bounds, 0..) |upper, index| {
        if (latency_us <= upper) break index;
    } else bounds.len;
    increment(&latency.buckets[bucket], 1);
    increment(&latency.sum, latency_us);
}

/// The owner publishes occupancy. Capacity zero clears a disabled pool.
pub fn set_pool(registry: *Registry, pool: Pool, active: u64, capacity: u64) void {
    const state = &registry.pools[@backingInt(pool)];
    store(&state.capacity, capacity);
    store(&state.active, @min(active, capacity));
    store(&state.worker_warning, 0);
}

/// Replace one connection's contribution to the worker's queued byte gauge.
pub fn update_write_queue(registry: *Registry, previous: usize, current: usize) void {
    const pending = get(registry, .write_queue_depth) -| previous;
    const updated = pending +| current;
    set(registry, .write_queue_depth, updated);
    store(&registry.pools[@backingInt(Pool.ring)].active, updated);
}

pub fn diagnostics(registry: *const Registry, pool: Pool) Diagnostics {
    const state = &registry.pools[@backingInt(pool)];
    const capacity = load(&state.capacity);
    const active = @min(load(&state.active), capacity);
    const scaled = @as(u128, active) * 100;
    return .{
        .active = active,
        .capacity = capacity,
        .percent = if (capacity == 0) 0 else @intCast(scaled / capacity),
        .enabled = capacity != 0,
        .warning = scaled > @as(u128, capacity) * 85 or load(&state.worker_warning) != 0,
    };
}

/// Merge a live worker into a scrape-owned registry initialized to .{}.
/// Occupancies add, while timestamps and boolean flags take the maximum.
pub fn merge(target: *Registry, worker: *const Registry) void {
    std.debug.assert(target != worker);
    inline for (slot_fields) |slot| {
        const value = worker.get(slot);
        if (slot == .kernel_bypass_active) {
            target.set(slot, @max(target.get(slot), value));
        } else {
            target.add(slot, value);
        }
    }
    inline for (metric_fields) |metric| {
        const value = get(worker, metric);
        if (metric == .last_request_monotonic_us) {
            set(target, metric, value);
        } else {
            add(target, metric, value);
        }
    }
    merge_counts(&target.responses, &worker.responses);
    merge_histogram(&target.latency, &worker.latency);
    if (McpStorage != void) merge_counts(&target.mcp, &worker.mcp);
    if (S3Storage != void) {
        merge_counts(&target.s3.operations, &worker.s3.operations);
        merge_counts(&target.s3.responses, &worker.s3.responses);
        merge_histogram(&target.s3.latency, &worker.s3.latency);
        increment(&target.s3.bytes_sent, load(&worker.s3.bytes_sent));
        increment(&target.s3.bytes_received, load(&worker.s3.bytes_received));
        increment(&target.s3.retries, load(&worker.s3.retries));
    }
    if (JobsStorage != void) {
        merge_counts(&target.jobs.events, &worker.jobs.events);
        // Workers observe the same database queue, so summing would count it once per worker.
        const out = &target.jobs.queue;
        const in = &worker.jobs.queue;
        set_jobs_queue(target, .{
            .depth = @max(load(&out.depth), load(&in.depth)),
            .oldest_age_ms = @max(load(&out.oldest_age_ms), load(&in.oldest_age_ms)),
        });
    }
    for (pool_fields, &target.pools) |pool, *out| {
        const reading = diagnostics(worker, pool);
        increment(&out.capacity, reading.capacity);
        increment(&out.active, reading.active);
        if (reading.warning) store(&out.worker_warning, 1);
    }
}

fn merge_counts(target: []u64, worker: []const u64) void {
    std.debug.assert(target.len == worker.len);
    for (target, worker) |*out, *in| increment(out, load(in));
}

fn merge_histogram(target: *Histogram, worker: *const Histogram) void {
    merge_counts(&target.buckets, &worker.buckets);
    increment(&target.sum, load(&worker.sum));
}

pub fn metric_name(comptime which: Slot) []const u8 {
    const tag = @tagName(which);
    return switch (which) {
        .kernel_bypass_active, .sql_active, .sql_idle, .sql_waiting, .sql_failed => "uwz_" ++ tag,
        else => "uwz_" ++ tag ++ "_total",
    };
}

pub fn metric_kind(comptime which: Slot) []const u8 {
    return switch (which) {
        .kernel_bypass_active, .sql_active, .sql_idle, .sql_waiting, .sql_failed => "gauge",
        else => "counter",
    };
}

/// Writes the complete exposition to caller storage. Discard the entire prefix
/// on NoSpaceLeft. The optional eBPF snapshot counts packet lengths by
/// floor(log2(length)), including zero in bucket zero and overflow in the last.
pub fn render(
    registry: *const Registry,
    format: Format,
    histogram_buckets: ?[]const u64,
    buffer: []u8,
) error{NoSpaceLeft}![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    write_slots(&writer, registry, format) catch return error.NoSpaceLeft;
    inline for (metric_fields) |metric| {
        const name = "uwz_" ++ @tagName(metric);
        const value = get(registry, metric);
        if (comptime is_gauge(metric)) {
            write_gauge(&writer, name, value) catch return error.NoSpaceLeft;
        } else {
            write_counter(&writer, format, name, value) catch return error.NoSpaceLeft;
        }
    }
    write_responses(&writer, format, "uwz_http_responses", &registry.responses) catch
        return error.NoSpaceLeft;
    write_latency(
        &writer,
        "uwz_http_latency_microseconds",
        &registry.latency,
        &latency_bounds_us,
    ) catch return error.NoSpaceLeft;
    if (S3Storage != void) write_s3(&writer, format, &registry.s3) catch return error.NoSpaceLeft;
    if (JobsStorage != void) {
        write_jobs(&writer, format, &registry.jobs) catch return error.NoSpaceLeft;
    }
    if (McpStorage != void) {
        write_mcp(&writer, format, &registry.mcp) catch return error.NoSpaceLeft;
    }
    write_pools(&writer, registry) catch return error.NoSpaceLeft;
    if (histogram_buckets) |buckets| {
        writer.writeAll("# TYPE uwz_latency_packets histogram\n") catch return error.NoSpaceLeft;
        write_packets(&writer, buckets, .xdp) catch return error.NoSpaceLeft;
    }
    if (format == .openmetrics) writer.writeAll("# EOF\n") catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn write_slots(writer: *std.Io.Writer, registry: *const Registry, format: Format) !void {
    inline for (slot_fields) |slot| {
        if (comptime std.mem.eql(u8, metric_kind(slot), "gauge")) {
            try write_gauge(writer, metric_name(slot), registry.get(slot));
        } else {
            try write_counter(writer, format, "uwz_" ++ @tagName(slot), registry.get(slot));
        }
    }
}

fn write_gauge(writer: *std.Io.Writer, name: []const u8, value: u64) !void {
    try writer.print("# TYPE {s} gauge\n{s} {d}\n", .{ name, name, value });
}

fn write_counter_type(writer: *std.Io.Writer, format: Format, name: []const u8) !void {
    const suffix: []const u8 = if (format == .openmetrics) "" else "_total";
    try writer.print("# TYPE {s}{s} counter\n", .{ name, suffix });
}

fn write_counter(writer: *std.Io.Writer, format: Format, name: []const u8, value: u64) !void {
    try write_counter_type(writer, format, name);
    try writer.print("{s}_total {d}\n", .{ name, value });
}

fn write_jobs(writer: *std.Io.Writer, format: Format, jobs: *const JobsSeries) !void {
    inline for (comptime std.meta.tags(JobEvent), &jobs.events) |event, *value| {
        try write_counter(writer, format, "uwz_jobs_" ++ @tagName(event), load(value));
    }
    try write_gauge(writer, "uwz_jobs_queue_depth", load(&jobs.queue.depth));
    try write_gauge(writer, "uwz_jobs_oldest_age_ms", load(&jobs.queue.oldest_age_ms));
}

fn write_mcp(writer: *std.Io.Writer, format: Format, counts: *const McpStorage) !void {
    try write_counter_type(writer, format, "uwz_mcp_events");
    for (std.meta.tags(McpEvent), counts) |event, *value| {
        try writer.print("uwz_mcp_events_total{{event=\"{s}\"}} {d}\n", .{
            @tagName(event), load(value),
        });
    }
}

fn write_s3(writer: *std.Io.Writer, format: Format, s3: *const S3Series) !void {
    try write_counter_type(writer, format, "uwz_s3_operations");
    for (std.meta.tags(S3Operation), &s3.operations) |operation, *value| {
        try writer.print("uwz_s3_operations_total{{operation=\"{s}\"}} {d}\n", .{
            @tagName(operation), load(value),
        });
    }
    try write_counter(writer, format, "uwz_s3_bytes_sent", load(&s3.bytes_sent));
    try write_counter(writer, format, "uwz_s3_bytes_received", load(&s3.bytes_received));
    try write_counter(writer, format, "uwz_s3_retries", load(&s3.retries));
    try write_responses(writer, format, "uwz_s3_responses", &s3.responses);
    try write_latency(writer, "uwz_s3_latency_microseconds", &s3.latency, &s3_latency_bounds_us);
}

fn write_responses(
    writer: *std.Io.Writer,
    format: Format,
    name: []const u8,
    responses: *const ResponseCounts,
) !void {
    try write_counter_type(writer, format, name);
    for (status_classes, responses) |class, *value| {
        try writer.print("{s}_total{{class=\"{s}\"}} {d}\n", .{ name, class, load(value) });
    }
}

fn write_latency(
    writer: *std.Io.Writer,
    name: []const u8,
    latency: *const Histogram,
    bounds: *const LatencyBounds,
) !void {
    try writer.print("# TYPE {s} histogram\n", .{name});
    var count: u64 = 0;
    for (bounds, 0..) |upper, index| {
        count +|= load(&latency.buckets[index]);
        try writer.print("{s}_bucket{{le=\"{d}\"}} {d}\n", .{ name, upper, count });
    }
    count +|= load(&latency.buckets[bounds.len]);
    try writer.print("{s}_bucket{{le=\"+Inf\"}} {d}\n", .{ name, count });
    try writer.print("{s}_sum {d}\n", .{ name, load(&latency.sum) });
    try writer.print("{s}_count {d}\n", .{ name, count });
}

fn write_pools(writer: *std.Io.Writer, registry: *const Registry) !void {
    inline for (pool_fields) |pool| {
        const reading = diagnostics(registry, pool);
        const prefix = switch (pool) {
            .slab, .ring => "uwz_" ++ @tagName(pool),
            else => "uwz_" ++ @tagName(pool) ++ "_pool",
        };
        if (reading.enabled or pool == .slab or pool == .ring) {
            const name = switch (pool) {
                .slab => "uwz_active_connections",
                .ring => "uwz_ring_occupancy",
                else => prefix ++ "_active",
            };
            try write_gauge(writer, name, reading.active);
            try write_gauge(writer, prefix ++ "_capacity", reading.capacity);
            try write_gauge(writer, prefix ++ "_saturation_percent", reading.percent);
            try write_gauge(writer, prefix ++ "_warning", @intFromBool(reading.warning));
        }
    }
}

/// Legacy bounds start at zero. XDP folds zero and one into the same bucket.
const PacketLayout = enum { legacy, xdp };

fn write_packets(writer: *std.Io.Writer, buckets: []const u64, layout: PacketLayout) !void {
    // The map retains bucket counts only. No exact sum is available, so the
    // optional OpenMetrics sum/count pair is absent and +Inf carries the count.
    var cumulative: u64 = 0;
    // uwz_latency_bpf.c caps the final index, so only +Inf includes that bucket.
    const first_exponent: usize = if (layout == .xdp) 1 else 0;
    const finite_buckets = @min(buckets.len, 65) -| first_exponent;
    for (buckets[0..finite_buckets], first_exponent..) |count, exponent| {
        cumulative +|= count;
        const upper: u64 = if (exponent < 64)
            (@as(u64, 1) << @intCast(exponent)) - 1
        else
            std.math.maxInt(u64);
        try writer.print("uwz_latency_packets_bucket{{le=\"{d}\"}} {d}\n", .{ upper, cumulative });
    }
    for (buckets[finite_buckets..]) |count| cumulative +|= count;
    try writer.print("uwz_latency_packets_bucket{{le=\"+Inf\"}} {d}\n", .{cumulative});
}

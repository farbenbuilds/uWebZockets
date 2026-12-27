//! Each worker owns one fixed registry. A scrape reads each scalar atomically
//! without making the worker wait for a reader or retry a contested update.
//! Like other live counters, adjacent samples can describe different instants.

const std = @import("std");

pub const cache_line = 64;
/// Covers full-width integers, every enabled pool and 64 finite packet buckets.
pub const render_capacity = 12 * 1024;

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
const status_classes: [status_class_count][]const u8 = .{ "1xx", "2xx", "3xx", "4xx", "5xx", "other" };
const latency_bounds_us: [latency_bound_count]u64 = .{
    10,     25,     50,     100,     250,     500,     1_000,     2_500, 5_000,
    10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000,
};

/// Counts are disjoint on the request path. Rendering derives both cumulative
/// buckets and count from the same samples so +Inf always equals count.
const Histogram = struct {
    buckets: [latency_bound_count + 1]u64 = @splat(0),
    sum: u64 = 0,
};

/// One writer per registry. After publishing its address, use the accessors
/// below instead of copying live fields. Multiple scrapers can read in parallel.
pub const Registry = struct {
    counters: [std.meta.tags(Slot).len]u64 align(cache_line) = @splat(0),
    values: [std.meta.tags(Metric).len]u64 = @splat(0),
    responses: [status_class_count]u64 = @splat(0),
    latency: Histogram = .{},
    pools: [std.meta.tags(Pool).len]Occupancy = @splat(.{}),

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
    const class = switch (status) {
        100...599 => status / 100 - 1,
        else => status_classes.len - 1,
    };
    increment(&registry.responses[class], 1);
    const bucket = for (latency_bounds_us, 0..) |upper, index| {
        if (latency_us <= upper) break index;
    } else latency_bounds_us.len;
    increment(&registry.latency.buckets[bucket], 1);
    increment(&registry.latency.sum, latency_us);
    set(registry, .last_request_monotonic_us, now_us);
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
    for (&target.responses, &worker.responses) |*out, *in| increment(out, load(in));
    for (&target.latency.buckets, &worker.latency.buckets) |*out, *in| increment(out, load(in));
    increment(&target.latency.sum, load(&worker.latency.sum));
    for (pool_fields, &target.pools) |pool, *out| {
        const reading = diagnostics(worker, pool);
        increment(&out.capacity, reading.capacity);
        increment(&out.active, reading.active);
        if (reading.warning) store(&out.worker_warning, 1);
    }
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
    write_http(&writer, registry, format) catch return error.NoSpaceLeft;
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

fn write_http(writer: *std.Io.Writer, registry: *const Registry, format: Format) !void {
    try write_counter_type(writer, format, "uwz_http_responses");
    for (status_classes, &registry.responses) |class, *value| {
        try writer.print("uwz_http_responses_total{{class=\"{s}\"}} {d}\n", .{
            class, load(value),
        });
    }

    try writer.writeAll("# TYPE uwz_http_latency_microseconds histogram\n");
    var count: u64 = 0;
    for (latency_bounds_us, 0..) |upper, index| {
        count +|= load(&registry.latency.buckets[index]);
        try writer.print("uwz_http_latency_microseconds_bucket{{le=\"{d}\"}} {d}\n", .{
            upper, count,
        });
    }
    count +|= load(&registry.latency.buckets[latency_bounds_us.len]);
    try writer.print("uwz_http_latency_microseconds_bucket{{le=\"+Inf\"}} {d}\n", .{count});
    try writer.print("uwz_http_latency_microseconds_sum {d}\n", .{load(&registry.latency.sum)});
    try writer.print("uwz_http_latency_microseconds_count {d}\n", .{count});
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

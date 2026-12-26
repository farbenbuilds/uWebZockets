//! Application modules supply timestamps and lifetimes. Only operation tags
//! cross this boundary, keeping keys, bucket names and payloads out of spans.
const options = @import("module_options");
const counters = @import("metrics.zig");
const trace = @import("trace.zig");

/// Borrow a worker's registry and tracer. Parent state is copied during begin.
pub const Binding = struct {
    metrics: if (options.metrics) ?*counters.Registry else void = if (options.metrics) null else {},
    tracer: if (options.trace) ?*trace.Worker else void = if (options.trace) null else {},
    parent: if (options.trace) ?trace.Parent else void = if (options.trace) null else {},
};

/// One unit of work, including its lifetime across asynchronous callbacks.
pub const Operation = enum {
    s3_get_object,
    s3_put_object,
    s3_delete_object,
    s3_head_object,
    s3_list_objects,
    job_enqueue,
    job_execute,
};

pub const Outcome = enum { ok, failed };
pub const CacheResult = enum { hit, miss, eviction };

/// Keep in the caller's operation slot until finish. Pass span to a nested
/// client call, or serialize its context when enqueuing for another worker.
pub const Activity = struct {
    operation: ?Operation,
    metrics: if (options.metrics) ?*counters.Registry else void = if (options.metrics) null else {},
    span: if (options.trace) ?trace.Handle else void = if (options.trace) null else {},
};

fn start_span(binding: Binding, name: []const u8, kind: trace.Kind, start_ns: u64) ?trace.Handle {
    return trace.start(binding.tracer orelse return null, .{
        .name = name,
        .kind = kind,
        .parent = binding.parent,
        .start_ns = start_ns,
    }) catch null; // Diagnostics are best effort, even on entropy failure.
}

/// Start with Unix nanoseconds. A missing tracer still permits metric updates.
pub fn begin(binding: Binding, operation: Operation, start_ns: u64) Activity {
    var activity = Activity{ .operation = operation, .metrics = binding.metrics };
    if (options.metrics) {
        if (binding.metrics) |registry| switch (operation) {
            .job_enqueue, .job_execute => {},
            else => counters.add(registry, .s3_calls, 1),
        };
    }
    if (!options.trace) return activity;
    const name: []const u8 = switch (operation) {
        .s3_get_object => "s3.GetObject",
        .s3_put_object => "s3.PutObject",
        .s3_delete_object => "s3.DeleteObject",
        .s3_head_object => "s3.HeadObject",
        .s3_list_objects => "s3.ListObjectsV2",
        .job_enqueue => "job.enqueue",
        .job_execute => "job.execute",
    };
    const kind: trace.Kind = switch (operation) {
        .job_enqueue => .producer,
        .job_execute => .consumer,
        else => .client,
    };
    activity.span = start_span(binding, name, kind, start_ns);
    return activity;
}

/// Close the slot before publishing. Repeated completion of the same slot is inert.
pub fn finish(activity: *Activity, outcome: Outcome, end_ns: u64) void {
    const operation = activity.operation orelse return;
    activity.operation = null;
    if (options.metrics) {
        if (activity.metrics) |registry| count_outcome(registry, operation, outcome);
    }
    if (!options.trace) return;
    const span = activity.span orelse return;
    activity.span = null;
    trace.set_status(span, if (outcome == .ok) .ok else .failed);
    trace.end(span, end_ns);
}

fn count_outcome(registry: *counters.Registry, operation: Operation, outcome: Outcome) void {
    switch (operation) {
        .job_enqueue, .job_execute => {
            if (outcome == .failed) return counters.add(registry, .jobs_failed, 1);
            if (operation == .job_enqueue) return counters.add(registry, .jobs_enqueued, 1);
            counters.add(registry, .jobs_completed, 1);
        },
        else => if (outcome == .failed) counters.add(registry, .s3_errors, 1),
    }
}

/// Cache results are known only after lookup. Misses are normal completions.
pub fn cache(binding: Binding, result: CacheResult, start_ns: u64, end_ns: u64) void {
    if (options.metrics) {
        if (binding.metrics) |registry| switch (result) {
            .hit => counters.add(registry, .cache_hits, 1),
            .miss => counters.add(registry, .cache_misses, 1),
            .eviction => counters.add(registry, .cache_evictions, 1),
        };
    }
    if (!options.trace) return;
    const name: []const u8 = switch (result) {
        .hit => "cache.hit",
        .miss => "cache.miss",
        .eviction => "cache.eviction",
    };
    const span = start_span(binding, name, .internal, start_ns) orelse return;
    trace.set_status(span, .ok);
    trace.end(span, end_ns);
}

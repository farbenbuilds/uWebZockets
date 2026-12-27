//! Bounded access logging. Workers only format and publish to caller-owned slots.
//! Drain manually with read or start one consumer for asynchronous file I/O.
const std = @import("std");
const redaction = @import("redaction.zig");
const modules = @import("../modules/service.zig");
const Writer = std.Io.Writer;
const Atomic = std.atomic.Value;
const assert = std.debug.assert;

pub const max_line_bytes = 2048;
pub const max_depth = 16384;
pub const max_fields = 16;
pub const max_name_bytes = 64;

/// Production JSON Lines or a terminal-safe development record.
pub const Format = enum { json, human };

/// Names are copied at initialization and apply to built-in and additional fields.
pub const Options = struct {
    secret_fields: []const []const u8 = &.{},
    format: Format = .json,
};

/// Opt-in metadata. Only include explicitly selected, non-sensitive values.
pub const Field = struct {
    name: []const u8,
    value: []const u8,
};

/// All slices are borrowed only until enqueue returns. Timestamp is Unix milliseconds.
pub const Record = struct {
    client_ip: []const u8,
    method: []const u8,
    path: []const u8,
    fields: []const Field = &.{},
    timestamp: i64,
    bytes_sent: u64,
    latency_us: u64,
    trace_id: ?[16]u8 = null,
    span_id: ?[8]u8 = null,
    status: u16,
};

/// Fixed storage for a complete line including its trailing newline.
pub const Line = struct {
    bytes: [max_line_bytes]u8 = undefined,
    len: usize = 0,
};

/// A copied secret field name keeps configuration lifetimes out of the worker.
const Secret = struct {
    bytes: [max_name_bytes]u8,
    len: usize,
};

const publishing: u8 = 1;
const closed: u8 = 2;

/// Prefer one ring per worker. Concurrent producers drop on contention.
/// Keep both this object and its slots stable until all users have stopped.
pub const Ring = struct {
    slots: []Line,
    secrets: [max_fields]Secret = undefined,
    secret_count: usize,
    format: Format,
    write_index: usize = 0,
    read_index: usize = 0,
    lost: Atomic(u64) = .init(0),
    failed_writes: Atomic(u64) = .init(0),
    count: Atomic(usize) = .init(0),
    producer: Atomic(u8) = .init(0),
    reading: Atomic(bool) = .init(false),
};

pub const InitError = error{ InvalidCapacity, InvalidSecretField };

/// Initialize in place before starting workers. Empty or oversized queues are rejected.
pub fn init(ring: *Ring, slots: []Line, options: Options) InitError!void {
    if (slots.len == 0 or slots.len > max_depth) return error.InvalidCapacity;
    if (options.secret_fields.len > max_fields) return error.InvalidSecretField;
    for (options.secret_fields) |name| {
        if (!valid_name(name)) return error.InvalidSecretField;
    }
    ring.* = .{
        .slots = slots,
        .secret_count = options.secret_fields.len,
        .format = options.format,
    };
    for (options.secret_fields, 0..) |name, i| {
        @memcpy(ring.secrets[i].bytes[0..name.len], name);
        ring.secrets[i].len = name.len;
    }
}

/// A full, closed or busy queue and invalid or oversized records drop the newest line.
/// A producer never waits for a slot or invokes the sink.
pub fn enqueue(ring: *Ring, record: Record) bool {
    if (ring.producer.cmpxchgStrong(0, publishing, .acquire, .monotonic) != null) {
        return drop(ring);
    }
    defer _ = ring.producer.fetchAnd(~publishing, .release);
    if (pending(ring) == ring.slots.len) return drop(ring);
    if (record.fields.len > max_fields) return drop(ring);

    const slot = &ring.slots[ring.write_index];
    var writer = Writer.fixed(&slot.bytes);
    encode(&writer, ring, &record) catch return drop(ring);
    slot.len = writer.end;
    assert(slot.len <= max_line_bytes);
    assert(slot.bytes[slot.len - 1] == '\n');
    ring.write_index = (ring.write_index + 1) % ring.slots.len;
    // Only a complete, redacted record can become visible to the reader.
    _ = ring.count.fetchAdd(1, .release);
    return true;
}

/// Copy the next line into independent storage. Returns null if empty or in use
/// by another reader, including the background consumer.
pub fn read(ring: *Ring, line: *Line) ?[]const u8 {
    if (ring.reading.swap(true, .acquire)) return null;
    defer ring.reading.store(false, .release);
    return take(ring, line);
}

fn take(ring: *Ring, line: *Line) ?[]const u8 {
    if (pending(ring) == 0) return null;
    const slot = &ring.slots[ring.read_index];
    assert(slot.len <= max_line_bytes);
    assert(slot.bytes[slot.len - 1] == '\n');
    line.len = slot.len;
    @memcpy(line.bytes[0..slot.len], slot.bytes[0..slot.len]);
    ring.read_index = (ring.read_index + 1) % ring.slots.len;
    // Reclaim the slot before a sink can stall.
    _ = ring.count.fetchSub(1, .release);
    return line.bytes[0..line.len];
}

/// Snapshot of published lines, excluding an in-flight sink write.
pub fn pending(ring: *const Ring) usize {
    const count = ring.count.load(.acquire);
    assert(count <= ring.slots.len);
    return count;
}

/// Saturating total of producer drops and failed sink writes.
pub fn dropped(ring: *const Ring) u64 {
    return ring.lost.load(.monotonic) +| ring.failed_writes.load(.monotonic);
}

fn drop(ring: *Ring) bool {
    var previous = ring.lost.load(.monotonic);
    // A strong CAS can only fail if a concurrent drop moved us closer to saturation.
    while (previous < std.math.maxInt(u64)) {
        previous = ring.lost.cmpxchgStrong(
            previous,
            previous + 1,
            .monotonic,
            .monotonic,
        ) orelse break;
    }
    return false;
}

fn valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.') continue;
        return false;
    }
    return true;
}

const redacted = "[REDACTED]";

fn configured(ring: *const Ring, name: []const u8) bool {
    for (ring.secrets[0..ring.secret_count]) |*secret| {
        if (std.ascii.eqlIgnoreCase(secret.bytes[0..secret.len], name)) return true;
    }
    return false;
}

fn field_value(ring: *const Ring, field: Field) []const u8 {
    if (redaction.sensitive(field.name)) return redacted;
    if (configured(ring, field.name)) return redacted;
    return field.value;
}

/// Only inspect a bounded prefix, even when a caller passes a very long query.
fn path_only(target: []const u8) []const u8 {
    const prefix = target[0..@min(target.len, max_line_bytes)];
    const end = std.mem.findAny(u8, prefix, "?#") orelse return target;
    return prefix[0..end];
}

fn quoted(writer: *Writer, value: []const u8) Writer.Error!void {
    if (value.len > max_line_bytes) return error.WriteFailed;
    // The Unicode escaper assumes valid UTF-8. Escape terminal controls in both formats.
    if (!std.unicode.utf8ValidateSlice(value)) return error.WriteFailed;
    try std.json.Stringify.encodeJsonString(value, .{ .escape_unicode = true }, writer);
}

fn encode(writer: *Writer, ring: *const Ring, record: *const Record) Writer.Error!void {
    const json = ring.format == .json;
    if (json) try writer.writeAll("{\"timestamp\":");
    try writer.print("{?d}", .{if (configured(ring, "timestamp")) null else record.timestamp});
    try writer.writeAll(if (json) ",\"client_ip\":" else " ");
    try quoted(writer, if (configured(ring, "client_ip")) redacted else record.client_ip);
    try writer.writeAll(if (json) ",\"method\":" else " ");
    try quoted(writer, if (configured(ring, "method")) redacted else record.method);
    try writer.writeAll(if (json) ",\"path\":" else " ");
    try quoted(writer, if (configured(ring, "path")) redacted else path_only(record.path));
    const status = if (configured(ring, "status")) null else record.status;
    const bytes = if (configured(ring, "bytes_sent")) null else record.bytes_sent;
    const latency = if (configured(ring, "latency_us")) null else record.latency_us;
    if (json) {
        try writer.print(
            ",\"status\":{?d},\"bytes_sent\":{?d},\"latency_us\":{?d},\"trace_id\":",
            .{ status, bytes, latency },
        );
    } else {
        try writer.print(" {?d} {?d} bytes {?d} us trace_id=", .{ status, bytes, latency });
    }
    const trace_id: ?[]const u8 = if (record.trace_id) |*id| id else null;
    try write_id(writer, if (configured(ring, "trace_id")) null else trace_id);
    try writer.writeAll(if (json) ",\"span_id\":" else " span_id=");
    const span_id: ?[]const u8 = if (record.span_id) |*id| id else null;
    try write_id(writer, if (configured(ring, "span_id")) null else span_id);
    if (record.fields.len != 0 and !configured(ring, "fields")) {
        try write_fields(writer, ring, record.fields);
    }
    try writer.writeAll(if (json) "}\n" else "\n");
}

fn write_id(writer: *Writer, id: ?[]const u8) Writer.Error!void {
    const bytes = id orelse return writer.writeAll("null");
    try writer.print("\"{x}\"", .{bytes});
}

fn write_fields(writer: *Writer, ring: *const Ring, fields: []const Field) Writer.Error!void {
    const json = ring.format == .json;
    // An array preserves repeated headers without duplicate JSON object keys.
    if (json) try writer.writeAll(",\"fields\":[");
    for (fields, 0..) |field, i| {
        if (!valid_name(field.name)) return error.WriteFailed;
        if (json) {
            if (i != 0) try writer.writeByte(',');
            try writer.print("{{\"name\":\"{s}\",\"value\":", .{field.name});
        } else {
            try writer.print(" {s}=", .{field.name});
        }
        try quoted(writer, field_value(ring, field));
        if (json) try writer.writeByte('}');
    }
    if (json) try writer.writeByte(']');
}

/// A write error is counted immediately and the first is returned by join.
pub const SinkError = std.Io.File.Writer.Error;

/// Consume one complete borrowed line on the background thread.
pub const WriteCallback = *const fn (context: *anyopaque, line: []const u8) SinkError!void;

/// A caller-provided destination with a context that lives through join.
pub const Callback = struct {
    context: *anyopaque,
    write: WriteCallback,
};

/// The caller retains ownership of the file or callback context.
pub const Sink = union(enum) {
    file: std.Io.File,
    callback: Callback,
};

/// Thread state must remain at its original address from start through join.
pub const Consumer = struct {
    ring: *Ring = undefined,
    io: std.Io = undefined,
    sink: Sink = undefined,
    thread: ?std.Thread = null,
    failure: ?SinkError = null,
};

pub const StartError = std.Thread.SpawnError || error{
    ConsumerBusy,
    ReaderBusy,
    RingClosed,
    Unsupported,
};

/// Claim the single reader with an idle Consumer initialized to .{}. The I/O implementation
/// must support use from the consumer thread.
pub fn start(consumer: *Consumer, ring: *Ring, io: std.Io, sink: Sink) StartError!void {
    if (@import("builtin").single_threaded) return error.Unsupported;
    if (consumer.thread != null) return error.ConsumerBusy;
    if (ring.reading.swap(true, .acquire)) return error.ReaderBusy;
    errdefer ring.reading.store(false, .release);
    if (ring.producer.load(.acquire) & closed != 0) return error.RingClosed;
    consumer.* = .{ .ring = ring, .io = io, .sink = sink };
    consumer.thread = try std.Thread.spawn(.{}, consume, .{consumer});
}

/// Stop accepting records immediately. An in-flight producer can finish publishing.
pub fn request_stop(consumer: *Consumer) void {
    _ = consumer.ring.producer.fetchOr(closed, .acq_rel);
}

/// Called off the worker loop. Waits for the sink to finish any outstanding I/O,
/// drains accepted lines and leaves all storage and the file with the caller.
pub fn join(consumer: *Consumer) SinkError!void {
    const thread = consumer.thread orelse return;
    request_stop(consumer);
    thread.join();
    consumer.thread = null;
    consumer.ring.reading.store(false, .release);
    if (consumer.failure) |err| return err;
}

fn consume(consumer: *Consumer) void {
    const ring = consumer.ring;
    var line: Line = undefined;
    // This is the consumer event loop. Observe closure before testing for emptiness
    // so a final in-flight publication cannot be missed.
    while (true) {
        const finished = ring.producer.load(.acquire) == closed;
        if (take(ring, &line)) |bytes| {
            write_line(consumer, bytes) catch |err| {
                if (consumer.failure == null) consumer.failure = err;
                // Only this consumer writes the counter. Scrapes add it to
                // producer losses without writing another worker's registry.
                const failures = ring.failed_writes.load(.monotonic);
                ring.failed_writes.store(failures +| 1, .monotonic);
            };
            continue;
        }
        if (finished) return;
        // Idle polling keeps all scheduling and wake-up calls off the producer.
        consumer.io.sleep(.fromMilliseconds(1), .awake) catch |err| {
            if (consumer.failure == null) consumer.failure = err;
            request_stop(consumer);
        };
    }
}

fn write_line(consumer: *Consumer, bytes: []const u8) SinkError!void {
    switch (consumer.sink) {
        .callback => |callback| try callback.write(callback.context, bytes),
        .file => |file| {
            var rest = bytes;
            while (rest.len != 0) {
                const n = try file.writeStreaming(consumer.io, &.{}, &.{rest}, 1);
                if (n == 0) return error.InputOutput;
                rest = rest[n..];
            }
        },
    }
}

/// One worker-local owner. Inspect failure after the registry has deinitialized.
pub const Service = struct {
    ring: *Ring,
    sink: Sink,
    consumer: Consumer = .{},
    failure: ?SinkError = null,
};

/// Register a stable service with App.provide before startup.
pub fn service_hooks(service: *Service) modules.ServiceHooks {
    return .{
        .name = "access_log",
        .context = service,
        .start = service_start,
        .stop = service_stop,
        .ready = service_ready,
        .deinit = service_deinit,
    };
}

fn service_start(
    context: *anyopaque,
    worker: *const modules.WorkerContext,
) modules.ServiceError!void {
    const service: *Service = @ptrCast(@alignCast(context));
    start(&service.consumer, service.ring, worker.io, service.sink) catch |err| {
        return switch (err) {
            error.ConsumerBusy => error.ServiceAlreadyStarted,
            error.ReaderBusy, error.RingClosed, error.Unsupported => error.InvalidConfiguration,
            error.Unexpected => error.Unexpected,
            else => error.CapacityExceeded,
        };
    };
}

fn service_stop(context: *anyopaque, _: *const modules.WorkerContext) void {
    const service: *Service = @ptrCast(@alignCast(context));
    if (service.consumer.thread != null) request_stop(&service.consumer);
}

fn service_ready(context: *anyopaque) ?[]const u8 {
    const service: *Service = @ptrCast(@alignCast(context));
    if (service.consumer.thread == null) return "access log inactive";
    if (service.ring.producer.load(.acquire) & closed != 0) return "access log closed";
    return null;
}

fn service_deinit(context: *anyopaque) void {
    const service: *Service = @ptrCast(@alignCast(context));
    join(&service.consumer) catch |err| {
        service.failure = err;
    };
}

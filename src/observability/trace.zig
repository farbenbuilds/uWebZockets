//! W3C Trace Context and bounded, worker-local tracing.

const std = @import("std");
const redaction = @import("redaction.zig");
const assert = std.debug.assert;

pub const traceparent_len = 55;
pub const max_tracestate = 512;
const max_members = 32;
const sampled_flag = 0x01;

/// The fixed fields propagated even if no span can be recorded.
pub const Context = struct {
    trace_id: [16]u8,
    span_id: [8]u8,
    flags: u8,
};

/// Borrows state from an input header or active span until start copies it.
pub const Parent = struct {
    context: Context,
    tracestate: []const u8 = "",
};

/// Scratch space for one HTTP header block, including repeated tracestate fields.
pub const Headers = struct {
    state: [max_tracestate]u8 = undefined,
    context: ?Context = null,
    state_len: u16 = 0,
    saw_parent: bool = false,
    saw_state: bool = false,
    state_overflow: bool = false,
};

fn valid_ids(context: Context) bool {
    if (std.mem.allEqual(u8, &context.trace_id, 0)) return false;
    return !std.mem.allEqual(u8, &context.span_id, 0);
}

/// W3C Trace Context 3.2.4 allows an opaque suffix only for newer versions.
pub fn parse_traceparent(text: []const u8) error{InvalidTraceparent}!Context {
    if (text.len < traceparent_len or text.len > 512) return error.InvalidTraceparent;
    if (text[2] != '-' or text[35] != '-' or text[52] != '-') return error.InvalidTraceparent;
    for (text[0..traceparent_len]) |byte| {
        if (std.ascii.isUpper(byte)) return error.InvalidTraceparent;
    }
    var version: [1]u8 = undefined;
    _ = std.fmt.hexToBytes(&version, text[0..2]) catch return error.InvalidTraceparent;
    if (version[0] == 0xff) return error.InvalidTraceparent;
    if (text.len > traceparent_len) {
        if (version[0] == 0 or text[traceparent_len] != '-') return error.InvalidTraceparent;
        for (text[traceparent_len + 1 ..]) |byte| {
            if (byte < 0x21 or byte > 0x7e or byte == ',') return error.InvalidTraceparent;
        }
    }

    var context: Context = undefined;
    _ = std.fmt.hexToBytes(&context.trace_id, text[3..35]) catch return error.InvalidTraceparent;
    _ = std.fmt.hexToBytes(&context.span_id, text[36..52]) catch return error.InvalidTraceparent;
    var flags: [1]u8 = undefined;
    _ = std.fmt.hexToBytes(&flags, text[53..55]) catch return error.InvalidTraceparent;
    context.flags = flags[0] & sampled_flag;
    if (!valid_ids(context)) return error.InvalidTraceparent;
    return context;
}

/// Emit version 00, clearing reserved flags as required by section 3.2.2.5.2.
pub fn format_traceparent(context: Context) error{InvalidTraceparent}![traceparent_len]u8 {
    if (!valid_ids(context)) return error.InvalidTraceparent;
    return "00-".* ++ std.fmt.bytesToHex(context.trace_id, .lower) ++ "-".* ++
        std.fmt.bytesToHex(context.span_id, .lower) ++ "-".* ++
        std.fmt.bytesToHex([_]u8{context.flags & sampled_flag}, .lower);
}

fn valid_key_part(part: []const u8, max_len: usize, allow_digit: bool) bool {
    if (part.len == 0 or part.len > max_len) return false;
    if (!std.ascii.isLower(part[0]) and !(allow_digit and std.ascii.isDigit(part[0]))) {
        return false;
    }
    for (part[1..]) |byte| switch (byte) {
        'a'...'z', '0'...'9', '_', '-', '*', '/' => {},
        else => return false,
    };
    return true;
}

fn valid_state_key(key: []const u8) bool {
    const at = std.mem.findScalar(u8, key, '@') orelse return valid_key_part(key, 256, false);
    if (!valid_key_part(key[0..at], 241, true)) return false;
    return valid_key_part(key[at + 1 ..], 14, false);
}

/// Validate the complete list before forwarding any of it. Preserve member order
/// and opaque values, including leading spaces after '='.
pub fn parse_tracestate(text: []const u8) error{InvalidTracestate}![]const u8 {
    if (text.len > max_tracestate) return error.InvalidTracestate;
    var keys: [max_members][]const u8 = undefined;
    var key_count: usize = 0;
    var member_count: usize = 0;
    var members = std.mem.splitScalar(u8, text, ',');
    while (members.next()) |raw| {
        if (member_count == max_members) return error.InvalidTracestate;
        member_count += 1;
        const member = std.mem.trim(u8, raw, " \t");
        if (member.len == 0) continue;
        const equals = std.mem.findScalar(u8, member, '=') orelse return error.InvalidTracestate;
        const key = member[0..equals];
        if (!valid_state_key(key)) return error.InvalidTracestate;
        const value = member[equals + 1 ..];
        if (value.len == 0 or value.len > 256) return error.InvalidTracestate;
        for (value) |byte| {
            if (byte < 0x20 or byte > 0x7e or byte == '=') return error.InvalidTracestate;
        }
        for (keys[0..key_count]) |prior| {
            if (std.mem.eql(u8, key, prior)) return error.InvalidTracestate;
        }
        keys[key_count] = key;
        key_count += 1;
    }
    if (key_count == 0) return "";
    return std.mem.trim(u8, text, " \t");
}

/// An empty result means to omit the header. Errors leave buffer unchanged.
pub fn format_tracestate(
    text: []const u8,
    buffer: []u8,
) error{ InvalidTracestate, NoSpaceLeft }![]const u8 {
    const state = try parse_tracestate(text);
    if (buffer.len < state.len) return error.NoSpaceLeft;
    @memmove(buffer[0..state.len], state);
    return buffer[0..state.len];
}

fn received(context: Context, state: []const u8) Parent {
    // Invalid tracestate must not invalidate a valid traceparent.
    return .{ .context = context, .tracestate = parse_tracestate(state) catch "" };
}

/// Use for already combined headers. Invalid or missing parents start a new trace.
pub fn inbound(traceparent: ?[]const u8, tracestate: ?[]const u8) ?Parent {
    const context = parse_traceparent(traceparent orelse return null) catch return null;
    return received(context, tracestate orelse "");
}

/// Combine repeated tracestate fields in wire order. A duplicate traceparent
/// invalidates the whole context, including subsequent fields.
pub fn add_header(headers: *Headers, name: []const u8, value: []const u8) void {
    if (std.ascii.eqlIgnoreCase(name, "traceparent")) {
        headers.context = if (headers.saw_parent) null else parse_traceparent(value) catch null;
        headers.saw_parent = true;
        return;
    }
    if (!std.ascii.eqlIgnoreCase(name, "tracestate")) return;
    if (headers.state_overflow) return;
    const offset = headers.state_len + @as(u16, @intFromBool(headers.saw_state));
    if (offset > max_tracestate or value.len > max_tracestate - offset) {
        headers.state_overflow = true;
        return;
    }
    if (headers.saw_state) headers.state[headers.state_len] = ',';
    @memcpy(headers.state[offset..][0..value.len], value);
    headers.state_len = @intCast(offset + value.len);
    headers.saw_state = true;
}

/// The borrowed tracestate remains valid while headers is unchanged.
pub fn extract(headers: *const Headers) ?Parent {
    const context = headers.context orelse return null;
    if (headers.state_overflow) return .{ .context = context };
    return received(context, headers.state[0..headers.state_len]);
}

pub const max_attributes = 8;
pub const max_events = 4;
pub const max_name = 128;
pub const max_key = 64;
pub const max_value = 256;
const million = 1_000_000;
const no_slot = std.math.maxInt(u32);

/// Numeric tags match OTLP SpanKind and StatusCode.
pub const Kind = enum(u8) { internal = 1, server, client, producer, consumer };
pub const Status = enum(u8) { unset, ok, failed };

/// An integer replaces the UTF-8 value when present.
pub const Attribute = struct {
    integer: ?i64 = null,
    key: [max_key]u8 = @splat(0),
    value: [max_value]u8 = @splat(0),
    value_len: u16 = 0,
    key_len: u8 = 0,
};

/// An event carries its own name and Unix timestamp in nanoseconds.
pub const Event = struct {
    time_ns: u64 = 0,
    name: [max_name]u8 = @splat(0),
    name_len: u8 = 0,
};

/// Self-contained for transfer to an exporter after request buffers are recycled.
pub const Span = struct {
    start_ns: u64 = 0,
    end_ns: u64 = 0,
    attributes: [max_attributes]Attribute = @splat(.{}),
    events: [max_events]Event = @splat(.{}),
    dropped_attributes: u32 = 0,
    dropped_events: u32 = 0,
    context: Context,
    parent_span_id: ?[8]u8 = null,
    tracestate: [max_tracestate]u8 = @splat(0),
    tracestate_len: u16 = 0,
    name: [max_name]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .internal,
    status: Status = .unset,
    attribute_count: u8 = 0,
    event_count: u8 = 0,
};

/// Single worker producer, single exporter consumer. Storage must outlive both.
/// The exporter alone updates export_drops.
pub const Queue = struct {
    write: std.atomic.Value(usize) align(64) = .init(0),
    read: std.atomic.Value(usize) align(64) = .init(0),
    export_drops: std.atomic.Value(u64) = .init(0),
    storage: []Span,
};

/// Cursors include a phase bit represented by a second lap. This gives every
/// slot to the caller, even for a single element or non-power-of-two capacity.
fn advance(cursor: usize, capacity: usize) usize {
    assert(cursor < 2 * capacity);
    return if (cursor + 1 == 2 * capacity) 0 else cursor + 1;
}

fn occupancy(write: usize, read: usize, capacity: usize) usize {
    if (write >= read) return write - read;
    return 2 * capacity - read + write;
}

/// A diagnostic snapshot. Only pop reserves a completed span for the exporter.
pub fn pending(queue: *const Queue) usize {
    const read = queue.read.load(.acquire);
    const write = queue.write.load(.acquire);
    return @min(occupancy(write, read, queue.storage.len), queue.storage.len);
}

fn push(queue: *Queue, span: *const Span) bool {
    const capacity = queue.storage.len;
    const write = queue.write.load(.monotonic);
    const read = queue.read.load(.acquire);
    if (occupancy(write, read, capacity) >= capacity) return false;
    const index = if (write < capacity) write else write - capacity;
    queue.storage[index] = span.*;
    queue.write.store(advance(write, capacity), .release);
    return true;
}

/// Copies the oldest record to independent caller storage before releasing it.
pub fn pop(queue: *Queue, out: *Span) bool {
    const read = queue.read.load(.monotonic);
    const write = queue.write.load(.acquire);
    if (read == write) return false;
    const capacity = queue.storage.len;
    const index = if (read < capacity) read else read - capacity;
    out.* = queue.storage[index];
    queue.read.store(advance(read, capacity), .release);
    return true;
}

/// At a shutdown deadline, the single consumer releases the current snapshot
/// in constant time. The exporter accounts for these and any in-flight losses.
pub fn discard_pending(queue: *Queue) usize {
    const read = queue.read.load(.monotonic);
    const write = queue.write.load(.acquire);
    queue.read.store(write, .release);
    return occupancy(write, read, queue.storage.len);
}

/// Supply unpredictable bytes without allocating or blocking the worker loop.
pub const Fill = *const fn (?*anyopaque, []u8) error{EntropyFailed}!void;

/// The caller owns the entropy source and guarantees complete fills on success.
pub const Entropy = struct {
    context: ?*anyopaque = null,
    fill: Fill,
};

/// Initialize a worker's active storage with @splat(.{}).
pub const Slot = struct {
    span: Span = undefined,
    generation: u64 = 0,
    next: u32 = no_slot,
    active: bool = false,
};

/// Keep the worker and both backing arrays at stable addresses. Only the
/// owning worker may operate on active spans. The exporter may consume queue.
pub const Worker = struct {
    queue: Queue,
    slots: []Slot,
    entropy: Entropy,
    drops: std.atomic.Value(u64) = .init(0),
    ratio_ppm: u32 = million,
    free: u32 = no_slot,
    unused: u32 = 0,
};

/// Cheap to copy into a request. Context is available even without a slot.
pub const Handle = struct {
    worker: *Worker,
    generation: u64 = 0,
    index: u32 = no_slot,
    context: Context,
};

/// All timestamps supplied to the tracing module are Unix nanoseconds.
pub const Start = struct {
    name: []const u8,
    start_ns: u64,
    parent: ?Parent = null,
    kind: Kind = .internal,
};

pub const StartError = error{
    InvalidName,
    InvalidRatio,
    InvalidTraceparent,
    InvalidTracestate,
    EntropyFailed,
};

/// Only the worker writes its counter. Readers can also observe exporter drops.
fn note_drop(worker: *Worker) void {
    worker.drops.store(worker.drops.load(.monotonic) +| 1, .monotonic);
}

/// Saturating total of local losses and exporter-reported losses.
pub fn dropped(worker: *const Worker) u64 {
    return worker.drops.load(.monotonic) +| worker.queue.export_drops.load(.monotonic);
}

fn valid_name(name: []const u8, limit: usize) bool {
    if (name.len == 0 or name.len > limit) return false;
    return std.unicode.utf8ValidateSlice(name);
}

fn new_context(worker: *Worker, upstream: ?Parent) error{EntropyFailed}!Context {
    if (upstream) |remote| {
        var context = remote.context;
        context.flags &= sampled_flag;
        try worker.entropy.fill(worker.entropy.context, &context.span_id);
        if (std.mem.allEqual(u8, &context.span_id, 0)) return error.EntropyFailed;
        if (std.mem.eql(u8, &context.span_id, &remote.context.span_id)) return error.EntropyFailed;
        return context;
    }
    var random: [24]u8 = undefined;
    try worker.entropy.fill(worker.entropy.context, &random);
    // Compare a uniform 32-bit prefix without modulo bias or floating point.
    const bucket = @as(u64, std.mem.readInt(u32, random[0..4], .big)) * million;
    const threshold = @as(u64, worker.ratio_ppm) << 32;
    const context = Context{
        .trace_id = random[0..16].*,
        .span_id = random[16..24].*,
        .flags = @intFromBool(bucket < threshold),
    };
    if (!valid_ids(context)) return error.EntropyFailed;
    return context;
}

fn acquire(worker: *Worker) ?u32 {
    const index = worker.free;
    if (index != no_slot) {
        worker.free = worker.slots[index].next;
        return index;
    }
    if (worker.unused >= worker.slots.len or worker.unused == no_slot) return null;
    const next = worker.unused;
    worker.unused += 1;
    return next;
}

/// Call end once for every successful start, including unsampled spans with
/// state. On pool exhaustion retain IDs and flags, omitting state and recording.
pub fn start(worker: *Worker, options: Start) StartError!Handle {
    if (!valid_name(options.name, max_name)) return error.InvalidName;
    if (worker.ratio_ppm > million) return error.InvalidRatio;
    var state: []const u8 = "";
    if (options.parent) |upstream| {
        if (!valid_ids(upstream.context)) return error.InvalidTraceparent;
        state = try parse_tracestate(upstream.tracestate);
    }
    const context = new_context(worker, options.parent) catch |err| {
        note_drop(worker);
        return err;
    };
    var handle = Handle{ .worker = worker, .context = context };
    if (context.flags == 0 and state.len == 0) return handle;
    const index = acquire(worker) orelse {
        note_drop(worker);
        return handle;
    };
    const slot = &worker.slots[index];
    assert(!slot.active);
    slot.active = true;
    slot.generation += 1;
    handle.index = index;
    handle.generation = slot.generation;
    slot.span = .{
        .context = context,
        .kind = options.kind,
        .parent_span_id = if (options.parent) |upstream| upstream.context.span_id else null,
        .start_ns = options.start_ns,
        .name_len = @intCast(options.name.len),
        .tracestate_len = @intCast(state.len),
    };
    @memcpy(slot.span.name[0..options.name.len], options.name);
    @memcpy(slot.span.tracestate[0..state.len], state);
    return handle;
}

fn active_slot(handle: Handle) ?*Slot {
    if (handle.index >= handle.worker.slots.len) return null;
    const slot = &handle.worker.slots[handle.index];
    if (!slot.active or slot.generation != handle.generation) return null;
    return slot;
}

fn recording(handle: Handle) ?*Span {
    const slot = active_slot(handle) orelse return null;
    if (slot.span.context.flags == 0) return null;
    return &slot.span;
}

/// Tracestate is borrowed until end. Use start or format_tracestate to copy it.
pub fn parent(handle: Handle) Parent {
    const slot = active_slot(handle) orelse return .{ .context = handle.context };
    const span = &slot.span;
    return .{
        .context = span.context,
        .tracestate = span.tracestate[0..span.tracestate_len],
    };
}

fn attribute_slot(span: *Span, key: []const u8) ?*Attribute {
    if (!valid_name(key, max_key) or redaction.sensitive(key)) return null;
    for (span.attributes[0..span.attribute_count]) |*entry| {
        if (std.mem.eql(u8, key, entry.key[0..entry.key_len])) return entry;
    }
    if (span.attribute_count == max_attributes) return null;
    const entry = &span.attributes[span.attribute_count];
    span.attribute_count += 1;
    @memcpy(entry.key[0..key.len], key);
    entry.key_len = @intCast(key.len);
    return entry;
}

fn drop_attribute(span: *Span) bool {
    span.dropped_attributes +|= 1;
    return false;
}

/// Replace an existing key or append a bounded UTF-8 pair. Invalid values
/// leave previous entries intact. Pass only non-sensitive application data.
pub fn attribute(handle: Handle, key: []const u8, value: []const u8) bool {
    const span = recording(handle) orelse return false;
    if (value.len > max_value or !std.unicode.utf8ValidateSlice(value)) return drop_attribute(span);
    const entry = attribute_slot(span, key) orelse return drop_attribute(span);
    @memmove(entry.value[0..value.len], value);
    // The queue copies entire records, including bytes beyond the new value.
    if (entry.value_len > value.len) @memset(entry.value[value.len..entry.value_len], 0);
    entry.value_len = @intCast(value.len);
    entry.integer = null;
    return true;
}

/// OTLP intValue is signed. Reject unsigned inputs that cannot be represented.
pub fn attribute_int(handle: Handle, key: []const u8, value: u64) bool {
    const span = recording(handle) orelse return false;
    if (value > std.math.maxInt(i64)) return drop_attribute(span);
    const entry = attribute_slot(span, key) orelse return drop_attribute(span);
    entry.integer = @intCast(value);
    @memset(entry.value[0..entry.value_len], 0);
    entry.value_len = 0;
    return true;
}

pub fn event(handle: Handle, name: []const u8, time_ns: u64) bool {
    const span = recording(handle) orelse return false;
    if (span.event_count == max_events or !valid_name(name, max_name)) {
        span.dropped_events +|= 1;
        return false;
    }
    const entry = &span.events[span.event_count];
    @memcpy(entry.name[0..name.len], name);
    entry.name_len = @intCast(name.len);
    entry.time_ns = time_ns;
    span.event_count += 1;
    return true;
}

pub fn set_status(handle: Handle, status: Status) void {
    const span = recording(handle) orelse return;
    span.status = status;
}

/// A timestamp regression yields a zero-duration span. A full queue drops the
/// newest record. Neither case ties up the active slot or blocks the worker.
pub fn end(handle: Handle, end_ns: u64) void {
    const slot = active_slot(handle) orelse return;
    const worker = handle.worker;
    const span = &slot.span;
    if (span.tracestate_len != 0) {
        // Propagation is over. The queue copies even the unused tail of the array.
        const state = span.tracestate[0..span.tracestate_len];
        const len = if (span.context.flags == 0) 0 else redaction.copy_tracestate(state, state).len;
        @memset(state[len..], 0);
        span.tracestate_len = @intCast(len);
    }
    if (span.context.flags != 0) {
        span.end_ns = @max(span.start_ns, end_ns);
        if (!push(&worker.queue, span)) note_drop(worker);
    }
    slot.active = false;
    // Retire the slot instead of reviving an old handle on generation wrap.
    if (slot.generation == std.math.maxInt(u64)) return;
    slot.next = worker.free;
    worker.free = handle.index;
}

const std = @import("std");

/// Validation and capacity failures never commit a partial record.
pub const FormatError = error{ InvalidEventName, InvalidEventId, InvalidUtf8, RecordTooLarge };

/// An opaque UTF-8 cursor must round trip through an HTTP field value.
/// Empty IDs reset the cursor. HTTP parsers strip edge spaces and tabs.
pub fn valid_event_id(id: []const u8) bool {
    if (id.len == 0) return true;
    const first = id[0];
    const last = id[id.len - 1];
    if (first == ' ' or first == '\t' or last == ' ' or last == '\t') return false;
    for (id) |byte| {
        if ((byte < ' ' and byte != '\t') or byte == 0x7f) return false;
    }
    return std.unicode.utf8ValidateSlice(id);
}

/// Writes a complete event, including its terminating blank line.
pub fn format_event(out: []u8, event: ?[]const u8, data: []const u8, id: ?[]const u8) FormatError![]const u8 {
    return format(out, .{ .event = .{ .name = event, .data = data, .id = id } });
}

/// Writes a complete comment record, including its terminating blank line.
pub fn format_comment(out: []u8, comment: []const u8) FormatError![]const u8 {
    return format(out, .{ .comment = comment });
}

/// Fields borrowed for validation and encoding on the owning worker.
const Event = struct {
    name: ?[]const u8,
    data: []const u8,
    id: ?[]const u8,
};

/// Input to the shared event and comment encoder.
const Record = union(enum) {
    event: Event,
    comment: []const u8,
};

/// Size and cursor location after validating a complete record.
const RecordSize = struct {
    len: usize,
    id_start: usize = 0,
    id_len: usize = 0,
};

/// Separates CR, LF, and CRLF while preserving trailing empty lines.
const Lines = struct {
    remaining: ?[]const u8,

    fn next(self: *Lines) ?[]const u8 {
        const bytes = self.remaining orelse return null;
        const end = std.mem.indexOfAny(u8, bytes, "\r\n") orelse {
            self.remaining = null;
            return bytes;
        };
        const crlf = bytes[end] == '\r' and end + 1 < bytes.len and bytes[end + 1] == '\n';
        self.remaining = bytes[end + 1 + @intFromBool(crlf) ..];
        return bytes[0..end];
    }
};

fn format(out: []u8, record: Record) FormatError![]const u8 {
    const size = try measure(record);
    if (size.len > out.len) return error.RecordTooLarge;
    encode(out[0..size.len], record);
    return out[0..size.len];
}

fn measure(record: Record) FormatError!RecordSize {
    switch (record) {
        .comment => |comment| return .{ .len = try measure_lines(1, ": ", comment) },
        .event => |event| return measure_event(event),
    }
}

fn measure_event(event: Event) FormatError!RecordSize {
    var size: RecordSize = .{ .len = 1 };
    if (event.name) |name| {
        if (std.mem.indexOfAny(u8, name, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(name)) {
            return error.InvalidEventName;
        }
        size.len = try add_size(size.len + "event: \n".len, name.len);
    }
    if (event.id) |id| {
        if (!valid_event_id(id)) return error.InvalidEventId;
        size.id_start = try add_size(size.len - 1, "id: ".len);
        size.id_len = id.len;
        size.len = try add_size(try add_size(size.len, "id: \n".len), id.len);
    }
    size.len = try measure_lines(size.len, "data: ", event.data);
    return size;
}

fn measure_lines(initial: usize, prefix: []const u8, value: []const u8) FormatError!usize {
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
    var len = initial;
    var lines: Lines = .{ .remaining = value };
    while (lines.next()) |line| {
        len = try add_size(try add_size(len, prefix.len + 1), line.len);
    }
    return len;
}

fn add_size(a: usize, b: usize) FormatError!usize {
    return std.math.add(usize, a, b) catch error.RecordTooLarge;
}

fn encode(out: []u8, record: Record) void {
    var tail = out;
    switch (record) {
        .comment => |comment| tail = put_lines(tail, ": ", comment),
        .event => |event| {
            if (event.name) |name| tail = put_line(tail, "event: ", name);
            if (event.id) |id| tail = put_line(tail, "id: ", id);
            tail = put_lines(tail, "data: ", event.data);
        },
    }
    tail[0] = '\n';
}

fn put_lines(out: []u8, prefix: []const u8, value: []const u8) []u8 {
    var tail = out;
    var lines: Lines = .{ .remaining = value };
    while (lines.next()) |line| tail = put_line(tail, prefix, line);
    return tail;
}

fn put_line(out: []u8, prefix: []const u8, value: []const u8) []u8 {
    const end = prefix.len + value.len;
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..end], value);
    out[end] = '\n';
    return out[end + 1 ..];
}

/// Route policy applied when a subscriber can no longer accept a whole record.
pub const Overflow = enum { disconnect, drop_newest };

/// Outcome of sending one complete record to a live session.
pub const SendResult = enum { queued, dropped, disconnected };

/// Hook called before headers when a nonempty cursor cannot be replayed.
pub const ResyncCallback = *const fn (?*anyopaque, []const u8) anyerror!void;

/// Route-level bounds and optional feed. All state belongs to the owning worker.
pub const Options = struct {
    feed: ?*Feed = null,
    overflow: Overflow = .disconnect,
    max_pending_bytes: ?usize = null,
    max_record_bytes: ?usize = null,
    on_resync: ?ResyncCallback = null,
    resync_context: ?*anyopaque = null,
};

/// A worker-local transport action for a connection or one of its streams.
pub const TransportCallback = *const fn (*anyopaque, u32) void;
/// Current output bytes retained by the transport for backpressure accounting.
pub const OccupancyCallback = *const fn (*anyopaque, u32) usize;

/// Writer callbacks must not run application handlers or reenter the feed.
pub const Binding = struct {
    context: *anyopaque,
    wake: TransportCallback,
    abort: TransportCallback,
    occupancy: OccupancyCallback,
    stream_id: u32 = 0,
};

const record_prefix = @sizeOf(u32);
const min_record_size = ": \n\n".len;

/// Startup-sized worker slots. The pool address must stay stable after acquire.
pub const Pool = struct {
    slots: []Slot = &.{},
    bytes: []u8 = &.{},
    free: ?*Slot = null,
    active: usize = 0,

    pub fn storage_bytes(slot_count: usize, pending_bytes: usize) error{InvalidSseCapacity}!usize {
        if (slot_count == 0 and pending_bytes == 0) return 0;
        if (slot_count == 0 or pending_bytes < record_prefix + min_record_size or pending_bytes > std.math.maxInt(u32)) {
            return error.InvalidSseCapacity;
        }
        const stride = std.math.mul(usize, pending_bytes, 2) catch return error.InvalidSseCapacity;
        return std.math.mul(usize, slot_count, stride) catch error.InvalidSseCapacity;
    }

    /// Carves bounded storage. The caller validates the backing size with storage_bytes.
    pub fn from_storage(slots: []Slot, bytes: []u8, pending_bytes: usize) Pool {
        if (slots.len == 0) return .{};
        const stride = 2 * pending_bytes;
        var free: ?*Slot = null;
        for (slots, 0..) |*slot, index| {
            slot.* = .{ .queue = bytes[index * stride ..][0..stride], .free_next = free };
            free = slot;
        }
        return .{ .slots = slots, .bytes = bytes, .free = free };
    }

    pub fn init(allocator: std.mem.Allocator, slot_count: usize, pending_bytes: usize) !Pool {
        const byte_count = try storage_bytes(slot_count, pending_bytes);
        const slots = try allocator.alloc(Slot, slot_count);
        errdefer allocator.free(slots);
        const bytes = try allocator.alloc(u8, byte_count);
        return from_storage(slots, bytes, pending_bytes);
    }

    /// Releases allocations made by init after every transport unwinds.
    pub fn deinit(self: *Pool, allocator: std.mem.Allocator) void {
        std.debug.assert(self.active == 0);
        allocator.free(self.bytes);
        allocator.free(self.slots);
        self.* = .{};
    }

    pub fn acquire(self: *Pool, options: Options) error{ InvalidSseCapacity, SsePoolExhausted }!Session {
        if ((options.max_pending_bytes orelse min_record_size) < min_record_size or
            (options.max_record_bytes orelse min_record_size) < min_record_size)
        {
            return error.InvalidSseCapacity;
        }
        const slot = self.free orelse return error.SsePoolExhausted;
        self.free = slot.free_next;
        slot.* = .{
            .pool = self,
            .queue = slot.queue,
            .generation = slot.generation +% 1,
            .overflow = options.overflow,
            .pending_limit = options.max_pending_bytes orelse slot.queue.len / 2,
            .record_limit = options.max_record_bytes orelse std.math.maxInt(usize),
        };
        self.active += 1;
        return .{ .slot = slot, .generation = slot.generation };
    }

    pub fn active_count(self: *const Pool) usize {
        return self.active;
    }

    /// Capacity of one encoded event in an empty slot before route and wire limits.
    pub fn record_capacity(self: *const Pool) usize {
        if (self.slots.len == 0) return 0;
        return self.slots[0].capacity() -| record_prefix;
    }

    /// Detach live feeds and let the transport flush each bounded queue before
    /// its terminal chunk or END_STREAM. A wake can release the slot inline.
    pub fn drain(self: *Pool) void {
        if (self.active == 0) return;
        for (self.slots) |*slot| {
            if (slot.binding == null or slot.closing) continue;
            const session = Session{ .slot = slot, .generation = slot.generation };
            session.close();
        }
    }
};

/// A copyable handle valid on its owning worker until session or worker shutdown.
pub const Session = struct {
    slot: *Slot,
    generation: u64,

    pub fn send_event(self: Session, event: ?[]const u8, data: []const u8, id: ?[]const u8) !SendResult {
        return self.send(.{ .event = .{ .name = event, .data = data, .id = id } });
    }

    pub fn send_comment(self: Session, comment: []const u8) !SendResult {
        return self.send(.{ .comment = comment });
    }

    pub fn close(self: Session) void {
        if (!self.is_active() or self.slot.closing) return;
        self.slot.closing = true;
        self.slot.detach();
        self.slot.wake();
    }

    /// Rolls back an acquired handle when its response fails to start.
    pub fn release(self: Session) void {
        if (self.is_active() and self.slot.binding == null) self.slot.release();
    }

    /// Reports whether the transport still owns this generation.
    pub fn is_active(self: Session) bool {
        return self.slot.pool != null and self.slot.generation == self.generation;
    }

    /// Largest encoded record supported by this transport and pool, including
    /// field names and the terminal blank line. Queue pressure can reduce room.
    pub fn record_capacity(self: Session) usize {
        if (!self.is_active() or self.slot.closing) return 0;
        return self.slot.record_capacity();
    }

    fn send(self: Session, record: Record) !SendResult {
        if (!self.is_active() or self.slot.closing) return error.SseClosed;
        const size = try measure(record);
        if (size.len > self.slot.record_capacity()) return error.RecordTooLarge;
        if (!self.slot.can_queue(size.len)) return self.slot.on_overflow();
        encode(self.slot.push(size.len), record);
        self.slot.wake();
        return if (self.is_active()) .queued else .disconnected;
    }
};

/// Producer context retired by its transport on every termination path.
pub const Slot = struct {
    queue: []u8,
    // HTTP/1 frees the ingress window before the last event. Only sessions
    // with access logging need to copy the path across that boundary.
    access_path: [@import("../observability/logging.zig").max_line_bytes]u8 = undefined,
    pool: ?*Pool = null,
    binding: ?Binding = null,
    free_next: ?*Slot = null,
    feed: ?*Feed = null,
    feed_prev: ?*Slot = null,
    feed_next: ?*Slot = null,
    generation: u64 = 0,
    head: usize = 0,
    used: usize = 0,
    pending: usize = 0,
    offset: usize = 0,
    retry_size: usize = 0,
    pending_limit: usize = 0,
    record_limit: usize = 0,
    overflow: Overflow = .disconnect,
    closing: bool = false,

    /// Attaches callbacks once the transport owns the slot on all finish paths.
    pub fn activate(self: *Slot, binding: Binding) void {
        std.debug.assert(self.pool != null and self.binding == null);
        self.binding = binding;
    }

    /// Returns the unsent remainder of one record, including across ring wrap.
    pub fn peek(self: *const Slot) ?[]const u8 {
        if (self.used == 0) return null;
        const size = self.front_len();
        return self.queue[self.head + record_prefix + self.offset .. self.head + record_prefix + size];
    }

    /// Records successful transport acceptance while retaining the record until complete.
    pub fn consume(self: *Slot, count: usize) void {
        std.debug.assert(self.used != 0);
        const size = self.front_len();
        std.debug.assert(count <= size - self.offset);
        self.pending -= count;
        self.offset += count;
        if (self.offset != size) return;

        self.head = (self.head + record_prefix + size) % self.capacity();
        self.used -= record_prefix + size;
        self.offset = 0;
    }

    pub fn release(self: *Slot) void {
        const pool = self.pool orelse return;
        self.detach();
        self.pool = null;
        self.binding = null;
        self.retry_size = 0;
        self.free_next = pool.free;
        pool.free = self;
        pool.active -= 1;
    }

    fn push(self: *Slot, size: usize) []u8 {
        const start = (self.head + self.used) % self.capacity();
        std.mem.writeInt(u32, self.queue[start..][0..record_prefix], @intCast(size), .little);
        self.used += record_prefix + size;
        self.pending += size;
        return self.queue[start + record_prefix ..][0..size];
    }

    fn front_len(self: *const Slot) usize {
        return std.mem.readInt(u32, self.queue[self.head..][0..record_prefix], .little);
    }

    fn capacity(self: *const Slot) usize {
        // The second half is spill space for the sole record crossing the ring boundary.
        return self.queue.len / 2;
    }

    fn record_capacity(self: *const Slot) usize {
        return @min(self.record_limit, self.pending_limit, self.capacity() - record_prefix);
    }

    fn can_queue(self: *const Slot, len: usize) bool {
        if (len + record_prefix > self.capacity() - self.used) return false;
        const queued = if (self.binding) |binding| binding.occupancy(binding.context, binding.stream_id) else 0;
        return len <= self.pending_limit -| (queued +| self.pending);
    }

    fn on_overflow(self: *Slot) SendResult {
        switch (self.overflow) {
            .drop_newest => return .dropped,
            .disconnect => {
                self.closing = true;
                self.detach();
                if (self.binding) |binding| binding.abort(binding.context, binding.stream_id);
                return .disconnected;
            },
        }
    }

    fn detach(self: *Slot) void {
        const feed = self.feed orelse return;
        if (feed.next_publish == self) feed.next_publish = self.feed_next;
        if (self.feed_prev) |prev| {
            prev.feed_next = self.feed_next;
        } else {
            feed.first_subscriber = self.feed_next;
        }
        if (self.feed_next) |next| next.feed_prev = self.feed_prev;
        feed.subscriber_count -= 1;
        self.feed = null;
        self.feed_prev = null;
        self.feed_next = null;
    }

    fn wake(self: *Slot) void {
        if (self.binding) |binding| binding.wake(binding.context, binding.stream_id);
    }
};

/// The disposition of one worker-local broadcast, counted per subscriber.
pub const PublishResult = struct {
    queued: usize = 0,
    dropped: usize = 0,
    disconnected: usize = 0,
};

/// Entry metadata points directly into one complete encoded record.
const HistoryEntry = struct {
    offset: usize,
    size: RecordSize,
};

/// A bounded replay history and its subscribers on one worker. Keep its address
/// stable while subscribed and stop all sessions before deinitializing it.
pub const Feed = struct {
    entries: []HistoryEntry,
    bytes: []u8,
    first_subscriber: ?*Slot = null,
    next_publish: ?*Slot = null,
    subscriber_count: usize = 0,
    head: usize = 0,
    count: usize = 0,
    used: usize = 0,
    tail: usize = 0,
    publishing: bool = false,

    pub fn init(allocator: std.mem.Allocator, entry_capacity: usize, byte_capacity: usize) !Feed {
        if (entry_capacity == 0 or byte_capacity < "data: \n\n".len) return error.InvalidSseCapacity;
        const backing_bytes = std.math.mul(usize, byte_capacity, 2) catch return error.InvalidSseCapacity;
        const entries = try allocator.alloc(HistoryEntry, entry_capacity);
        errdefer allocator.free(entries);
        const bytes = try allocator.alloc(u8, backing_bytes);
        return .{ .entries = entries, .bytes = bytes };
    }

    pub fn deinit(self: *Feed, allocator: std.mem.Allocator) void {
        std.debug.assert(self.first_subscriber == null and !self.publishing);
        allocator.free(self.bytes);
        allocator.free(self.entries);
        self.* = undefined;
    }

    /// Copies retained records after the cursor into the same FIFO used by live
    /// events, then subscribes. An unknown cursor leaves the session untouched.
    /// SseReplayCapacity rejects an oversized replay before response headers.
    /// To admit any retained replay, allow the history's byte budget in the
    /// route's pending limit, plus four bytes per entry in the worker queue.
    /// Each record must also fit the route and transport's individual limits.
    pub fn prepare(self: *Feed, session: Session, cursor: ?[]const u8) !bool {
        if (!session.is_active() or session.slot.closing) return error.SseClosed;
        const slot = session.slot;
        if (slot.feed != null or slot.binding != null) return error.SseAlreadyActive;
        const id = cursor orelse "";
        if (!valid_event_id(id)) return error.InvalidEventId;
        const from = if (id.len == 0) self.count else (self.find_cursor(id) orelse return false) + 1;
        try self.check_replay(slot, from);
        for (from..self.count) |index| {
            const entry = self.entry_at(index);
            @memcpy(slot.push(entry.size.len), self.entry_bytes(entry));
        }

        slot.feed = self;
        slot.feed_next = self.first_subscriber;
        if (self.first_subscriber) |first| first.feed_prev = slot;
        self.first_subscriber = slot;
        self.subscriber_count += 1;
        return true;
    }

    /// Commits the encoded record to history before visiting any subscriber.
    pub fn publish(self: *Feed, event: ?[]const u8, data: []const u8, id: ?[]const u8) !PublishResult {
        if (self.publishing) return error.ReentrantSsePublish;
        const record: Record = .{ .event = .{ .name = event, .data = data, .id = id } };
        const size = try measure(record);
        if (size.len > self.bytes.len / 2) return error.RecordTooLarge;

        self.publishing = true;
        defer self.publishing = false;
        const encoded = self.append(size, record);
        var result: PublishResult = .{};
        const started = self.subscriber_count;
        self.next_publish = self.first_subscriber;
        while (self.next_publish) |slot| {
            self.next_publish = slot.feed_next;
            switch (publish_to(slot, encoded)) {
                .queued => result.queued += 1,
                .dropped => result.dropped += 1,
                .disconnected => {},
            }
        }
        // Writer failure can also close sibling streams before their turn.
        result.disconnected = started - result.queued - result.dropped;
        return result;
    }

    fn publish_to(slot: *Slot, encoded: []const u8) SendResult {
        if (encoded.len > slot.record_capacity() or !slot.can_queue(encoded.len)) return slot.on_overflow();
        const session: Session = .{ .slot = slot, .generation = slot.generation };
        @memcpy(slot.push(encoded.len), encoded);
        slot.wake();
        return if (session.is_active()) .queued else .disconnected;
    }

    fn append(self: *Feed, size: RecordSize, record: Record) []const u8 {
        const capacity = self.bytes.len / 2;
        while (self.count == self.entries.len or size.len > capacity - self.used) {
            self.used -= self.entries[self.head].size.len;
            self.head = (self.head + 1) % self.entries.len;
            self.count -= 1;
        }

        const entry: HistoryEntry = .{ .offset = self.tail, .size = size };
        const bytes = self.bytes[entry.offset..][0..size.len];
        encode(bytes, record);
        self.entries[(self.head + self.count) % self.entries.len] = entry;
        self.tail = (entry.offset + size.len) % capacity;
        self.used += size.len;
        self.count += 1;
        return bytes;
    }

    fn entry_at(self: *const Feed, index: usize) HistoryEntry {
        return self.entries[(self.head + index) % self.entries.len];
    }

    fn entry_bytes(self: *const Feed, entry: HistoryEntry) []const u8 {
        return self.bytes[entry.offset..][0..entry.size.len];
    }

    fn find_cursor(self: *const Feed, id: []const u8) ?usize {
        // Repeated IDs refer to the newest retained event with that ID.
        var index = self.count;
        while (index != 0) {
            index -= 1;
            const entry = self.entry_at(index);
            if (entry.size.id_len != id.len) continue;
            const start = entry.size.id_start;
            if (std.mem.eql(u8, self.entry_bytes(entry)[start..][0..id.len], id)) return index;
        }
        return null;
    }

    fn check_replay(self: *const Feed, slot: *const Slot, from: usize) !void {
        var storage = slot.capacity() - slot.used;
        var pending = slot.pending_limit -| slot.pending;
        for (from..self.count) |index| {
            const size = self.entry_at(index).size.len;
            if (size > slot.record_capacity() or size > pending or size + record_prefix > storage) return error.SseReplayCapacity;
            storage -= size + record_prefix;
            pending -= size;
        }
    }
};

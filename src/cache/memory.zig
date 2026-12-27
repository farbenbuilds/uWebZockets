//! Fixed-capacity storage owned by one worker.
const std = @import("std");
const blocks = @import("arena.zig");
const values = @import("values.zig");
const service = @import("../modules/service.zig");
const features = @import("module_options");
const operations = @import("../observability/operations.zig");
const clock = @import("../observability/clock.zig");
const assert = std.debug.assert;

/// Integers and byte strings occupy distinct key spaces. Put copies the bytes.
pub const Key = union(enum) {
    integer: u64,
    bytes: []const u8,

    fn data(self: *const Key) []const u8 {
        return switch (self.*) {
            .integer => |*number| std.mem.asBytes(number),
            .bytes => |bytes| bytes,
        };
    }
};

/// Byte values share a slab, defaulting to one block per slot. Records live inline.
pub const Limits = struct {
    capacity: usize,
    max_probes: usize = 16,
    max_key_bytes: usize = 64,
    blocks: ?usize = null,
    block_bytes: usize = 64,
};

/// Supply a different seed per worker for externally selected keys.
pub const Config = struct {
    /// Borrowed through service deinit. Give each registered cache a distinct name.
    service_name: []const u8 = "memory_cache",
    default_ttl_ms: ?u64 = null,
    hash_seed: u64 = 0,
    /// Worker bindings cannot retain a parent borrowed from one request.
    diagnostics: operations.Binding = .{},
    /// Required with a tracer. Unix times label outcomes, never drive TTL.
    trace_io: if (features.trace) ?std.Io else void = if (features.trace) null else {},

    fn observe(self: *const Config, outcome: operations.CacheResult, count: usize) void {
        if (count == 0) return;
        const tracing = features.trace and self.diagnostics.tracer != null;
        const measuring = features.metrics and self.diagnostics.metrics != null;
        if (!tracing and !measuring) return;
        const timestamp = if (features.trace and tracing) clock.unix_ns(self.trace_io.?) else 0;
        for (0..count) |_| operations.cache(self.diagnostics, outcome, timestamp, timestamp);
    }
};

/// A positive lifetime starts at insertion or replacement, never on read.
pub const Ttl = union(enum) {
    default,
    forever,
    after_ms: u64,

    fn resolve(self: Ttl, default_ms: ?u64) Error!u64 {
        const lifetime = switch (self) {
            .default => default_ms orelse return 0,
            .forever => return 0,
            .after_ms => |ms| ms,
        };
        if (lifetime == 0) return error.InvalidTtl;
        return lifetime;
    }
};

pub const Error = error{
    InvalidTtl,
    MissingTraceClock,
    UnexpectedTraceParent,
    KeyTooLarge,
    ValueTooLarge,
    BufferTooSmall,
    Stopped,
};

/// Lifetime counters and a snapshot of the unexpired payloads.
pub const Stats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    expirations: u64 = 0,
    entries: usize = 0,
    bytes: usize = 0,
    oldest_age_ms: u64 = 0,
};

/// Probing touches only metadata until a full key comparison is necessary.
const Slot = struct {
    hash: u64 = 0,
    written_ms: u64 = 0,
    ttl_ms: u64 = 0,
    key_len: usize = 0,
    integer: bool = false,
    active: bool = false,
    referenced: bool = false,

    fn expired(self: *const Slot, now_ms: u64) bool {
        return self.ttl_ms != 0 and now_ms -| self.written_ms >= self.ttl_ms;
    }
};

/// Remember holes while searching the whole window for a later match.
const Probe = struct {
    hash: u64,
    home: usize,
    match: ?usize = null,
    vacant: ?usize = null,
};

/// Value is a nonempty pointer-free record or []const u8 copied into the slab.
/// Storage stays inside the caller's instance. Initialize large caches in place.
pub fn cache(comptime Value: type, comptime limits: Limits) type {
    if (!values.supported(Value)) @compileError("memory cache values must be pointer-free and nonempty, or []const u8");
    if (limits.capacity == 0 or limits.max_probes == 0) @compileError("memory cache capacity and probe limit must be positive");
    const bytes = Value == []const u8;
    if (!bytes and limits.blocks != null) @compileError("only byte caches use arena blocks");
    const capacity = limits.capacity;
    const probes = @min(limits.max_probes, capacity);
    const key_bytes = @max(@sizeOf(u64), limits.max_key_bytes);
    const Stored = if (bytes) blocks.Chain else Value;
    const Arena = if (bytes) blocks.arena(limits.blocks orelse capacity, limits.block_bytes) else void;

    return struct {
        const Self = @This();

        slots: [capacity]Slot,
        keys: [capacity][key_bytes]u8,
        payloads: [capacity]Stored,
        arena: Arena,
        config: Config,
        hand: usize,
        sweep_cursor: usize,
        totals: Stats,
        owner_loop: ?*anyopaque,
        rejecting_start: bool,
        stopped: bool,

        pub fn init(self: *Self, config: Config) Error!void {
            _ = try Ttl.resolve(.default, config.default_ttl_ms);
            if (features.trace and config.diagnostics.parent != null) return error.UnexpectedTraceParent;
            if (features.trace and config.diagnostics.tracer != null and config.trace_io == null)
                return error.MissingTraceClock;
            @memset(&self.slots, .{});
            @memset(std.mem.asBytes(&self.keys), 0);
            if (bytes) {
                @memset(&self.payloads, .{});
                self.arena.init();
            } else {
                @memset(std.mem.asBytes(&self.payloads), 0);
            }
            self.config = config;
            self.hand = 0;
            self.sweep_cursor = 0;
            self.totals = .{};
            self.owner_loop = null;
            self.rejecting_start = false;
            self.stopped = false;
        }

        pub fn deinit(self: *Self) void {
            if (self.stopped) return;
            self.clear();
            self.config = .{};
            self.owner_loop = null;
            self.stopped = true;
        }

        /// Optional. A registered cache stays available until active requests drain.
        /// Keep its address stable through the worker registry's deinit.
        pub fn hooks(self: *Self) service.ServiceHooks {
            return .{
                .name = self.config.service_name,
                .context = self,
                .start = on_start,
                .ready = on_ready,
                .stop = on_stop,
                .deinit = on_deinit,
            };
        }

        fn on_start(context: *anyopaque, worker: *const service.WorkerContext) service.ServiceError!void {
            const self: *Self = @ptrCast(@alignCast(context));
            // Registry.start immediately stops a rejected hook, even on the same loop.
            if (self.owner_loop == worker.loop) self.rejecting_start = true;
            if (self.owner_loop != null or self.stopped) return error.ServiceAlreadyStarted;
            self.owner_loop = worker.loop;
        }

        fn on_ready(context: *anyopaque) ?[]const u8 {
            const self: *Self = @ptrCast(@alignCast(context));
            return if (self.owner_loop != null) null else "cache unavailable";
        }

        fn on_stop(context: *anyopaque, worker: *const service.WorkerContext) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.owner_loop != worker.loop) return;
            if (self.rejecting_start) {
                self.rejecting_start = false;
                return;
            }
            self.deinit();
        }

        fn on_deinit(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            // Prewarmed entries can outlive a listener that never bound.
            if (self.owner_loop == null) self.deinit();
        }

        /// All times use the caller's monotonic millisecond clock.
        pub fn put(self: *Self, key: Key, value: Value, ttl: Ttl, now_ms: u64) Error!void {
            if (self.stopped) return error.Stopped;
            const lifetime = try ttl.resolve(self.config.default_ttl_ms);
            if (bytes and value.len > self.arena.storage.len) return error.ValueTooLarge;
            const probe = try self.search(&key, now_ms);
            const index = probe.match orelse (probe.vacant orelse self.victim(probe.home, probes, false));
            var evictions: usize = 0;
            if (self.slots[index].active and !self.expire(index, now_ms)) {
                self.discard(index);
                if (probe.match == null) evictions += 1;
            }
            if (bytes) {
                evictions += self.make_space(value.len, now_ms);
                // make_space reserved enough complete blocks, and oversized values
                // were rejected before touching a live entry.
                self.payloads[index] = self.arena.store(value) catch unreachable;
            } else {
                self.payloads[index] = value;
            }

            const data = key.data();
            @memcpy(self.keys[index][0..data.len], data);
            self.slots[index] = .{
                .active = true,
                .hash = probe.hash,
                .written_ms = now_ms,
                .ttl_ms = lifetime,
                .key_len = data.len,
                .integer = key == .integer,
            };
            self.totals.entries += 1;
            self.totals.bytes += self.payload_size(index);
            self.totals.evictions +|= evictions;
            self.config.observe(.eviction, evictions);
        }

        /// Records return by value. Byte caches additionally take a destination
        /// before now_ms and return its written prefix. No cache bytes escape.
        pub const get = if (bytes) get_bytes else get_record;

        fn get_record(self: *Self, key: Key, now_ms: u64) Error!?Value {
            const index = try self.read_index(&key, now_ms) orelse return null;
            // An error set can itself be the payload. Wrap it before returning Error!?Value.
            const value: ?Value = self.payloads[index];
            self.hit(index);
            return value;
        }

        fn get_bytes(self: *Self, key: Key, dest: []u8, now_ms: u64) Error!?[]const u8 {
            const index = try self.read_index(&key, now_ms) orelse return null;
            const result = try self.arena.read(self.payloads[index], dest);
            self.hit(index);
            return result;
        }

        fn read_index(self: *Self, key: *const Key, now_ms: u64) Error!?usize {
            const index = try self.lookup(key, now_ms);
            if (index == null) {
                self.totals.misses +|= 1;
                self.config.observe(.miss, 1);
            }
            return index;
        }

        fn hit(self: *Self, index: usize) void {
            self.slots[index].referenced = true;
            self.totals.hits +|= 1;
            self.config.observe(.hit, 1);
        }

        /// Membership checks expire stale entries without promoting live ones.
        pub fn contains(self: *Self, key: Key, now_ms: u64) Error!bool {
            return try self.lookup(&key, now_ms) != null;
        }

        pub fn remove(self: *Self, key: Key, now_ms: u64) Error!bool {
            const index = try self.lookup(&key, now_ms) orelse return false;
            self.discard(index);
            return true;
        }

        /// Retain lifetime counts while retiring all owned data.
        pub fn clear(self: *Self) void {
            for (&self.slots, 0..) |*slot, index| {
                if (slot.active) self.discard(index);
            }
            self.hand = 0;
            self.sweep_cursor = 0;
        }

        /// Visit at most one full turn. Empty slots cost one unit of the budget too.
        pub fn sweep(self: *Self, now_ms: u64, budget: usize) usize {
            var removed: usize = 0;
            for (0..@min(budget, capacity)) |_| {
                const index = self.sweep_cursor;
                self.sweep_cursor = (index + 1) % capacity;
                if (self.expire(index, now_ms)) removed += 1;
            }
            return removed;
        }

        /// A full scan reclaims expired entries and computes age since the last write.
        pub fn stats(self: *Self, now_ms: u64) Stats {
            var oldest: u64 = 0;
            for (&self.slots, 0..) |*slot, index| {
                if (!slot.active or self.expire(index, now_ms)) continue;
                oldest = @max(oldest, now_ms -| slot.written_ms);
            }
            var result = self.totals;
            result.oldest_age_ms = oldest;
            return result;
        }

        fn search(self: *const Self, key: *const Key, now_ms: u64) Error!Probe {
            const data = key.data();
            if (key.* == .bytes and data.len > limits.max_key_bytes) return error.KeyTooLarge;
            const hash = std.hash.Wyhash.hash(self.config.hash_seed, data);
            const home: usize = @intCast(hash % capacity);
            var probe = Probe{ .hash = hash, .home = home };
            for (0..probes) |offset| {
                const index = (home + offset) % capacity;
                const slot = &self.slots[index];
                if (!slot.active or slot.expired(now_ms)) {
                    if (probe.vacant == null) probe.vacant = index;
                    if (!slot.active) continue;
                }
                if (slot.hash != hash or slot.integer != (key.* == .integer)) continue;
                if (slot.key_len != data.len) continue;
                if (!std.mem.eql(u8, self.keys[index][0..data.len], data)) continue;
                probe.match = index;
                break;
            }
            return probe;
        }

        fn lookup(self: *Self, key: *const Key, now_ms: u64) Error!?usize {
            if (self.stopped) return error.Stopped;
            const index = (try self.search(key, now_ms)).match orelse return null;
            if (self.expire(index, now_ms)) return null;
            return index;
        }

        fn expire(self: *Self, index: usize, now_ms: u64) bool {
            const slot = &self.slots[index];
            if (!slot.active or !slot.expired(now_ms)) return false;
            self.discard(index);
            self.totals.expirations +|= 1;
            return true;
        }

        fn payload_size(self: *const Self, index: usize) usize {
            return if (bytes) self.payloads[index].len else @sizeOf(Value);
        }

        fn discard(self: *Self, index: usize) void {
            const slot = &self.slots[index];
            assert(slot.active);
            self.totals.entries -= 1;
            self.totals.bytes -= self.payload_size(index);
            std.crypto.secureZero(u8, self.keys[index][0..slot.key_len]);
            if (bytes) {
                self.arena.release(self.payloads[index]);
                self.payloads[index] = .{};
            } else {
                std.crypto.secureZero(u8, std.mem.asBytes(&self.payloads[index]));
            }
            slot.* = .{};
        }

        fn make_space(self: *Self, needed: usize, now_ms: u64) usize {
            if (needed <= self.arena.available()) return 0;
            // Reclaim expired blocks first. Empty values cannot relieve pressure.
            for (0..capacity) |index| {
                if (!self.expire(index, now_ms)) continue;
                if (needed <= self.arena.available()) return 0;
            }
            for (0..capacity) |evicted| {
                self.discard(self.victim(0, capacity, true));
                if (needed <= self.arena.available()) return evicted + 1;
            }
            // The request fits even if freeing every nonempty value is necessary.
            unreachable;
        }

        /// CLOCK starts at the hand if it is in the probe window, otherwise
        /// at home. A complete pass clears all reference bits in the window.
        fn victim(self: *Self, home: usize, count: usize, need_bytes: bool) usize {
            const distance = (self.hand + capacity - home) % capacity;
            const start = if (distance < count) distance else 0;
            var choice: ?usize = null;
            for (0..count) |offset| {
                const index = (home + (start + offset) % count) % capacity;
                const slot = &self.slots[index];
                if (!slot.active) continue;
                if (bytes and need_bytes and self.payloads[index].len == 0) continue;
                if (!slot.referenced) {
                    choice = index;
                    break;
                }
                slot.referenced = false;
                if (choice == null) choice = index;
            }
            // Either the entire window is occupied or some blocks are in use.
            const selected = choice.?;
            self.hand = (selected + 1) % capacity;
            return selected;
        }
    };
}

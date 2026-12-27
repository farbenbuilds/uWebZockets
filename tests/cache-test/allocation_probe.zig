//! Inspect the compiled data path without linking the test runner or C ABI.
//! Caller-owned state keeps reads, collisions and eviction reachable.
const memory = @import("support").memory_cache;
const Records = memory.cache(u64, .{ .capacity = 32 });
const Bytes = memory.cache([]const u8, .{ .capacity = 32, .blocks = 64 });

export fn probe_cache_record(store: *Records, id: u64, value: u64, now_ms: u64) bool {
    const key = memory.Key{ .integer = id };
    store.put(key, value, .default, now_ms) catch return false;
    const found = store.get(key, now_ms) catch return false;
    return found == value;
}

export fn probe_cache_write(store: *Bytes, key: *const memory.Key, data: [*]const u8, len: usize, now_ms: u64) bool {
    store.put(key.*, data[0..len], .{ .after_ms = 100 }, now_ms) catch return false;
    return true;
}

export fn probe_cache_read(store: *Bytes, key: *const memory.Key, out: [*]u8, len: usize, now_ms: u64) bool {
    const found = store.get(key.*, out[0..len], now_ms) catch return false;
    return found != null;
}

export fn probe_cache_retire(store: *Bytes, key: *const memory.Key, now_ms: u64, stats: *memory.Stats) void {
    _ = store.remove(key.*, now_ms) catch return;
    _ = store.sweep(now_ms, 4);
    stats.* = store.stats(now_ms);
    store.clear();
}

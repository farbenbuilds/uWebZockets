const std = @import("std");
const testing = std.testing;
const memory = @import("test_support").public_api.memory_cache;
const first = memory.Key{ .integer = 1 };
const second = memory.Key{ .integer = 2 };
const third = memory.Key{ .integer = 3 };

test "memory cache: statistics count reads and live bytes without rounding or promotion" {
    const Local = memory.cache([]const u8, .{ .capacity = 3, .block_bytes = 4 });
    var store: Local = undefined;
    try store.init(.{ .default_ttl_ms = 10 });
    defer store.deinit();
    try testing.expectEqual(memory.Stats{}, store.stats(0));
    var dest: [4]u8 = undefined;
    try testing.expectEqual(null, try store.get(first, &dest, 1));
    try store.put(first, "one", .forever, 2);
    try store.put(second, "2", .default, 4);
    try testing.expect(try store.contains(first, 6));
    try testing.expectError(error.BufferTooSmall, store.get(first, dest[0..2], 7));
    try testing.expectEqualStrings("one", (try store.get(first, &dest, 8)).?);
    try testing.expectEqual(memory.Stats{
        .hits = 1,
        .misses = 1,
        .entries = 2,
        .bytes = 4,
        .oldest_age_ms = 7,
    }, store.stats(9));
    try store.put(first, "X", .forever, 10);
    try testing.expectEqual(7, store.stats(11).oldest_age_ms);
    try testing.expectEqual(null, try store.get(second, &dest, 14));
    try testing.expectEqual(memory.Stats{
        .hits = 1,
        .misses = 2,
        .entries = 1,
        .bytes = 1,
        .oldest_age_ms = 5,
        .expirations = 1,
    }, store.stats(15));
    store.clear();
    try testing.expectEqual(memory.Stats{ .hits = 1, .misses = 2, .expirations = 1 }, store.stats(16));
}

test "memory cache: sweeps bound visited slots and wrap across empty positions" {
    const Local = memory.cache(u32, .{ .capacity = 5 });
    var store: Local = undefined;
    try store.init(.{ .default_ttl_ms = 2 });
    defer store.deinit();
    for (0..5) |id| try store.put(.{ .integer = id }, 42, .default, 1);
    try testing.expectEqual(0, store.sweep(2, std.math.maxInt(usize)));
    try testing.expectEqual(0, store.sweep(3, 0));
    try testing.expectEqual(2, store.sweep(3, 2));
    try testing.expectEqual(1, store.sweep(3, 1));
    try testing.expectEqual(2, store.sweep(3, 4));
    try testing.expectEqual(0, store.sweep(3, 99));
    try testing.expectEqual(memory.Stats{ .expirations = 5 }, store.stats(3));
    try store.put(first, 1, .default, 4);
    try testing.expectEqual(@sizeOf(u32), store.stats(4).bytes);
    try testing.expectEqual(0, store.stats(3).oldest_age_ms);
    try testing.expectEqual(memory.Stats{ .expirations = 6 }, store.stats(6));
    try testing.expectEqual(0, store.sweep(7, 5));
}

test "memory cache: capacity pressure distinguishes evictions from expirations" {
    const Local = memory.cache([]const u8, .{ .capacity = 3, .blocks = 2, .block_bytes = 2 });
    var store: Local = undefined;
    try store.init(.{});
    defer store.deinit();
    try store.put(first, "aa", .forever, 1);
    try store.put(second, "bb", .{ .after_ms = 2 }, 1);
    try store.put(third, "cc", .default, 3);
    try testing.expectEqual(1, store.stats(4).expirations);
    try testing.expectEqual(0, store.stats(4).evictions);
    try testing.expect(try store.contains(first, 5));
    try store.put(second, "dddd", .forever, 5);
    try testing.expectEqual(memory.Stats{
        .entries = 1,
        .bytes = 4,
        .oldest_age_ms = 1,
        .evictions = 2,
        .expirations = 1,
    }, store.stats(6));
}

test "memory cache: a one-slot cache counts expiry on every mutation path exactly once" {
    const Local = memory.cache(u8, .{ .capacity = 1 });
    var store: Local = undefined;
    try store.init(.{ .default_ttl_ms = 1 });
    defer store.deinit();
    try store.put(first, 1, .default, 0);
    try store.put(first, 2, .default, 1);
    try store.put(second, 3, .default, 2);
    try testing.expect(!try store.remove(second, 3));
    try store.put(third, 4, .default, 4);
    try testing.expect(!try store.contains(third, 5));
    try store.put(first, 5, .default, 6);
    try store.put(second, 6, .default, 6);
    try testing.expectEqual(memory.Stats{
        .entries = 1,
        .bytes = 1,
        .evictions = 1,
        .expirations = 4,
    }, store.stats(6));
}

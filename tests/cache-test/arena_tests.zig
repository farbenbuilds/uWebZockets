const std = @import("std");
const testing = std.testing;
const cache_arena = @import("test_support").cache_arena;

test "memory cache: arena accepts empty values even when the only byte is occupied" {
    var slab: cache_arena.arena(1, 1) = undefined;
    slab.init();
    try testing.expectEqual(1, slab.available());
    const full = try slab.store("a");
    try testing.expectEqual(0, slab.available());
    try testing.expectError(error.NoSpace, slab.store("b"));

    const empty = try slab.store("");
    try testing.expectEqual(cache_arena.Chain{}, empty);
    var dest: [1]u8 = undefined;
    try testing.expectEqualStrings("", try slab.read(empty, dest[0..0]));
    slab.release(empty);
    try testing.expectEqual(0, slab.available());
    try testing.expectEqualStrings("a", try slab.read(full, &dest));
    slab.release(full);
    try testing.expectEqual(1, slab.available());
}

test "memory cache: arena owns an exact fit and writes only the requested prefix" {
    var slab: cache_arena.arena(3, 3) = undefined;
    slab.init();
    var source = "ab\x00defghi".*;
    const value = try slab.store(&source);
    @memset(&source, 0);
    try testing.expectEqual(9, value.len);
    try testing.expectEqual(0, slab.available());

    var dest: [10]u8 = @splat('.');
    try testing.expectError(error.BufferTooSmall, slab.read(value, dest[0..8]));
    try testing.expectEqualStrings("..........", &dest);
    const bytes = try slab.read(value, &dest);
    try testing.expect(bytes.ptr == dest[0..].ptr);
    try testing.expectEqualStrings("ab\x00defghi", bytes);
    try testing.expectEqual('.', dest[9]);
    slab.release(value);
    try testing.expectEqual(9, slab.available());
}

test "memory cache: arena rejects oversized and temporarily full stores atomically" {
    var slab: cache_arena.arena(3, 4) = undefined;
    slab.init();
    const live = try slab.store("abcde");
    try testing.expectEqual(4, slab.available());
    try testing.expectError(error.ValueTooLarge, slab.store("1234567890123"));
    try testing.expectError(error.NoSpace, slab.store("12345"));
    try testing.expectEqual(4, slab.available());

    const last = try slab.store("wxyz");
    var dest: [5]u8 = undefined;
    try testing.expectEqualStrings("abcde", try slab.read(live, &dest));
    try testing.expectEqualStrings("wxyz", try slab.read(last, &dest));
    slab.release(live);
    slab.release(last);
    try testing.expectEqual(12, slab.available());
}

test "memory cache: arena chains fragmented blocks without disturbing live neighbors" {
    var slab: cache_arena.arena(5, 2) = undefined;
    slab.init();
    const first = try slab.store("a");
    const second = try slab.store("bb");
    const third = try slab.store("c");
    const fourth = try slab.store("dd");
    const fifth = try slab.store("e");
    slab.release(first);
    slab.release(fifth);
    slab.release(third);
    try testing.expectEqual(6, slab.available());

    const joined = try slab.store("12345");
    try testing.expectEqual(0, slab.available());
    var dest: [5]u8 = undefined;
    try testing.expectEqualStrings("12345", try slab.read(joined, &dest));
    slab.release(joined);
    try testing.expectEqualStrings("bb", try slab.read(second, &dest));
    try testing.expectEqualStrings("dd", try slab.read(fourth, &dest));
    slab.release(second);
    slab.release(fourth);
    const full = try slab.store("0123456789");
    var all: [10]u8 = undefined;
    try testing.expectEqualStrings("0123456789", try slab.read(full, &all));
    slab.release(full);
}

test "memory cache: arena wipes complete blocks including unused tail bytes" {
    var slab: cache_arena.arena(2, 4) = undefined;
    slab.init();
    const value = try slab.store("abcde");
    // Make partial erasure observable even if the tail was zero on entry.
    @memset(&slab.storage, 0xa5);
    slab.release(value);
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), &slab.storage);
}

test "memory cache: arena keeps storage and one link per block inline" {
    const Slab = cache_arena.arena(64, 32);
    var slab: Slab = undefined;
    slab.init();
    try testing.expectEqual(64 * 32, slab.storage.len);
    try testing.expect(@sizeOf(Slab) <= 64 * 32 + (64 + 2) * @sizeOf(u32));
    const value = try slab.store("owned");
    var copy = slab;
    slab.release(value);
    var dest: [5]u8 = undefined;
    try testing.expectEqualStrings("owned", try copy.read(value, &dest));
    copy.release(value);
}

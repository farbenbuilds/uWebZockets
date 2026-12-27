const std = @import("std");
const testing = std.testing;
const memory = @import("test_support").public_api.memory_cache;
const Key = memory.Key;
const first = Key{ .integer = 1 };
const second = Key{ .integer = 2 };
const third = Key{ .integer = 3 };

const Record = struct { revision: u32, roles: [2]u16 };

test "memory cache: typed records and keys belong to one instance" {
    const Local = memory.cache(Record, .{ .capacity = 3, .max_key_bytes = 8 });
    var worker: Local = undefined;
    var peer: Local = undefined;
    try worker.init(.{});
    defer worker.deinit();
    try peer.init(.{});
    defer peer.deinit();
    var key = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0 };
    const original = key;
    var record = Record{ .revision = 7, .roles = .{ 5, 10 } };
    const saved = record;
    try worker.put(.{ .bytes = &key }, record, .forever, 10);
    key[0] = 0;
    record.roles[0] = 4;
    try worker.put(first, record, .default, 11);
    try testing.expectEqual(null, try peer.get(first, 12));
    try testing.expectEqual(saved, (try worker.get(.{ .bytes = &original }, 12)).?);
    try testing.expectEqual(record, (try worker.get(first, 12)).?);
    try testing.expect(!try worker.contains(.{ .bytes = &key }, 12));
    try testing.expect(try worker.remove(first, 13));
    try testing.expect(!try worker.remove(first, 13));
    worker.clear();
    try testing.expectEqual(null, try worker.get(.{ .bytes = &original }, 13));
}

test "memory cache: copied slices accept empty values and reject short reads atomically" {
    const Local = memory.cache([]const u8, .{ .capacity = 3, .blocks = 2, .block_bytes = 4 });
    var worker: Local = undefined;
    try worker.init(.{});
    defer worker.deinit();
    var input = "12345678".*;
    const empty = Key{ .bytes = "" };
    try worker.put(first, &input, .default, 1);
    @memset(&input, 0);
    try worker.put(empty, "", .default, 1);
    var dest: [8]u8 = @splat(0xbb);
    try testing.expectError(error.BufferTooSmall, worker.get(first, dest[0..7], 1));
    try testing.expectEqual(@as([8]u8, @splat(0xbb)), dest);
    try testing.expectEqualStrings("12345678", (try worker.get(first, &dest, 1)).?);
    try testing.expectEqualStrings("", (try worker.get(empty, &.{}, 2)).?);
    try worker.put(first, "a", .default, 3);
    try testing.expectEqualStrings("12345678", &dest);
    try testing.expectEqualStrings("a", (try worker.get(first, &dest, 4)).?);
    try testing.expectEqual(null, try worker.get(third, &dest, 4));
}

test "memory cache: oversized replacement and key failures leave all entries intact" {
    const Local = memory.cache([]const u8, .{
        .capacity = 2,
        .max_key_bytes = 2,
        .blocks = 2,
        .block_bytes = 2,
    });
    var worker: Local = undefined;
    try worker.init(.{});
    defer worker.deinit();
    const bad = Key{ .bytes = "abc" };
    var dest: [4]u8 = undefined;
    try worker.put(first, "ab", .default, 0);
    try worker.put(second, "cd", .default, 0);
    try testing.expectError(error.ValueTooLarge, worker.put(first, "abcde", .default, 1));
    try testing.expectError(error.ValueTooLarge, worker.put(third, "abcde", .default, 1));
    try testing.expectError(error.KeyTooLarge, worker.put(bad, "ef", .default, 2));
    try testing.expectError(error.KeyTooLarge, worker.get(bad, &dest, 2));
    try testing.expectError(error.KeyTooLarge, worker.contains(bad, 2));
    try testing.expectError(error.KeyTooLarge, worker.remove(bad, 2));
    try testing.expectEqualStrings("ab", (try worker.get(first, &dest, 2)).?);
    try testing.expectEqualStrings("cd", (try worker.get(second, &dest, 2)).?);
}

test "memory cache: holes never hide an existing key or allow duplicate insertion" {
    const Local = memory.cache(u64, .{ .capacity = 3, .max_probes = 3 });
    var worker: Local = undefined;
    try worker.init(.{});
    defer worker.deinit();
    try worker.put(first, 1, .default, 10);
    try worker.put(second, 2, .default, 10);
    try worker.put(third, 3, .default, 10);
    try testing.expect(try worker.remove(first, 10));
    try worker.put(third, 33, .default, 11);
    try testing.expectEqual(33, (try worker.get(third, 11)).?);
    try testing.expect(try worker.remove(third, 11));
    try testing.expectEqual(null, try worker.get(third, 11));
    try testing.expectEqual(2, (try worker.get(second, 11)).?);
}

test "memory cache: full table gives a recently read entry a second chance" {
    const Local = memory.cache(u64, .{ .capacity = 2 });
    var worker: Local = undefined;
    try worker.init(.{});
    defer worker.deinit();
    try worker.put(first, 5, .default, 0);
    try worker.put(second, 6, .default, 0);
    try testing.expectEqual(5, (try worker.get(first, 1)).?);
    try testing.expect(try worker.contains(second, 1));
    try worker.put(third, 7, .default, 2);
    try testing.expect(try worker.contains(first, 2));
    try testing.expect(!try worker.contains(second, 2));
    try testing.expect(try worker.contains(third, 2));
}

test "memory cache: byte pressure recycles multiple victims but keeps zero-length values" {
    const Local = memory.cache([]const u8, .{ .capacity = 4, .blocks = 2, .block_bytes = 3 });
    var worker: Local = undefined;
    try worker.init(.{});
    defer worker.deinit();
    try worker.put(first, "x", .default, 0);
    try worker.put(second, "y", .default, 0);
    try worker.put(third, "", .default, 0);
    const last = Key{ .integer = 4 };
    try worker.put(last, "abcdef", .default, 1);
    var dest: [6]u8 = undefined;
    try testing.expectEqualStrings("abcdef", (try worker.get(last, &dest, 1)).?);
    try testing.expect(try worker.contains(third, 1));
    try testing.expect(!try worker.contains(first, 1));
    try testing.expect(!try worker.contains(second, 1));
}

test "memory cache: default and explicit TTL expire at equality without deadline overflow" {
    const Local = memory.cache(u64, .{ .capacity = 3 });
    var worker: Local = undefined;
    try testing.expectError(error.InvalidTtl, worker.init(.{ .default_ttl_ms = 0 }));
    try worker.init(.{ .default_ttl_ms = 10 });
    defer worker.deinit();
    try worker.put(first, 1, .default, 10);
    try worker.put(second, 2, .{ .after_ms = 2 }, 10);
    try worker.put(third, 3, .forever, 10);
    try testing.expect(try worker.contains(second, 11));
    try testing.expect(!try worker.contains(second, 12));
    try testing.expectError(error.InvalidTtl, worker.put(first, 4, .{ .after_ms = 0 }, 13));
    try testing.expectEqual(1, (try worker.get(first, 19)).?);
    try testing.expectEqual(null, try worker.get(first, 20));
    const end = std.math.maxInt(u64);
    try worker.put(first, 1, .default, end - 1);
    try testing.expect(try worker.contains(first, end));
    try testing.expect(try worker.contains(third, end));
}

test "memory cache: null and error payloads remain distinct from misses and operation errors" {
    var optional: memory.cache(?u32, .{ .capacity = 1 }) = undefined;
    try optional.init(.{});
    defer optional.deinit();
    try optional.put(first, null, .default, 0);
    const hit = try optional.get(first, 0);
    try testing.expect(hit != null);
    try testing.expectEqual(null, hit.?);
    try testing.expectEqual(null, try optional.get(second, 0));

    const Result = error{Unavailable}!u32;
    var results: memory.cache(Result, .{ .capacity = 1 }) = undefined;
    try results.init(.{});
    defer results.deinit();
    try results.put(first, error.Unavailable, .default, 1);
    try testing.expectError(error.Unavailable, (try results.get(first, 1)).?);
    try results.put(first, 12, .default, 2);
    try testing.expectEqual(12, try (try results.get(first, 2)).?);

    var codes: memory.cache(memory.Error, .{ .capacity = 1 }) = undefined;
    try codes.init(.{});
    defer codes.deinit();
    try codes.put(first, error.Stopped, .default, 1);
    try testing.expectEqual(error.Stopped, (try codes.get(first, 1)).?);
    try testing.expectEqual(1, codes.stats(1).hits);
}

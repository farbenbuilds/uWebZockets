const std = @import("std");
const testing = std.testing;
const memory = @import("test_support").public_api.memory_cache;
const Local = memory.cache([]const u8, .{ .capacity = 8, .blocks = 4, .block_bytes = 8 });

fn cycle(store: *Local) !void {
    const first = memory.Key{ .bytes = "first" };
    const second = memory.Key{ .bytes = "second" };
    const payload = "all thirty-two bytes of payload!";
    var scratch: [32]u8 = undefined;
    try store.put(first, "cached", .default, 10);
    try store.put(first, "changed", .default, 11);
    try store.put(second, payload, .{ .after_ms = 5 }, 12);
    if (try store.contains(first, 12)) return error.UnexpectedHit;
    const copy = try store.get(second, &scratch, 13) orelse return error.MissingEntry;
    if (!std.mem.eql(u8, payload, copy)) return error.WrongValue;
    if (store.sweep(17, 8) != 1) return error.WrongExpiration;
    try store.put(second, "last", .forever, 18);
    if (!try store.remove(second, 19)) return error.MissingEntry;
    store.clear();
}

test "memory cache: a full request cycle needs no runtime facilities" {
    // A hidden heap call, clock read or system interaction would fail evaluation.
    comptime {
        @setEvalBranchQuota(50_000);
        var store: Local = undefined;
        try store.init(.{});
        defer store.deinit();
        try cycle(&store);
        const counts = store.stats(20);
        if (counts.hits != 1 or counts.evictions != 1 or counts.entries != 0)
            @compileError("incorrect allocation-free cache cycle");
    }
}

test "memory cache: one startup slab holds repeated reads writes sweeps and evictions" {
    var gate = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    const allocator = gate.allocator();
    const store = try allocator.create(Local);
    defer allocator.destroy(store);
    try store.init(.{});
    defer store.deinit();
    for (0..1024) |_| try cycle(store);
    try testing.expectEqual(memory.Stats{
        .hits = 1024,
        .evictions = 1024,
        .expirations = 1024,
    }, store.stats(20));
    try testing.expectEqual(1, gate.alloc_index);
    try testing.expectEqual(0, gate.resize_index);
    try testing.expect(!gate.has_induced_failure);
}

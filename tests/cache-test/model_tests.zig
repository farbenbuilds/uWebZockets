const std = @import("std");
const testing = std.testing;
const memory = @import("test_support").public_api.memory_cache;

const capacity = 4;
const blocks = 5;
const block_bytes = 3;
const key_count = 6;
const default_ms = 4;
const Store = memory.cache([]const u8, .{
    .capacity = capacity,
    .blocks = blocks,
    .block_bytes = block_bytes,
});

// Derive colliding integer keys on the target's own byte order.
fn colliding_keys(home: usize) ![key_count]memory.Key {
    var keys: [key_count]memory.Key = undefined;
    var count: usize = 0;
    for (0..256) |candidate| {
        const number: u64 = candidate;
        if (std.hash.Wyhash.hash(0, std.mem.asBytes(&number)) % capacity != home) continue;
        keys[count] = .{ .integer = number };
        count += 1;
        if (count == keys.len) return keys;
    }
    return error.MissingCollisionFixture;
}

const Entry = struct {
    value: []const u8,
    written: u64,
    deadline: u64,
};

const Action = enum { put, get, remove, clear };
const Step = struct {
    action: Action = .put,
    key: usize = 0,
    value: []const u8 = "",
    ttl: memory.Ttl = .forever,
    victims: []const usize = &.{},
};

fn check_value(store: *Store, key: memory.Key, expected: ?Entry, now: u64) !void {
    var dest: [blocks * block_bytes]u8 = undefined;
    const actual = try store.get(key, &dest, now);
    const entry = expected orelse return testing.expectEqual(null, actual);
    try testing.expectEqualStrings(entry.value, actual orelse return error.MissingLiveEntry);
}

test "memory cache: model checks every key and lifetime counter under mixed pressure" {
    const keys = try colliding_keys(0);
    // One operation per millisecond. The victim list is independent of the cache's decisions.
    const steps = [_]Step{
        .{ .key = 0, .value = "a" },
        .{ .key = 1, .value = "b" },
        .{ .key = 2, .value = "" },
        .{ .key = 3, .value = "d" },
        .{ .action = .get, .key = 0 },
        .{ .key = 4, .value = "ee", .victims = &.{1} },
        .{ .action = .get, .key = 1 },
        .{ .key = 3, .value = "sixsix" },
        // The hand points at the empty value, which cannot relieve byte pressure.
        .{ .key = 4, .value = "1234567890", .victims = &.{3} },
        .{ .action = .remove, .key = 0 },
        .{ .action = .remove, .key = 0 },
        .{ .key = 4, .value = "q", .ttl = .default },
        .{ .key = 5, .value = "zz", .ttl = .{ .after_ms = 2 } },
        .{ .action = .get, .key = 5 },
        .{ .action = .get, .key = 5 },
        .{ .key = 4, .value = "renew" },
        .{ .key = 0, .value = "x" },
        .{ .key = 5, .value = "v" },
        .{ .action = .get, .key = 2 },
        .{ .key = 5, .value = "123456789012345", .victims = &.{ 0, 4 } },
        .{ .action = .clear },
        .{ .action = .get, .key = 2 },
        .{ .key = 2, .value = "old", .ttl = .{ .after_ms = 2 } },
        .{ .key = 2, .value = "new", .ttl = .default },
        .{ .action = .get, .key = 2 },
    };
    var store: Store = undefined;
    try store.init(.{ .default_ttl_ms = default_ms });
    defer store.deinit();
    var entries: [key_count]?Entry = @splat(null);
    var counters: memory.Stats = .{};
    for (steps, 0..) |step, now| {
        for (&entries) |*item| {
            const entry = item.* orelse continue;
            if (now < entry.deadline) continue;
            item.* = null;
            counters.expirations += 1;
        }
        const key = keys[step.key];
        const item = &entries[step.key];
        switch (step.action) {
            .put => {
                try store.put(key, step.value, step.ttl, now);
                for (step.victims) |id| {
                    try testing.expect(entries[id] != null);
                    entries[id] = null;
                    counters.evictions += 1;
                }
                const deadline: u64 = switch (step.ttl) {
                    .forever => std.math.maxInt(u64),
                    .default => now + default_ms,
                    .after_ms => |ms| now + ms,
                };
                item.* = .{ .value = step.value, .written = now, .deadline = deadline };
            },
            .get => {
                try check_value(&store, key, item.*, now);
                if (item.* == null) counters.misses += 1 else counters.hits += 1;
            },
            .remove => {
                try testing.expectEqual(item.* != null, try store.remove(key, now));
                item.* = null;
            },
            .clear => {
                store.clear();
                @memset(&entries, null);
            },
        }

        // Audit a copy so checking every payload cannot promote the next CLOCK victim.
        var copy = store;
        defer copy.deinit();
        var expected = counters;
        var used: usize = 0;
        for (keys, entries) |candidate, saved| {
            try check_value(&copy, candidate, saved, now);
            const live = saved orelse continue;
            expected.entries += 1;
            expected.bytes += live.value.len;
            expected.oldest_age_ms = @max(expected.oldest_age_ms, now - live.written);
            used += @divCeil(live.value.len, block_bytes);
        }
        try testing.expect(used <= blocks);
        try testing.expect(expected.entries <= capacity);
        try testing.expectEqual(expected, store.stats(now));
    }
}

test "memory cache: model wraps a two-slot probe window and evicts only local keys" {
    const Local = memory.cache(u8, .{ .capacity = capacity, .max_probes = 2 });
    const keys = try colliding_keys(capacity - 1);
    const outside = (try colliding_keys(1))[0];
    var store: Local = undefined;
    try store.init(.{});
    defer store.deinit();
    try store.put(outside, 99, .forever, 0);
    try store.put(keys[0], 10, .forever, 0);
    try store.put(keys[1], 20, .forever, 0);
    try testing.expect(try store.remove(keys[0], 1));
    try store.put(keys[1], 21, .forever, 1);
    try testing.expectEqual(2, store.stats(1).entries);
    try store.put(keys[2], 30, .forever, 1);
    try testing.expectEqual(0, store.stats(1).evictions);

    // The hand starts at zero, then moves outside the window and falls back to home.
    try store.put(keys[3], 40, .forever, 2);
    try testing.expect(!try store.contains(keys[1], 2));
    try store.put(keys[4], 50, .forever, 3);
    try testing.expect(!try store.contains(keys[2], 3));
    try testing.expectEqual(40, (try store.get(keys[3], 3)).?);
    try store.put(keys[5], 60, .forever, 4);
    try testing.expect(!try store.contains(keys[4], 4));
    try testing.expectEqual(40, (try store.get(keys[3], 4)).?);
    try testing.expectEqual(60, (try store.get(keys[5], 4)).?);
    try testing.expectEqual(99, (try store.get(outside, 4)).?);
    try testing.expectEqual(3, store.stats(4).evictions);
    try testing.expectEqual(3, store.stats(4).entries);
}

//! Render into caller scratch, then cache a copy for subsequent requests.
const std = @import("std");
const uz = @import("uWebZockets");

const Fragments = uz.memory_cache.cache([]const u8, .{
    .capacity = 16,
    .blocks = 64,
    .block_bytes = 32,
});

fn fragment(cache: *Fragments, id: u64, now_ms: u64, out: []u8) ![]const u8 {
    const key = uz.memory_cache.Key{ .integer = id };
    if (try cache.get(key, out, now_ms)) |hit| return hit;
    const body = try std.fmt.bufPrint(out, "<article>Item {d}</article>", .{id});
    try cache.put(key, body, .default, now_ms);
    return body;
}

pub fn main() !void {
    var cache: Fragments = undefined;
    try cache.init(.{ .default_ttl_ms = 500 });
    defer cache.deinit();

    // Simulated request times make the expiry boundary reproducible.
    var scratch: [128]u8 = undefined;
    var validator: uz.cache.EtagBuffer = undefined;
    const first = uz.cache.etag(try fragment(&cache, 42, 100, &scratch), &validator);
    @memset(&scratch, 0);
    var second_validator: uz.cache.EtagBuffer = undefined;
    const second = uz.cache.etag(try fragment(&cache, 42, 599, &scratch), &second_validator);
    if (!std.mem.eql(u8, first, second)) return error.ChangedFragment;
    _ = try fragment(&cache, 42, 600, &scratch);
    const stats = cache.stats(600);
    if (stats.hits != 1 or stats.misses != 2 or stats.expirations != 1)
        return error.IncorrectCacheStats;
    std.log.info("Reused one fragment and refreshed it at expiry", .{});
}

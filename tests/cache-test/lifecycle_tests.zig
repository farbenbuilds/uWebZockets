const std = @import("std");
const testing = std.testing;
const uz = @import("test_support").public_api;
const service = uz.modules;
const memory = uz.memory_cache;
const Bytes = memory.cache([]const u8, .{ .capacity = 1, .blocks = 2, .block_bytes = 16 });
const private_key = memory.Key{ .bytes = "private-session-ref" };
const other = memory.Key{ .bytes = "new" };
const payload = "sensitive-payload";

fn context(marker: *u8) service.WorkerContext {
    return .{ .worker_index = 0, .io = testing.io, .loop = marker, .config = marker };
}

fn expect_wiped(storage: []const u8) !void {
    try testing.expect(std.mem.allEqual(u8, storage, 0));
}

fn expect_empty(store: *const Bytes) !void {
    try expect_wiped(std.mem.asBytes(&store.keys));
    try expect_wiped(&store.arena.storage);
    try testing.expectEqual(store.arena.storage.len, store.arena.available());
}

test "memory cache: lifecycle wipes values on stop and keeps them available during drain" {
    var marker: u8 = 0;
    const worker = context(&marker);
    var registry = service.Registry{};
    var store: Bytes = undefined;
    try store.init(.{});
    const hooks = store.hooks();
    try registry.provide(hooks);
    defer registry.deinit();
    try testing.expect(hooks.ready.?(hooks.context) != null);
    try registry.start(&worker);
    defer registry.stop(&worker);
    try testing.expectEqual(null, registry.readiness());
    try store.put(private_key, payload, .default, 0);
    registry.quiesce(100);
    try testing.expect(registry.drained());
    try testing.expect(try store.contains(private_key, 50));
    registry.stop(&worker);
    try expect_empty(&store);
    try testing.expectError(error.Stopped, store.get(private_key, &.{}, 51));
    try testing.expectError(error.Stopped, store.contains(private_key, 51));
    try testing.expectError(error.Stopped, store.remove(private_key, 51));
    try testing.expectError(error.Stopped, store.put(private_key, payload, .default, 51));
    try testing.expect(hooks.ready.?(hooks.context) != null);
}

test "memory cache: never-started and failed startup cleanup wipe prewarmed entries" {
    var marker: u8 = 0;
    const worker = context(&marker);
    var store: Bytes = undefined;
    try store.init(.{});
    try store.put(private_key, payload, .default, 0);
    var never = service.Registry{};
    try never.provide(store.hooks());
    never.deinit();
    try expect_empty(&store);

    try store.init(.{});
    try store.put(private_key, payload, .default, 0);
    var rollback = service.Registry{};
    try rollback.provide(store.hooks());
    try rollback.provide(.{ .name = "failure", .context = &marker, .start = fail, .stop = stop });
    defer rollback.deinit();
    try testing.expectError(error.Unexpected, rollback.start(&worker));
    try expect_empty(&store);
}

fn fail(_: *anyopaque, _: *const service.WorkerContext) service.ServiceError!void {
    return error.Unexpected;
}

fn stop(_: *anyopaque, _: *const service.WorkerContext) void {}

test "memory cache: a second loop cannot adopt or retire another worker's entries" {
    var markers = [_]u8{ 0, 1 };
    const worker = context(&markers[0]);
    const other_worker = context(&markers[1]);
    var store: Bytes = undefined;
    try store.init(.{});
    var owner = service.Registry{};
    try owner.provide(store.hooks());
    defer owner.deinit();
    try owner.start(&worker);
    defer owner.stop(&worker);
    try store.put(private_key, payload, .default, 0);
    var peer = service.Registry{};
    try peer.provide(store.hooks());
    try testing.expectError(error.ServiceAlreadyStarted, peer.start(&other_worker));
    peer.deinit();
    try testing.expect(try store.contains(private_key, 1));
}

test "memory cache: worker registers independent typed stores under distinct names" {
    var marker: u8 = 0;
    const worker = context(&marker);
    var registry = service.Registry{};
    var sessions: Bytes = undefined;
    var counters: memory.cache(u64, .{ .capacity = 2 }) = undefined;
    try sessions.init(.{ .service_name = "sessions_lookup" });
    try counters.init(.{ .service_name = "limits_lookup" });
    try registry.provide(sessions.hooks());
    try registry.provide(counters.hooks());
    defer registry.deinit();
    try registry.start(&worker);
    defer registry.stop(&worker);
    try sessions.put(private_key, payload, .default, 0);
    try counters.put(private_key, 9, .default, 1);
    try testing.expectEqual(9, (try counters.get(private_key, 1)).?);
    var dest: [32]u8 = undefined;
    try testing.expectEqualStrings(payload, (try sessions.get(private_key, &dest, 1)).?);
}

test "memory cache: all removal paths wipe retired keys, payloads and shortened tails" {
    var store: Bytes = undefined;
    try store.init(.{});
    try store.put(private_key, payload, .default, 0);
    try store.put(private_key, "!", .default, 1);
    try testing.expectEqual(1, std.mem.countScalar(u8, &store.arena.storage, '!'));
    try testing.expectEqual(31, std.mem.countScalar(u8, &store.arena.storage, 0));
    try store.put(other, "", .default, 2);
    try expect_wiped(store.keys[0][3..]);
    try expect_wiped(&store.arena.storage);
    try store.put(private_key, payload, .default, 3);
    try testing.expect(try store.remove(private_key, 4));
    try expect_empty(&store);
    try store.put(private_key, payload, .{ .after_ms = 1 }, 5);
    try testing.expectEqual(1, store.sweep(6, 1));
    try expect_empty(&store);
    try store.put(private_key, payload, .default, 7);
    store.clear();
    try expect_empty(&store);
    try store.put(private_key, payload, .default, 8);
    store.deinit();
    try expect_empty(&store);

    var typed: memory.cache([32]u8, .{ .capacity = 1 }) = undefined;
    try typed.init(.{});
    defer typed.deinit();
    try typed.put(private_key, @splat(0xa5), .default, 0);
    try testing.expect(try typed.remove(private_key, 1));
    try expect_wiped(std.mem.asBytes(&typed.payloads));
    try expect_wiped(std.mem.asBytes(&typed.keys));
}

test "memory cache: failed registration on the same loop preserves the running owner" {
    var marker: u8 = 0;
    const worker = context(&marker);
    var store: Bytes = undefined;
    try store.init(.{});
    var owner = service.Registry{};
    var duplicate = service.Registry{};
    try owner.provide(store.hooks());
    try duplicate.provide(store.hooks());
    defer owner.deinit();
    try owner.start(&worker);
    try store.put(private_key, payload, .forever, 0);

    try testing.expectError(error.ServiceAlreadyStarted, duplicate.start(&worker));
    duplicate.deinit();
    const ready = owner.readiness();
    const present = store.contains(private_key, 1);
    owner.stop(&worker);
    try testing.expectEqual(null, ready);
    try testing.expect(try present);
    try expect_empty(&store);
}

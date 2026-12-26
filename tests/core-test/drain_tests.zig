const std = @import("std");
const support = @import("test_support");
const testing = std.testing;

test "drain: finish when quiet or force outstanding work at the deadline" {
    const window = support.drain.Window.start(100, 50);
    try testing.expectEqual(.finish, window.step(100, false));
    try testing.expectEqual(.wait, window.step(100, true));
    try testing.expectEqual(.wait, window.step(149, true));
    try testing.expectEqual(.abort, window.step(150, true));
    try testing.expectEqual(.abort, window.step(151, true));
    try testing.expectEqual(.finish, window.step(151, false));
}

test "drain: zero disables grace and large deadlines saturate" {
    const immediate = support.drain.Window.start(100, 0);
    try testing.expectEqual(.abort, immediate.step(100, true));
    const max = std.math.maxInt(u64);
    const saturated = support.drain.Window.start(max - 1, 10);
    try testing.expectEqual(.wait, saturated.step(max - 1, true));
    try testing.expectEqual(.abort, saturated.step(max, true));
}

test "drain: grace is independent of keep-alive and request timeouts" {
    const builder = support.Server.builder(testing.io).with_max_clients(1);
    try testing.expectEqual(5000, builder.configuration().drain_grace_ms);
    const configured = builder.with_drain_grace_ms(17).with_idle_timeout_ms(0).with_header_read_timeout_ms(0);
    var server = try configured.build(testing.allocator);
    defer server.deinit();
    try testing.expectEqual(17, server.worker_config.drain_grace_ms);
    try testing.expectEqual(0, configured.with_drain_grace_ms(0).configuration().drain_grace_ms);
}

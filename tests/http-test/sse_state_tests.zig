const std = @import("std");
const sse = @import("test_support").sse;

test "sse formatter preserves empty fields and all line endings" {
    var bytes: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "event: update\nid: cursor 1\ndata: a\ndata: \ndata:  b\ndata: c\ndata: \n\n",
        try sse.format_event(&bytes, "update", "a\r\n\r\n b\rc\n", "cursor 1"),
    );
    try std.testing.expectEqualStrings("id: \ndata: \n\n", try sse.format_event(&bytes, null, "", ""));
    try std.testing.expectEqualStrings("data: \n\n", try sse.format_event(&bytes, null, "", null));
    try std.testing.expectEqualStrings(": a\n: b\n: c\n: \n\n", try sse.format_comment(&bytes, "a\rb\r\nc\n"));
}

test "sse formatter checks full record before writing any bytes" {
    var bytes: [12]u8 = @splat(0x5a);
    const original = bytes;
    try std.testing.expectError(error.InvalidEventName, sse.format_event(&bytes, "a\rb", "x", null));
    try std.testing.expectError(error.InvalidEventId, sse.format_event(&bytes, null, "x", "a\x00b"));
    try std.testing.expectError(error.InvalidEventId, sse.format_event(&bytes, null, "x", "a\nb"));
    try std.testing.expectError(error.InvalidUtf8, sse.format_event(&bytes, null, "\xff", null));
    try std.testing.expectError(error.RecordTooLarge, sse.format_event(bytes[0..8], null, "x", null));
    try std.testing.expectError(error.RecordTooLarge, sse.format_comment(bytes[0..3], ""));
    try std.testing.expectEqualSlices(u8, &original, &bytes);
    try std.testing.expectEqualStrings("data: x\n\n", try sse.format_event(bytes[0..9], null, "x", null));
    try std.testing.expectEqual(@as(u8, 0x5a), bytes[9]);
}

test "sse event IDs round trip through HTTP header fields" {
    var bytes: [40]u8 = @splat(0x5a);
    const original = bytes;
    for ([_][]const u8{ " start", "end ", "\tstart", "end\t", "a\x01b", "a\x7fb" }) |id| {
        try std.testing.expect(!sse.valid_event_id(id));
        try std.testing.expectError(error.InvalidEventId, sse.format_event(&bytes, null, "", id));
    }
    try std.testing.expectEqualSlices(u8, &original, &bytes);
    const id = "utfé\tvalue with spaces";
    try std.testing.expect(sse.valid_event_id(id));
    try std.testing.expectEqualStrings("id: " ++ id ++ "\ndata: \n\n", try sse.format_event(&bytes, null, "", id));
}

test "sse rejects unusable route limits before reserving a slot" {
    var pool = try sse.Pool.init(std.testing.allocator, 1, 32);
    defer pool.deinit(std.testing.allocator);
    const limits = [_]sse.Options{ .{ .max_pending_bytes = 0 }, .{ .max_record_bytes = 0 }, .{ .max_pending_bytes = 3 } };
    for (limits) |options| {
        const session = pool.acquire(options) catch |err| {
            try std.testing.expectEqual(error.InvalidSseCapacity, err);
            continue;
        };
        session.release();
        return error.AcceptedInvalidSseCapacity;
    }
    try std.testing.expectEqual(@as(usize, 0), pool.active_count());
    const session = try pool.acquire(.{ .max_pending_bytes = 4, .max_record_bytes = 4 });
    defer session.release();
    try std.testing.expectEqual(.queued, try session.send_comment(""));
}

const Transport = struct {
    wake_count: usize = 0,
    abort_count: usize = 0,
    occupied: usize = 0,
    release_on_wake: ?sse.Session = null,

    fn wake(context: *anyopaque, _: u32) void {
        const transport: *Transport = @ptrCast(@alignCast(context));
        transport.wake_count += 1;
        if (transport.release_on_wake) |session| {
            if (session.is_active()) session.slot.release();
        }
    }

    fn abort(context: *anyopaque, _: u32) void {
        const transport: *Transport = @ptrCast(@alignCast(context));
        transport.abort_count += 1;
    }

    fn occupancy(context: *anyopaque, _: u32) usize {
        const transport: *const Transport = @ptrCast(@alignCast(context));
        return transport.occupied;
    }

    fn binding(transport: *Transport) sse.Binding {
        return .{ .context = transport, .wake = wake, .abort = abort, .occupancy = occupancy };
    }
};

fn expect_record(session: sse.Session, record: []const u8) !void {
    const actual = session.slot.peek() orelse return error.ExpectedRecord;
    try std.testing.expectEqualStrings(record, actual);
    session.slot.consume(actual.len);
}

test "sse worker pool keeps a wrapped record contiguous and rejects stale generations" {
    var pool = try sse.Pool.init(std.testing.allocator, 1, 30);
    defer pool.deinit(std.testing.allocator);
    var transport: Transport = .{};
    const session = try pool.acquire(.{});
    session.slot.activate(transport.binding());
    try std.testing.expectError(error.SsePoolExhausted, pool.acquire(.{}));
    try std.testing.expectEqual(.queued, try session.send_event(null, "a", null));
    try std.testing.expectEqual(.queued, try session.send_event(null, "b", null));
    try expect_record(session, "data: a\n\n");
    try std.testing.expectEqual(.queued, try session.send_event(null, "wrap", null));
    try expect_record(session, "data: b\n\n");
    try std.testing.expectEqualStrings("data: wrap\n\n", session.slot.peek().?);
    session.slot.consume(7);
    try expect_record(session, "rap\n\n");
    try std.testing.expectEqual(null, session.slot.peek());

    session.close();
    const wake_count = transport.wake_count;
    session.close();
    try std.testing.expectEqual(wake_count, transport.wake_count);
    try std.testing.expectError(error.SseClosed, session.send_comment("closed"));
    session.slot.release();
    try std.testing.expectEqual(@as(usize, 0), pool.active_count());

    const reused = try pool.acquire(.{ .max_record_bytes = 9 });
    defer reused.slot.release();
    reused.slot.activate(transport.binding());
    try std.testing.expectEqual(session.slot, reused.slot);
    session.release();
    session.close();
    try std.testing.expectError(error.SseClosed, session.send_comment("stale"));
    try std.testing.expectError(error.RecordTooLarge, reused.send_event(null, "xx", null));
    reused.release();
    try std.testing.expectEqual(.queued, try reused.send_event(null, "x", null));
    try expect_record(reused, "data: x\n\n");
}

test "sse feed replays retained cursor after ring wrap and queues live events after replay" {
    var pool = try sse.Pool.init(std.testing.allocator, 2, 128);
    defer pool.deinit(std.testing.allocator);
    var feed = try sse.Feed.init(std.testing.allocator, 3, 54);
    defer feed.deinit(std.testing.allocator);

    _ = try feed.publish(null, "one", "1");
    _ = try feed.publish(null, "two", "2");
    _ = try feed.publish(null, "three", "3");
    _ = try feed.publish(null, "four", "4");

    const resumed = try pool.acquire(.{ .feed = &feed });
    defer resumed.slot.release();
    try std.testing.expect(!try feed.prepare(resumed, "1"));
    try std.testing.expectEqual(null, resumed.slot.peek());
    try std.testing.expect(try feed.prepare(resumed, "2"));
    var resumed_transport: Transport = .{};
    resumed.slot.activate(resumed_transport.binding());
    resumed.slot.consume(4);

    const live = try pool.acquire(.{ .feed = &feed });
    defer live.slot.release();
    try std.testing.expect(try feed.prepare(live, ""));
    var live_transport: Transport = .{};
    live.slot.activate(live_transport.binding());
    const counts = try feed.publish(null, "five", "5");
    try std.testing.expectEqual(sse.PublishResult{ .queued = 2 }, counts);
    try std.testing.expectEqual(sse.PublishResult{ .queued = 2 }, try feed.publish(null, "six", "6"));
    try expect_record(resumed, "3\ndata: three\n\n");
    try expect_record(resumed, "id: 4\ndata: four\n\n");
    try expect_record(resumed, "id: 5\ndata: five\n\n");
    try expect_record(resumed, "id: 6\ndata: six\n\n");
    try expect_record(live, "id: 5\ndata: five\n\n");
    try expect_record(live, "id: 6\ndata: six\n\n");
}

test "sse feed discards newest whole record or aborts at the route budget" {
    var pool = try sse.Pool.init(std.testing.allocator, 2, 80);
    defer pool.deinit(std.testing.allocator);
    var feed = try sse.Feed.init(std.testing.allocator, 4, 128);
    defer feed.deinit(std.testing.allocator);
    const drop = try pool.acquire(.{ .feed = &feed, .max_pending_bytes = 32, .overflow = .drop_newest });
    defer drop.slot.release();
    const disconnect = try pool.acquire(.{ .feed = &feed, .max_pending_bytes = 32 });
    defer disconnect.slot.release();
    try std.testing.expect(try feed.prepare(drop, null));
    try std.testing.expect(try feed.prepare(disconnect, null));
    var dropped_transport: Transport = .{};
    var disconnected_transport: Transport = .{};
    drop.slot.activate(dropped_transport.binding());
    disconnect.slot.activate(disconnected_transport.binding());

    try std.testing.expectEqual(sse.PublishResult{ .queued = 2 }, try feed.publish(null, "first", "1"));
    drop.slot.consume(7);
    dropped_transport.occupied = 7;
    try std.testing.expectEqual(
        sse.PublishResult{ .dropped = 1, .disconnected = 1 },
        try feed.publish(null, "second", "2"),
    );
    try std.testing.expectEqual(@as(usize, 1), disconnected_transport.abort_count);
    try std.testing.expectEqual(@as(usize, 0), dropped_transport.abort_count);
    try expect_record(drop, "ata: first\n\n");
    try std.testing.expectEqual(null, drop.slot.peek());
    dropped_transport.occupied = 0;
    try std.testing.expectEqual(sse.PublishResult{ .queued = 1 }, try feed.publish(null, "third", "3"));
    try expect_record(drop, "id: 3\ndata: third\n\n");
}

test "sse rejects oversized replay before enrollment and allocates only at startup" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    const allocator = counter.allocator();
    var pool = try sse.Pool.init(allocator, 1, 80);
    defer pool.deinit(allocator);
    var feed = try sse.Feed.init(allocator, 4, 128);
    defer feed.deinit(allocator);
    const startup_allocations = counter.alloc_index;
    counter.fail_index = startup_allocations;

    const payloads = [_][]const u8{ "first", "second", "third" };
    for (payloads, 1..) |payload, index| {
        const id: [1]u8 = .{'0' + @as(u8, @intCast(index))};
        try std.testing.expectEqual(sse.PublishResult{}, try feed.publish(null, payload, &id));
    }

    const bounded = try pool.acquire(.{ .feed = &feed, .max_pending_bytes = 20 });
    try std.testing.expectError(error.SseReplayCapacity, feed.prepare(bounded, "1"));
    try std.testing.expectEqual(null, bounded.slot.peek());
    try std.testing.expectError(error.InvalidEventId, feed.prepare(bounded, "\xff"));
    try std.testing.expect(try feed.prepare(bounded, "2"));
    var transport: Transport = .{};
    bounded.slot.activate(transport.binding());
    try expect_record(bounded, "id: 3\ndata: third\n\n");
    bounded.slot.release();

    for (0..128) |_| {
        const session = try pool.acquire(.{});
        session.slot.activate(transport.binding());
        try std.testing.expectEqual(.queued, try session.send_comment("ping"));
        try expect_record(session, ": ping\n\n");
        session.close();
        session.slot.release();
        try std.testing.expectError(error.SseClosed, session.send_event(null, "late", null));
    }
    try std.testing.expectEqual(@as(usize, 0), pool.active_count());
    try std.testing.expectEqual(startup_allocations, counter.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), counter.resize_index);
    try std.testing.expect(!counter.has_induced_failure);
}

test "sse fanout survives writer cleanup of a sibling subscriber" {
    var pool = try sse.Pool.init(std.testing.allocator, 3, 80);
    defer pool.deinit(std.testing.allocator);
    var feed = try sse.Feed.init(std.testing.allocator, 4, 128);
    defer feed.deinit(std.testing.allocator);

    const survivor = try pool.acquire(.{ .feed = &feed });
    defer survivor.slot.release();
    try std.testing.expect(try feed.prepare(survivor, null));
    var surviving_transport: Transport = .{};
    survivor.slot.activate(surviving_transport.binding());

    const sibling = try pool.acquire(.{ .feed = &feed });
    defer sibling.slot.release();
    try std.testing.expect(try feed.prepare(sibling, null));
    var sibling_transport: Transport = .{};
    sibling.slot.activate(sibling_transport.binding());

    const trigger = try pool.acquire(.{ .feed = &feed });
    defer trigger.slot.release();
    try std.testing.expect(try feed.prepare(trigger, null));
    var triggering_transport: Transport = .{ .release_on_wake = sibling };
    trigger.slot.activate(triggering_transport.binding());

    try std.testing.expectEqual(sse.PublishResult{ .queued = 2, .disconnected = 1 }, try feed.publish(null, "x", null));
    try std.testing.expect(!sibling.is_active());
    try expect_record(trigger, "data: x\n\n");
    try expect_record(survivor, "data: x\n\n");
}

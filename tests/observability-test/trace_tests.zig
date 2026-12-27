//! Exercise propagation and span ownership through the public tracing interface.

const std = @import("std");
const testing = std.testing;
const trace = @import("test_support").public_api.trace;

const sampled = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
const unsampled = sampled[0..53] ++ "00";

test "trace: lowercase W3C identifiers and sampled bit round-trip" {
    const context = try trace.parse_traceparent(sampled);
    try testing.expectEqual(1, context.flags);
    try testing.expectEqual(0x4b, context.trace_id[0]);
    try testing.expectEqual(0xb7, context.span_id[7]);
    try testing.expectEqualStrings(sampled, &try trace.format_traceparent(context));
    const other = try trace.parse_traceparent(unsampled);
    try testing.expectEqual(0, other.flags);
    try testing.expectEqualStrings(unsampled, &try trace.format_traceparent(other));

    // Future versions can extend the fixed prefix. Version 00 emits only known flags.
    const future = try trace.parse_traceparent("01" ++ sampled[2..53] ++ "f9-opaque");
    try testing.expectEqualStrings(sampled, &try trace.format_traceparent(future));
    var invalid = context;
    invalid.trace_id = @splat(0);
    try testing.expectError(error.InvalidTraceparent, trace.format_traceparent(invalid));
    invalid = context;
    invalid.span_id = @splat(0);
    try testing.expectError(error.InvalidTraceparent, trace.format_traceparent(invalid));
}

test "trace: reject malformed lengths, separators, IDs, flags and version" {
    for (0..sampled.len) |len| {
        try testing.expectError(error.InvalidTraceparent, trace.parse_traceparent(sampled[0..len]));
    }
    for (0..sampled.len) |index| {
        var malformed = sampled.*;
        malformed[index] = 'A';
        try testing.expectError(error.InvalidTraceparent, trace.parse_traceparent(&malformed));
    }
    const malformed = [_][]const u8{
        sampled ++ "-extra",
        "ff" ++ sampled[2..],
        "01" ++ sampled[2..] ++ "extra",
        "01" ++ sampled[2..] ++ "-\r\n",
        "00-00000000000000000000000000000000" ++ sampled[35..],
        sampled[0..36] ++ "0000000000000000-01",
        sampled[0..53] ++ "0g",
        sampled[0..53] ++ "+1",
        sampled[0..53] ++ "_1",
    };
    for (malformed) |value| {
        try testing.expectError(error.InvalidTraceparent, trace.parse_traceparent(value));
    }
}

test "trace: tracestate validates the W3C member grammar and preserves ordering" {
    const state = "rojo=00f067aa0ba902b7,\t ,9a-_*/@vendor1= value with spaces";
    try testing.expectEqualStrings(state, try trace.parse_tracestate(state));
    try testing.expectEqualStrings("", try trace.parse_tracestate(""));
    try testing.expectEqualStrings("", try trace.parse_tracestate(" \t, ,"));
    var buffer: [state.len]u8 = undefined;
    try testing.expectEqualStrings(state, try trace.format_tracestate(state, &buffer));
    try testing.expectError(error.NoSpaceLeft, trace.format_tracestate(state, buffer[1..]));
    try testing.expectError(error.InvalidTracestate, trace.format_tracestate("bad", &buffer));

    const malformed = [_][]const u8{
        "=value",   "a=",      "A=1",    "1=2",    "a.=1",
        "a=1,b",    "a=  ",    "a =v",   "a=1=2",  "a=1,a=2",
        "a=1, a=1", "@a=1",    "a@=1",   "a@2=1",  "a@b@c=1",
        "a=1\t2",   "a=1\r\n", "a=\x7f", "a=\xff", "a@aaaaaaaaaaaaaaa=1",
    };
    for (malformed) |value| {
        try testing.expectError(error.InvalidTracestate, trace.parse_tracestate(value));
    }
}

test "trace: tracestate caps field bytes, member count, keys, tenants and values" {
    const key: [257]u8 = @splat('k');
    const value: [257]u8 = @splat('v');
    const valid = key[0..256] ++ "=" ++ value[0..255];
    try testing.expectEqualStrings(valid, try trace.parse_tracestate(valid));
    try testing.expectError(error.InvalidTracestate, trace.parse_tracestate(valid ++ "x"));
    try testing.expectError(error.InvalidTracestate, trace.parse_tracestate(key ++ "=v"));
    try testing.expectError(error.InvalidTracestate, trace.parse_tracestate("a=" ++ value));
    const tenant = key[0..241] ++ "@aaaaaaaaaaaaaa=v";
    try testing.expectEqualStrings(tenant, try trace.parse_tracestate(tenant));
    try testing.expectError(error.InvalidTracestate, trace.parse_tracestate("k" ++ tenant));
    const list = "a=1,b=1,c=1,d=1,e=1,f=1,g=1,h=1,i=1,j=1,k=1,l=1,m=1,n=1,o=1,p=1," ++
        "q=1,r=1,s=1,t=1,u=1,v=1,w=1,x=1,y=1,z=1,aa=1,ab=1,ac=1,ad=1,ae=1,af=1";
    try testing.expectEqualStrings(list, try trace.parse_tracestate(list));
    try testing.expectError(error.InvalidTracestate, trace.parse_tracestate(list ++ ",ag=1"));
}

test "trace: invalid tracestate leaves the parent intact, invalid parents discard both" {
    try testing.expect(trace.inbound(null, "a=v") == null);
    try testing.expect(trace.inbound("bad", "a=v") == null);
    const continued = trace.inbound(sampled, "invalid").?;
    try testing.expectEqualStrings("", continued.tracestate);
    try testing.expectEqualDeep(try trace.parse_traceparent(sampled), continued.context);

    var headers = trace.Headers{};
    trace.add_header(&headers, "TraceState", "a=x");
    trace.add_header(&headers, "cookie", "credential");
    trace.add_header(&headers, "TRACEPARENT", sampled);
    trace.add_header(&headers, "tracestate", "b=y");
    try testing.expectEqualStrings("a=x,b=y", trace.extract(&headers).?.tracestate);
    const excessive: [512]u8 = @splat('x');
    trace.add_header(&headers, "tracestate", &excessive);
    trace.add_header(&headers, "tracestate", "c=z");
    try testing.expectEqualStrings("", trace.extract(&headers).?.tracestate);
    trace.add_header(&headers, "traceparent", sampled);
    try testing.expect(trace.extract(&headers) == null);
}

/// A deterministic source lets tests force either side of the ratio threshold.
fn fill(context: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const byte: *u8 = @ptrCast(context orelse return error.EntropyFailed);
    @memset(bytes, byte.*);
    byte.* +%= 1;
}

fn make_worker(slots: []trace.Slot, queue: []trace.Span, byte: *u8) trace.Worker {
    return .{
        .slots = slots,
        .queue = .{ .storage = queue },
        .entropy = .{ .context = byte, .fill = fill },
    };
}

test "trace redaction: keep secrets out of text and integer attributes before storage" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    const handle = try trace.start(&worker, .{ .name = "catalog", .start_ns = 1 });
    const keys = [_][]const u8{
        "Authorization",       "HTTP.REQUEST.HEADER.cOoKiE", "http.response.header.set_cookie",
        "proxy-authorization", "X-Api-Key",                  "auth.access_token",
        "jwt",                 "client_secret",              "password",
        "refresh-token",       "url.full",                   "url.query",
        "http.target",         "query_string",               "db.statement",
        "db.query.text",       "db.query.parameter.0",       "URI",
        "X-Original-URI",      "http.request.uri",           "path",
        "http.request.path",   "x-original-path",            "http.request.header.tracestate",
    };
    for (keys) |key| {
        try testing.expect(!trace.attribute(handle, key, "private-marker"));
        try testing.expect(!trace.attribute_int(handle, key, 1234));
    }
    try testing.expect(trace.attribute(handle, "db.statement.name", "fetch"));
    try testing.expect(trace.attribute(handle, "http.route", "/item/:id"));
    trace.end(handle, 2);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqual(2, span.attribute_count);
    try testing.expectEqual(keys.len * 2, span.dropped_attributes);
}

const sensitive_state = "token=private-one,\t vendor=abc, auth-token@system=private-two," ++
    "7@secret=private-three,other=public,token@system=private-four,auth*token=private-five";
const exported_state = "vendor=abc,other=public";

test "trace redaction: propagate active tracestate and remove secrets before publication" {
    var slots: [2]trace.Slot = @splat(.{});
    var queue: [2]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    const server = try trace.start(&worker, .{
        .name = "request",
        .start_ns = 1,
        .parent = trace.inbound(sampled, sensitive_state),
    });
    const child = try trace.start(&worker, .{
        .name = "outbound",
        .start_ns = 2,
        .parent = trace.parent(server),
    });
    try testing.expectEqualStrings(sensitive_state, trace.parent(child).tracestate);
    trace.end(child, 3);
    try testing.expectEqualStrings(sensitive_state, trace.parent(server).tracestate);
    trace.end(server, 4);
    for (0..queue.len) |_| {
        var span: trace.Span = undefined;
        try testing.expect(trace.pop(&worker.queue, &span));
        // Check the copied backing array, including bytes beyond the logical length.
        try testing.expect(std.mem.find(u8, &span.tracestate, "private") == null);
        try testing.expectEqualStrings(exported_state, span.tracestate[0..span.tracestate_len]);
    }
    for (&slots) |*slot| {
        try testing.expect(std.mem.find(u8, &slot.span.tracestate, "private") == null);
    }
}

test "trace redaction: unsampled spans release sensitive state after propagation" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    const handle = try trace.start(&worker, .{
        .name = "unsampled",
        .start_ns = 1,
        .parent = trace.inbound(unsampled, sensitive_state),
    });
    try testing.expectEqualStrings(sensitive_state, trace.parent(handle).tracestate);
    trace.end(handle, 2);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expect(std.mem.find(u8, &slots[0].span.tracestate, "private") == null);
}

test "trace redaction: OTLP rejects malformed direct tracestate before export" {
    const otlp = @import("test_support").public_api.otlp;
    var span = trace.Span{ .context = try trace.parse_traceparent(sampled), .name_len = 1 };
    span.name[0] = 's';
    const state = "vendor=x,token =private";
    @memcpy(span.tracestate[0..state.len], state);
    span.tracestate_len = state.len;
    var output: [1024]u8 = undefined;
    try testing.expectError(error.InvalidSpan, otlp.encode(&.{span}, .{
        .service_name = "shop",
    }, &output));
}

test "trace redaction: OTLP filters direct tracestate and URI metadata per span" {
    const otlp = @import("test_support").public_api.otlp;
    const field = @import("otlp_tests.zig").field;
    var spans: [3]trace.Span = @splat(.{ .context = try trace.parse_traceparent(sampled) });
    const states = [_][]const u8{ sensitive_state, "password=private-five", "vendor=abc" };
    const keys = [_][]const u8{ "http.request.uri", "X-Original-URI", "path" };
    for (&spans, states, keys) |*span, state, key| {
        span.name[0] = 's';
        span.name_len = 1;
        @memcpy(span.tracestate[0..state.len], state);
        span.tracestate_len = @intCast(state.len);
        const attribute = &span.attributes[0];
        @memcpy(attribute.key[0..key.len], key);
        attribute.key_len = @intCast(key.len);
        const value = "/orders?key=private-six";
        @memcpy(attribute.value[0..value.len], value);
        attribute.value_len = value.len;
        span.attribute_count = 1;
    }
    var output: [1024]u8 = undefined;
    const encoded = try otlp.encode(&spans, .{ .service_name = "shop" }, &output);
    try testing.expect(std.mem.find(u8, encoded, "private") == null);
    const resources = (try field(encoded, 1, 0)).bytes;
    const scope = (try field(resources, 2, 0)).bytes;
    for (states, &spans, 0..) |state, *input, index| {
        try testing.expectEqualStrings(state, input.tracestate[0..input.tracestate_len]);
        const wire = (try field(scope, 2, index)).bytes;
        try testing.expectError(error.MissingField, field(wire, 9, 0));
        try testing.expectEqual(1, (try field(wire, 10, 0)).varint);
        switch (index) {
            0 => try testing.expectEqualStrings(exported_state, (try field(wire, 3, 0)).bytes),
            1 => try testing.expectError(error.MissingField, field(wire, 3, 0)),
            else => try testing.expectEqualStrings("vendor=abc", (try field(wire, 3, 0)).bytes),
        }
    }
}

test "trace: root sampling uses injected IDs and validates configuration and entropy" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 0x20;
    var worker = make_worker(&slots, &queue, &byte);
    worker.ratio_ppm = 500_000;
    const options = trace.Start{ .name = "operation", .start_ns = 10 };
    const recorded = try trace.start(&worker, options);
    const expected_id: [16]u8 = @splat(0x20);
    try testing.expectEqualSlices(u8, &expected_id, &recorded.context.trace_id);
    try testing.expectEqual(1, recorded.context.flags);
    trace.end(recorded, 20);

    byte = 0x90;
    const skipped = try trace.start(&worker, options);
    try testing.expectEqual(0, skipped.context.flags);
    trace.end(skipped, 20);
    try testing.expectEqual(1, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expect(span.parent_span_id == null);
    try testing.expectEqualDeep(recorded.context, span.context);
    try testing.expectEqual(trace.Status.unset, span.status);

    worker.ratio_ppm = 0;
    const never = try trace.start(&worker, options);
    try testing.expectEqual(0, never.context.flags);
    trace.end(never, 10);
    worker.ratio_ppm = 1_000_001;
    try testing.expectError(error.InvalidRatio, trace.start(&worker, options));
    worker.ratio_ppm = 1_000_000;
    byte = 0;
    try testing.expectError(error.EntropyFailed, trace.start(&worker, options));
    worker.entropy.context = null;
    try testing.expectError(error.EntropyFailed, trace.start(&worker, options));
    try testing.expectEqual(0, trace.pending(&worker.queue));
}

test "trace: unsampled context propagates across hops without recording or counting drops" {
    var slots: [2]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 0x60;
    var worker = make_worker(&slots, &queue, &byte);
    var state = "vendor=parent".*;
    const server = try trace.start(&worker, .{
        .name = "request",
        .kind = .server,
        .start_ns = 1,
        .parent = trace.inbound(unsampled, &state),
    });
    @memset(&state, 'x');
    const child = try trace.start(&worker, .{
        .name = "outbound",
        .kind = .client,
        .start_ns = 2,
        .parent = trace.parent(server),
    });
    trace.end(server, 3);
    try testing.expectEqualStrings("vendor=parent", trace.parent(child).tracestate);
    const header = try trace.format_traceparent(child.context);
    try testing.expectEqualStrings(unsampled[0..36] ++ "6161616161616161-00", &header);
    try testing.expect(!trace.attribute(child, "name", "value"));
    try testing.expect(!trace.event(child, "event", 4));
    trace.end(child, 5);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
}

test "trace: sampled parent overrides zero ratio and completed spans own all bytes" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [2]trace.Span = undefined;
    var byte: u8 = 0x55;
    var worker = make_worker(&slots, &queue, &byte);
    worker.ratio_ppm = 0;
    var name = "request".*;
    var key = "http.route".*;
    var value = "/notes/:id".*;
    var event = "response".*;
    var state = "vendor=x".*;
    const remote = trace.inbound(sampled, &state).?;
    const handle = try trace.start(&worker, .{
        .name = &name,
        .kind = .server,
        .start_ns = 100,
        .parent = remote,
    });
    try testing.expectEqual(1, handle.context.flags);
    try testing.expectEqualSlices(u8, &remote.context.trace_id, &handle.context.trace_id);
    try testing.expect(trace.attribute(handle, &key, &value));
    try testing.expect(trace.attribute_int(handle, "status", 502));
    try testing.expect(trace.event(handle, &event, 120));
    trace.set_status(handle, .failed);
    @memset(&state, 'x');
    @memset(&name, 'x');
    @memset(&key, 'x');
    @memset(&value, 'x');
    @memset(&event, 'x');
    trace.end(handle, 200);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqualDeep(handle.context, span.context);
    try testing.expectEqualSlices(u8, &remote.context.span_id, &span.parent_span_id.?);
    try testing.expectEqualStrings("request", span.name[0..span.name_len]);
    try testing.expectEqualStrings("vendor=x", span.tracestate[0..span.tracestate_len]);
    try testing.expectEqual(trace.Kind.server, span.kind);
    try testing.expectEqual(trace.Status.failed, span.status);
    try testing.expectEqual(100, span.start_ns);
    try testing.expectEqual(200, span.end_ns);
    try testing.expectEqual(2, span.attribute_count);
    const route = &span.attributes[0];
    try testing.expectEqualStrings("http.route", route.key[0..route.key_len]);
    try testing.expectEqualStrings("/notes/:id", route.value[0..route.value_len]);
    try testing.expectEqual(502, span.attributes[1].integer.?);
    try testing.expectEqual(1, span.event_count);
    const response = &span.events[0];
    try testing.expectEqualStrings("response", response.name[0..response.name_len]);
    try testing.expectEqual(120, response.time_ns);
    try testing.expect(!trace.pop(&worker.queue, &span));
}

test "trace: reject invalid data and count dropped events and attributes without truncation" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    const excessive: [trace.max_value + 1]u8 = @splat('a');
    const invalid = [_][]const u8{ "", "\xff", excessive[0 .. trace.max_name + 1] };
    for (invalid) |name| {
        try testing.expectError(error.InvalidName, trace.start(&worker, .{
            .name = name,
            .start_ns = 0,
        }));
    }
    var parent = trace.inbound(sampled, null).?;
    parent.tracestate = "x=\r\n";
    try testing.expectError(error.InvalidTracestate, trace.start(&worker, .{
        .name = "valid",
        .start_ns = 0,
        .parent = parent,
    }));
    const handle = try trace.start(&worker, .{
        .name = excessive[0..trace.max_name],
        .start_ns = 10,
    });
    try testing.expect(!trace.attribute(handle, "", "empty key"));
    try testing.expect(!trace.attribute(handle, &excessive, ""));
    try testing.expect(!trace.attribute(handle, "key", &excessive));
    try testing.expect(!trace.attribute(handle, "\xff", "valid"));
    try testing.expect(!trace.attribute(handle, "key", "\xff"));
    try testing.expect(!trace.attribute_int(handle, "large", std.math.maxInt(u64)));
    for (0..trace.max_attributes) |i| {
        const key = [_]u8{'a' + @as(u8, @intCast(i))};
        try testing.expect(trace.attribute(handle, &key, excessive[0..trace.max_value]));
    }
    try testing.expect(!trace.attribute(handle, "another", ""));
    try testing.expect(trace.attribute_int(handle, "a", 99));
    try testing.expect(trace.attribute(handle, "a", "replacement"));
    for (0..trace.max_events) |i| {
        try testing.expect(trace.event(handle, "event", 10 + i));
    }
    try testing.expect(!trace.event(handle, "overflow", 20));
    try testing.expect(!trace.event(handle, &excessive, 20));
    trace.end(handle, 30);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqual(trace.max_attributes, span.attribute_count);
    try testing.expectEqual(trace.max_events, span.event_count);
    try testing.expectEqual(7, span.dropped_attributes);
    try testing.expectEqual(2, span.dropped_events);
    const replacement = &span.attributes[0];
    try testing.expect(replacement.integer == null);
    try testing.expectEqualStrings("replacement", replacement.value[0..replacement.value_len]);
    try testing.expect(std.mem.allEqual(u8, replacement.value[replacement.value_len..], 0));
}

test "trace: stale handles cannot mutate recycled slots even when IDs repeat" {
    try testing.expect(@sizeOf(trace.Handle) <= 64);
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [2]trace.Span = undefined;
    var byte: u8 = 2;
    var worker = make_worker(&slots, &queue, &byte);
    const first = try trace.start(&worker, .{ .name = "first", .start_ns = 10 });
    try testing.expect(trace.attribute(first, "first", "private"));
    trace.end(first, 5);
    byte = 2;
    const second = try trace.start(&worker, .{ .name = "second", .start_ns = 20 });
    try testing.expect(!trace.attribute(first, "bad", "stale"));
    try testing.expect(!trace.event(first, "bad", 21));
    trace.set_status(first, .failed);
    trace.end(first, 22);
    try testing.expectEqual(1, trace.pending(&worker.queue));
    trace.set_status(second, .ok);
    trace.end(second, 30);
    trace.end(second, 40);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqual(10, span.end_ns);
    try testing.expectEqualStrings("first", span.name[0..span.name_len]);
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqualStrings("second", span.name[0..span.name_len]);
    try testing.expectEqual(30, span.end_ns);
    try testing.expectEqual(0, span.attribute_count);
    try testing.expectEqual(0, span.event_count);
    try testing.expectEqual(trace.Status.ok, span.status);
    try testing.expectEqual(0, trace.dropped(&worker));
}

test "trace: active pool and completed queue drop newest and preserve propagation" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 0x30;
    var worker = make_worker(&slots, &queue, &byte);
    const held = try trace.start(&worker, .{ .name = "held", .start_ns = 1 });
    const overflow = try trace.start(&worker, .{
        .name = "dropped",
        .start_ns = 2,
        .parent = trace.parent(held),
    });
    try testing.expectEqualSlices(u8, &held.context.trace_id, &overflow.context.trace_id);
    try testing.expect(!std.mem.eql(u8, &held.context.span_id, &overflow.context.span_id));
    try testing.expectEqual(1, overflow.context.flags);
    try testing.expect(!trace.attribute(overflow, "a", "b"));
    trace.end(overflow, 3);
    trace.end(held, 4);
    try testing.expectEqual(1, trace.dropped(&worker));
    const full = try trace.start(&worker, .{ .name = "queue full", .start_ns = 5 });
    trace.end(full, 6);
    try testing.expectEqual(2, trace.dropped(&worker));
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqualStrings("held", span.name[0..span.name_len]);
    worker.queue.export_drops.store(std.math.maxInt(u64), .monotonic);
    try testing.expectEqual(std.math.maxInt(u64), trace.dropped(&worker));
}

test "trace: queue supports non-power-of-two capacities across repeated wraparound" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [3]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    var span: trace.Span = undefined;
    for (0..8) |cycle| {
        for (0..queue.len) |i| {
            const handle = try trace.start(&worker, .{ .name = "call", .start_ns = cycle * 3 + i });
            trace.end(handle, 100);
            try testing.expectEqual(i + 1, trace.pending(&worker.queue));
        }
        for (0..queue.len) |i| {
            try testing.expect(trace.pop(&worker.queue, &span));
            try testing.expectEqual(cycle * 3 + i, span.start_ns);
        }
        try testing.expect(!trace.pop(&worker.queue, &span));
    }
    try testing.expectEqual(0, trace.dropped(&worker));
}

test "trace: deadline discard counts the consumer snapshot and leaves the queue reusable" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [3]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    for ([_]usize{ 0, 3, 2, 3, 1 }) |count| {
        for (0..count) |i| {
            const handle = try trace.start(&worker, .{ .name = "call", .start_ns = i });
            trace.end(handle, 10);
        }
        try testing.expectEqual(count, trace.discard_pending(&worker.queue));
        try testing.expectEqual(0, trace.pending(&worker.queue));
    }
    try testing.expectEqual(0, trace.dropped(&worker));
}

const transfer_count = 4096;

/// Check each copied record after its producer is free to overwrite the ring slot.
const Consumer = struct {
    queue: *trace.Queue,
    last: u64 = 0,
    count: u64 = 0,
    corrupt: bool = false,
};

fn consume_records(consumer: *Consumer) void {
    var span: trace.Span = undefined;
    for (0..transfer_count) |_| {
        if (!trace.pop(consumer.queue, &span)) continue;
        if (span.start_ns <= consumer.last or span.end_ns != span.start_ns + 1) {
            consumer.corrupt = true;
        }
        if (span.attributes[0].integer != @as(i64, @intCast(span.start_ns))) {
            consumer.corrupt = true;
        }
        consumer.count += 1;
        consumer.last = span.start_ns;
    }
}

test "trace: exporter and worker concurrently transfer complete records or count drops" {
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [7]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    var consumer = Consumer{ .queue = &worker.queue };
    const thread = try std.Thread.spawn(.{}, consume_records, .{&consumer});
    {
        defer thread.join();
        for (1..transfer_count + 1) |i| {
            if (byte == 0) byte = 1;
            const handle = try trace.start(&worker, .{ .name = "call", .start_ns = i });
            try testing.expect(trace.attribute_int(handle, "sequence", i));
            trace.end(handle, i + 1);
        }
    }
    // Either thread may have run first. Drain the final partial batch after join.
    consume_records(&consumer);
    try testing.expect(!consumer.corrupt);
    try testing.expectEqual(transfer_count, consumer.count + trace.dropped(&worker));
    try testing.expectEqual(0, trace.pending(&worker.queue));
}

test "fuzz: trace context and span attributes preserve bounds" {
    try testing.fuzz({}, fuzz_trace, .{ .corpus = &.{
        sampled, unsampled, "vendor=value", "a=x,a=y", "a=\r\n", "\xff", "",
    } });
}

fn fuzz_trace(_: void, smith: *testing.Smith) !void {
    @disableInstrumentation();
    var buffer: [trace.max_tracestate + 1]u8 = undefined;
    const length: usize = @intCast(smith.sliceWeightedBytes(&buffer, &.{
        .rangeAtMost(u8, 0, 255, 1),
        .rangeAtMost(u8, 'a', 'f', 4),
        .rangeAtMost(u8, '0', '9', 4),
        .value(u8, '-', 3),
        .value(u8, '=', 2),
        .value(u8, ',', 2),
    }));
    const input = buffer[0..length];
    if (trace.inbound(input, null)) |parsed| {
        const encoded = try trace.format_traceparent(parsed.context);
        try testing.expectEqualDeep(parsed.context, try trace.parse_traceparent(&encoded));
    }
    var state: [trace.max_tracestate]u8 = undefined;
    if (trace.format_tracestate(input, &state)) |encoded| {
        try testing.expectEqualStrings(encoded, try trace.parse_tracestate(encoded));
    } else |err| {
        try testing.expectEqual(error.InvalidTracestate, err);
    }
    var slots: [1]trace.Slot = @splat(.{});
    var queue: [1]trace.Span = undefined;
    var byte: u8 = 1;
    var worker = make_worker(&slots, &queue, &byte);
    const handle = try trace.start(&worker, .{ .name = "fuzz", .start_ns = 1 });
    const accepted = trace.attribute(handle, "value", input);
    trace.end(handle, 2);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&worker.queue, &span));
    try testing.expectEqual(@intFromBool(accepted), span.attribute_count);
    if (accepted) {
        const value = &span.attributes[0];
        try testing.expectEqualStrings(input, value.value[0..value.value_len]);
        try testing.expect(std.unicode.utf8ValidateSlice(input));
        const otlp = @import("test_support").public_api.otlp;
        const field = @import("otlp_tests.zig").field;
        var output: [1024]u8 = undefined;
        const encoded = try otlp.encode(&.{span}, .{ .service_name = "smith" }, &output);
        const resources = (try field(encoded, 1, 0)).bytes;
        const scope = (try field(resources, 2, 0)).bytes;
        const wire = (try field(scope, 2, 0)).bytes;
        const pair = (try field(wire, 9, 0)).bytes;
        const any_value = (try field(pair, 2, 0)).bytes;
        try testing.expectEqualStrings(input, (try field(any_value, 1, 0)).bytes);
    }
}

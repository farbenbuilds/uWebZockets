const std = @import("std");
const support = @import("fuzz_support");
const trace = support.trace;
const otlp = support.otlp;
const assert = std.debug.assert;

pub fn fuzz_one(input: []const u8) void {
    if (input.len > otlp.max_response_bytes + 1) return;
    check_response(input);
    if (input.len <= trace.max_key + 1 + trace.max_value + 1) {
        check_attribute(input) catch @panic("invalid OTLP output for a completed span");
    }
}

fn check_response(input: []const u8) void {
    const rejected = otlp.decode_response(input, otlp.max_batch_size) catch return;
    assert(input.len <= otlp.max_response_bytes);
    assert(rejected <= otlp.max_batch_size);
    if (rejected == 0) return;
    if (otlp.decode_response(input, rejected - 1)) |_| {
        @panic("collector rejected more spans than the batch contained");
    } else |err| assert(err == error.InvalidRejectionCount);
}

fn entropy(_: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    @memset(bytes, 0x33);
}

fn check_attribute(input: []const u8) !void {
    var slots: [1]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var worker: trace.Worker = .{
        .slots = &slots,
        .queue = .{ .storage = &storage },
        .entropy = .{ .context = null, .fill = entropy },
    };
    const span = try trace.start(&worker, .{ .name = "fuzz", .start_ns = 1 });
    const separator = std.mem.findScalar(u8, input, '=');
    const key = if (separator) |at| input[0..at] else "value";
    const value = if (separator) |at| input[at + 1 ..] else input;
    const accepted = trace.attribute(span, key, value);
    trace.end(span, 2);
    var finished: trace.Span = undefined;
    assert(trace.pop(&worker.queue, &finished));
    assert(finished.attribute_count == @intFromBool(accepted));

    // Decode by field number so a misplaced or dropped value is observable.
    var output: [1024]u8 = undefined;
    const encoded = try otlp.encode(&.{finished}, .{ .service_name = "fuzz" }, &output);
    const resource = try field(encoded, 1);
    const scope = try field(resource, 2);
    const wire = try field(scope, 2);
    const pair = field(wire, 9) catch |err| {
        if (!accepted and err == error.MissingField) return;
        return err;
    };
    assert(accepted);
    assert(std.mem.eql(u8, key, try field(pair, 1)));
    const any_value = try field(pair, 2);
    assert(std.mem.eql(u8, value, try field(any_value, 1)));
}

fn field(input: []const u8, number: u29) ![]const u8 {
    var decoder = try support.proto.Decoder.init(input, .{ .max_fields = 32 });
    while (try decoder.next()) |entry| {
        if (entry.number == number) return entry.value.bytes;
    }
    return error.MissingField;
}

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    fuzz_one(data[0..size]);
    return 0;
}

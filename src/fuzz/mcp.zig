//! Shared MCP checks for Smith, standalone smoke and libFuzzer.
const std = @import("std");
const assert = std.debug.assert;
const schema = @import("../mcp/schema.zig");
const wire = @import("../mcp/wire.zig");

pub const max_input_bytes = schema.max_value_bytes + 1;

const identifier: schema.Schema = .{ .integer = .{ .minimum = 1, .maximum = 42 } };
const label: schema.Schema = .{ .string = .{ .min_length = 1, .max_length = 8 } };
const declared: schema.Schema = .{ .object = &.{
    .{ .name = "id", .schema = identifier },
    .{ .name = "labels", .schema = .{ .array = &label }, .required = false },
    .{ .name = "active", .schema = .boolean, .required = false },
    .{
        .name = "ratio",
        .schema = .{ .number = .{ .minimum = -1, .maximum = 1 } },
        .required = false,
    },
} };

const call_prefix = "{\"jsonrpc\":\"2.0\",\"id\":\"\\u0031\",\"method\":\"tools/call\"," ++
    "\"params\":{\"name\":\"lookup\",\"arguments\":";
pub const seeds = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{" ++
        "\"protocolVersion\":\"2025-11-25\",\"capabilities\":{}," ++
        "\"clientInfo\":{\"name\":\"test\",\"version\":\"0\"}}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":-1,\"method\":\"tools/list\"}",
    call_prefix ++ "{\"id\":1},\"_meta\":{\"progressToken\":\"p\"}}}",
    call_prefix ++ "{\"id\":1,\"i\\u0064\":2}}}",
    call_prefix ++ "{\"id\":",
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"," ++
        "\"params\":{\"requestId\":\"1\"}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"," ++
        "\"params\":{\"progressToken\":1,\"progress\":0.5,\"total\":1}}",
    "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"\\u0069d\":2,\"method\":\"ping\"}",
    "{\"id\":42,\"labels\":[\"a\",\"\\u0062\"],\"active\":true,\"ratio\":-1}",
    "{\"id\":1,\"ratio\":1e999}",
    "{\"input\": 42 }",
    "{\"input\":4.2e1}",
    "{\"input\":1.0}",
    "{\"input\":4.20000000000000001e1}",
    "{\"input\":0}",
};

pub fn fuzz_one(input: []const u8) void {
    if (input.len > max_input_bytes) return;
    // Mutations need to reach both parsers even when the JSON-RPC envelope is invalid.
    check_arguments(input);
    check_request(input);
    if (input.len != 0) check_generated_call(input[0]);
}

fn check_request(input: []const u8) void {
    var scratch: wire.Scratch = .{};
    const request = wire.parse(input, &scratch) catch |err| {
        if (scratch.id) |id| {
            assert(err == error.InvalidParams);
            check_borrowed(input, id);
        }
        return;
    };
    if (request.id) |id| {
        check_borrowed(input, id);
        assert(id.len <= wire.max_id_bytes);
    }
    if (request.progress_token) |token| check_borrowed(input, token);
    switch (request.method) {
        .tools_call => {
            assert(request.id != null);
            assert(request.name.len > 0);
            assert(std.unicode.utf8ValidateSlice(request.name));
            // An omitted arguments field supplies a static empty object.
            if (!std.mem.eql(u8, request.arguments, "{}")) check_borrowed(input, request.arguments);
            check_arguments(request.arguments);
        },
        .progress => {
            assert(request.id == null);
            assert(request.progress_token != null);
            assert(std.math.isFinite(request.progress));
            if (request.total) |total| assert(std.math.isFinite(total));
        },
        .cancelled => assert(request.cancel_id != null),
        .initialized => assert(request.id == null),
        else => {},
    }
}

fn check_arguments(raw: []const u8) void {
    // Each candidate can satisfy at most one of these two closed schemas.
    if (schema.arguments(declared, raw) catch null) |body| {
        assert(raw.len <= schema.max_value_bytes);
        assert(body.ptr == raw.ptr);
        assert(body.len == raw.len);
        schema.validate_output(declared, body) catch @panic("MCP schema round trip failed");
    }
    const unwrapped = schema.arguments(identifier, raw) catch return;
    assert(raw.len <= schema.max_value_bytes);
    check_borrowed(raw, unwrapped);
    // JSON Schema integers may use fractional or exponent notation.
    const id = std.fmt.parseFloat(f64, unwrapped) catch @panic("invalid unwrapped identifier");
    assert(std.math.isFinite(id));
    assert(@trunc(id) == id);
    assert(id >= 1);
    assert(id <= 42);
}

fn check_borrowed(input: []const u8, value: []const u8) void {
    assert(value.len != 0);
    assert(@intFromPtr(value.ptr) >= @intFromPtr(input.ptr));
    assert(@intFromPtr(value.ptr) + value.len <= @intFromPtr(input.ptr) + input.len);
}

/// A valid envelope lets the fuzzer vary the integer across both schema bounds.
fn check_generated_call(id: u8) void {
    var buf: [160]u8 = undefined;
    const prefix = call_prefix ++ "{\"id\":";
    const body = std.fmt.bufPrint(&buf, "{s}{d}{s}", .{ prefix, id, "}}}" }) catch
        @panic("MCP fixture exceeds its fixed buffer");
    var scratch: wire.Scratch = .{};
    const call = wire.parse(body, &scratch) catch @panic("valid MCP call rejected");
    assert(call.method == .tools_call);
    assert(std.mem.eql(u8, call.request_id.?, "\"1\""));
    check_borrowed(body, call.arguments);
    const args = schema.arguments(declared, call.arguments) catch null;
    switch (id) {
        1...42 => assert(args != null),
        else => assert(args == null),
    }
}

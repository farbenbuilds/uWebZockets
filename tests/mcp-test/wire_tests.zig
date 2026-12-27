const std = @import("std");
const api = @import("test_support").public_api;
const wire = api.mcp.wire;
const results = api.mcp.results;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqualStrings;
const expect_error = std.testing.expectError;

const init =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{
    \\  "protocolVersion":"2025-11-25","capabilities":{},
    \\  "clientInfo":{"name":"test","version":"0"}}}
;
const ping =
    \\{"jsonrpc":"2.0","method":"ping","id":
;
const call_prefix =
    \\{"jsonrpc":"2.0","method":"tools/call","id":"r","params":
;

test "MCP wire parses the supported lifecycle and borrows arguments" {
    var scratch: wire.Scratch = .{};
    const hello = try wire.parse(init, &scratch);
    try expect(hello.method == .initialize);
    try expect_equal("2025-11-25", wire.negotiated_version(hello.version).?);
    try expect_equal("2025-06-18", wire.negotiated_version("2025-06-18").?);
    try expect(wire.negotiated_version("2025-03-26") == null);
    const initialized = try wire.parse(
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    , &scratch);
    try expect(initialized.method == .initialized and initialized.id == null);
    try expect((try wire.parse(ping ++ "-1}", &scratch)).method == .ping);
    try expect((try wire.parse(
        \\{"jsonrpc":"2.0","id":0,"method":"tools/list","params":{}}
    , &scratch)).method == .tools_list);
    try expect((try wire.parse(
        \\{"jsonrpc":"2.0","method":"resources/list","id":"request"}
    , &scratch)).method == .unknown);

    const body =
        \\{"params":{"n\u0061me":"plan\u0065t","arguments": {"n": 7},
        \\ "_meta":{"progressToken":"a\nb"}},"id":"\u0031","jsonrpc":"2.0",
        \\ "method":"tools\/call"}
    ;
    const call = try wire.parse(body, &scratch);
    try expect(call.method == .tools_call);
    try expect_equal("planet", call.name);
    try expect_equal("{\"n\": 7}", call.arguments);
    try expect(call.arguments.ptr == body.ptr + std.mem.indexOf(u8, body, "{\"n\"").?);
    try expect_equal("\"a\\nb\"", call.progress_token.?);
    try expect_equal("\"\\u0031\"", call.id.?);
    try expect_equal("\"1\"", call.request_id.?);
    const no_args = try wire.parse(call_prefix ++ "{\"name\":\"planet\"}}", &scratch);
    try expect_equal("{}", no_args.arguments);
    try expect(no_args.progress_token == null);
}

test "MCP wire cancellation matches decoded identifiers without losing their type" {
    var scratch: wire.Scratch = .{};
    const cancelled = try wire.parse(
        \\{"jsonrpc":"2.0","method":"notifications/cancelled",
        \\ "params":{"requestId":"\u0031","reason":"stop"}}
    , &scratch);
    try expect(cancelled.method == .cancelled);
    try expect_equal("\"1\"", cancelled.cancel_id.?);
    const zero = try wire.parse(
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":-0}}
    , &scratch);
    try expect_equal("0", zero.cancel_id.?);
    try expect_equal("1", (try wire.parse(ping ++ "1}", &scratch)).request_id.?);
}

test "MCP wire refuses batches, invalid envelopes and ambiguous identifiers" {
    var scratch: wire.Scratch = .{};
    try expect_error(error.ParseError, wire.parse("{", &scratch));
    try expect_error(error.ParseError, wire.parse(ping ++ "1}{}", &scratch));
    try expect_error(error.BatchNotAllowed, wire.parse("[" ++ init ++ "]", &scratch));
    try expect_error(error.BatchNotAllowed, wire.parse("[]", &scratch));
    const invalid = [_][]const u8{
        "null",
        "{}",
        ping ++ "null}",
        ping ++ "false}",
        ping ++ "1.5}",
        ping ++ "1e2}",
        ping ++ "1,\"\\u0069d\":2}",
        ping ++ "1,\"result\":{}}",
        ping ++ "1,\"extra\":1,\"extra\":2}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"id\":1}",
    };
    for (invalid) |input| {
        try expect_error(error.InvalidRequest, wire.parse(input, &scratch));
        try expect(scratch.id == null);
    }
    const id: [wire.max_id_bytes]u8 = @splat('1');
    var bytes: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try writer.print("{s}{s}}}", .{ ping, &id });
    try expect_equal(&id, (try wire.parse(writer.buffered(), &scratch)).id.?);
    writer.end -= 1;
    try writer.writeAll("1}");
    try expect_error(error.InvalidRequest, wire.parse(writer.buffered(), &scratch));
}

test "MCP wire invalid params keep the original id and reject duplicate decoded fields" {
    var scratch: wire.Scratch = .{};
    const invalid = [_][]const u8{
        "[]",
        "{}",
        "{\"name\":1}",
        "{\"name\":\"\"}",
        "{\"name\":\"a\",\"arguments\":[]}",
        "{\"name\":\"a\",\"n\\u0061me\":\"b\"}",
        "{\"name\":\"a\",\"arguments\":{\"x\":1,\"x\":2}}",
        "{\"name\":\"a\",\"_meta\":{\"progressToken\":null}}",
        "{\"name\":\"a\",\"_meta\":{\"progressToken\":1.1}}",
        "{\"name\":\"a\",\"_meta\":{\"progressToken\":1,\"progressToken\":2}}",
        "{\"name\":\"a\",\"task\":{}}",
    };
    for (invalid) |params| {
        var bytes: [512]u8 = undefined;
        const input = try std.fmt.bufPrint(&bytes, "{s}{s}}}", .{ call_prefix, params });
        try expect_error(error.InvalidParams, wire.parse(input, &scratch));
        try expect_equal("\"r\"", scratch.id.?);
    }
    try expect_error(error.InvalidParams, wire.parse(
        \\{"jsonrpc":"2.0","method":"initialize","id":1,"params":{"protocolVersion":"x"}}
    , &scratch));
    try expect_error(error.InvalidParams, wire.parse(
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{}}
    , &scratch));
    try expect(scratch.id == null);
}

test "MCP wire progress notifications validate tokens and finite numbers" {
    var scratch: wire.Scratch = .{};
    var bytes: [512]u8 = undefined;
    const event = try results.progress(&bytes, "\"p\"", 0.5, 1, "hi\nthere");
    const decoded = try wire.parse(event, &scratch);
    try expect(decoded.method == .progress and decoded.id == null);
    try expect_equal("\"p\"", decoded.progress_token.?);
    try expect_equal("hi\nthere", decoded.message.?);
    try expect(decoded.progress == 0.5 and decoded.total.? == 1);
    const minimal = try wire.parse(try results.progress(&bytes, "3", 1, null, null), &scratch);
    try expect(minimal.total == null and minimal.message == null);
    try expect_error(error.InvalidParams, wire.parse(
        \\{"jsonrpc":"2.0","method":"notifications/progress",
        \\ "params":{"progressToken":1,"progress":1e400}}
    , &scratch));
    try expect_error(error.InvalidResult, results.progress(&bytes, "null", 1, null, null));
    const nan = std.math.nan(f64);
    try expect_error(error.InvalidResult, results.progress(&bytes, "1", nan, null, null));
    try expect_error(error.InvalidResult, results.progress(&bytes, "1", 1, nan, null));
}

test "MCP wire progress writer and parser agree at the numeric and message bounds" {
    var scratch: wire.Scratch = .{};
    var bytes: [2048]u8 = undefined;
    const large = std.math.floatMax(f64);
    const small = std.math.floatMin(f64);
    const event = try results.progress(&bytes, "\"ok\"", small, large, null);
    const msg = try wire.parse(event, &scratch);
    try expect(msg.progress == small and msg.total.? == large);
    const text: [1025]u8 = @splat('a');
    const full = try results.progress(&bytes, "1", 1, null, text[0..1024]);
    try expect_equal(text[0..1024], (try wire.parse(full, &scratch)).message.?);
    try expect_error(error.InvalidResult, results.progress(&bytes, "1", 1, null, &text));
}

test "MCP wire encodes tools-only initialization and bounded JSON-RPC replies" {
    var bytes: [512]u8 = undefined;
    try expect_equal(
        "{\"jsonrpc\":\"2.0\",\"result\":{\"protocolVersion\":\"2025-06-18\"," ++
            "\"capabilities\":{\"tools\":{\"listChanged\":true}},\"serverInfo\":{\"name\":\"a\\\"b\"," ++
            "\"version\":\"1\"}},\"id\":2}",
        try results.initialize(&bytes, "2", "2025-06-18", "a\"b", "1", true),
    );
    const response = try results.ping(&bytes, "\"\\u0061\"");
    try expect_equal("{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":\"\\u0061\"}", response);
    try expect_error(error.WriteFailed, results.ping(bytes[0 .. response.len - 1], "\"\\u0061\""));
    try expect_equal(
        "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32700,\"message\":\"Parse error\"},\"id\":null}",
        try results.failure(&bytes, null, -32700, "Parse error"),
    );
    try expect_error(error.InvalidResult, results.ping(&bytes, "0,\"extra\":1"));
}

test "MCP wire call results map structured JSON, text, empty and safe errors" {
    var bytes: [1024]u8 = undefined;
    const prefix = "{\"jsonrpc\":\"2.0\",\"result\":";
    const suffix = ",\"id\":1}";
    try expect_equal(prefix ++ "{\"content\":[]}" ++ suffix, try results.call(&bytes, "1", .empty));
    try expect_equal(
        prefix ++ "{\"content\":[{\"type\":\"text\",\"text\":\"a\\nb\"}]," ++
            "\"structuredContent\":{\"text\":\"a\\nb\"}}" ++ suffix,
        try results.call(&bytes, "1", .{ .text = "a\nb" }),
    );
    try expect_equal(
        prefix ++ "{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"x\\\":1}\"}]," ++
            "\"structuredContent\":{\"x\":1}}" ++ suffix,
        try results.call(&bytes, "1", .{ .json = "{\"x\":1}" }),
    );
    const scalar = try results.call(&bytes, "1", .{ .json = " [true] " });
    try expect(std.mem.indexOf(u8, scalar, "\"structuredContent\":{\"value\":[true]}") != null);
    const defined = try results.call(&bytes, "1", .{ .defined_error = "Bad \"value\"" });
    try expect(try std.json.Scanner.validate(std.testing.allocator, defined));
    try expect(std.mem.indexOf(u8, defined, "\"isError\":true") != null);
    try expect(std.mem.indexOf(u8, defined, "\"structuredContent\"") != null);
    const unknown = try results.call(&bytes, "1", .internal_error);
    try expect(std.mem.indexOf(u8, unknown, "Internal error") != null);
    try expect_error(error.InvalidResult, results.call(&bytes, "1", .{ .json = "1,2" }));
    try expect_error(error.InvalidResult, results.call(&bytes, "1", .{ .text = "\xff" }));
    try expect_error(error.WriteFailed, results.call(bytes[0..20], "1", .{ .text = "hidden" }));
}

test "MCP wire embeds binary through base64 with validated MIME types" {
    var bytes: [1024]u8 = undefined;
    const mime_types = [_][]const u8{ "image/png", "audio/wav", "application/octet-stream" };
    const kinds = [_][]const u8{
        "\"type\":\"image\"",
        "\"type\":\"audio\"",
        "\"type\":\"resource\"",
    };
    for (mime_types, kinds) |mime_type, kind| {
        const reply = try results.call(&bytes, "7", .{
            .binary = .{ .mime_type = mime_type, .data = "\x00\xff" },
        });
        try expect(try std.json.Scanner.validate(std.testing.allocator, reply));
        try expect(std.mem.indexOf(u8, reply, kind) != null);
        try expect(std.mem.indexOf(u8, reply, mime_type) != null);
        try expect(std.mem.indexOf(u8, reply, "AP8=") != null);
        try expect(std.mem.indexOf(u8, reply, "structuredContent") == null);
    }
    for ([_][]const u8{ "image/png\r\n", "/pdf", "x/", "x/a/b", "x/*", "a" }) |mime| {
        try expect_error(error.InvalidResult, results.call(&bytes, "1", .{
            .binary = .{ .mime_type = mime, .data = "a" },
        }));
    }
    const binary: results.Value = .{
        .binary = .{ .mime_type = "application/pdf", .data = "\x00\xff" },
    };
    const full = try results.call(&bytes, "1", binary);
    try expect(std.mem.indexOf(u8, full, "\"blob\":\"AP8=\"") != null);
    try expect(std.mem.indexOf(u8, full, "\"uri\":\"urn:") != null);
    _ = try results.call(bytes[0..full.len], "1", binary);
    try expect_error(error.WriteFailed, results.call(bytes[0 .. full.len - 1], "1", binary));
}

test "MCP wire keeps multiline structured results on one SSE data line" {
    var bytes: [1024]u8 = undefined;
    const value = "{\r\n\"result\": [\n\"\\r\\n\", true\n]\r\n}";
    const reply = try results.call(&bytes, "1", .{ .json = value });
    try expect(try std.json.Scanner.validate(std.testing.allocator, reply));
    try expect(std.mem.indexOfAny(u8, reply, "\r\n") == null);
    try expect(std.mem.indexOf(u8, reply, "[\"\\r\\n\", true]") != null);
    try expect_error(error.InvalidResult, results.failure(&bytes, "1 \n", -1, "public"));
    try expect_error(error.InvalidResult, results.failure(&bytes, null, -1, "\xff"));
    try expect_error(error.InvalidResult, results.initialize(&bytes, "1", "fake", "a", "b", false));
}

test "MCP wire rejects oversized unescaped keys and fields without exhausting scratch" {
    var scratch: wire.Scratch = .{};
    var bytes: [2048]u8 = undefined;
    const field: [256]u8 = @splat('n');
    const key = try std.fmt.bufPrint(&bytes, "{s}{{\"name\":\"a\",\"{s}\":0}}}}", .{
        call_prefix, &field,
    });
    try expect_error(error.InvalidParams, wire.parse(key, &scratch));
    const value = try std.fmt.bufPrint(&bytes, "{s}{{\"name\":\"{s}\"}}}}", .{
        call_prefix, &field,
    });
    try expect_error(error.InvalidParams, wire.parse(value, &scratch));
    var writer = std.Io.Writer.fixed(&bytes);
    try writer.writeAll(call_prefix ++ "{\"name\":\"a\"");
    for (0..32) |index| try writer.print(",\"field{d}\":0", .{index});
    try writer.writeAll("}}");
    try expect_error(error.InvalidParams, wire.parse(writer.buffered(), &scratch));
    try expect((try wire.parse(init, &scratch)).method == .initialize);
}

test "MCP wire pins the RPC procedure and discards all application error details" {
    var bytes: [512]u8 = undefined;
    const arguments = "{\"method\":\"other\"}";
    const request = try wire.rpc_request(&bytes, "lookup", arguments);
    try expect_equal(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"lookup\",\"params\":" ++ arguments ++ "}",
        request,
    );
    try expect_error(error.InvalidParams, wire.rpc_request(&bytes, "lookup", "{},\"id\":4"));
    var oversized: [wire.max_document_bytes + 1]u8 = @splat(' ');
    @memcpy(oversized[0..2], "{}");
    try expect_error(error.InvalidParams, wire.rpc_request(&bytes, "lookup", &oversized));
    try expect_equal("{\"x\":1}", try wire.rpc_response(
        \\{"jsonrpc":"2.0","result":{"x":1},"id":1}
    ));
    try expect_error(error.ApplicationError, wire.rpc_response(
        \\{"jsonrpc":"2.0","id":1,"error":{"code":42,"message":"secret","data":"private"}}
    ));
    try expect_error(error.InvalidParams, wire.rpc_response(
        \\{"jsonrpc":"2.0","error":{"code":-32602,"message":"hidden"},"id":1}
    ));
    const invalid = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"result\":4,\"id\":2}",
        "{\"jsonrpc\":\"2.0\",\"result\":1,\"result\":2,\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"result\":1,\"error\":{},\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"secret\"},\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"result\":1,\"id\":1}x",
    };
    for (invalid) |response| try expect_error(error.InternalError, wire.rpc_response(response));
}

fn public_result(call: *api.json_rpc.Call) api.json_rpc.HandlerError!void {
    try call.result(42);
}

test "MCP wire strict envelope does not change ordinary JSON-RPC dispatch" {
    var service = api.json_rpc.Service{};
    try service.register("answer", public_result);
    var bytes: [512]u8 = undefined;
    const request = try wire.rpc_request(&bytes, "answer", "{}");
    const reply = (try service.dispatch(request, service.response_buffer())).?;
    try expect_equal("42", try wire.rpc_response(reply));
    const extended =
        \\{"jsonrpc":"2.0","method":"answer","id":1,"extension":true}
    ;
    const ordinary = (try service.dispatch(extended, service.response_buffer())).?;
    try expect_equal("42", try wire.rpc_response(ordinary));
    var scratch: wire.Scratch = .{};
    try expect_error(error.InvalidRequest, wire.parse(extended, &scratch));
}

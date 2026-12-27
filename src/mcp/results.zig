//! Bounded MCP tool results and JSON-RPC envelopes.
const std = @import("std");
const wire = @import("wire.zig");
const rpc = @import("../rpc/json_rpc.zig");
const Writer = std.Io.Writer;
const result_prefix = "{\"jsonrpc\":\"2.0\",\"result\":";

pub const WriteError = error{ InvalidResult, WriteFailed };

/// Raw bytes, encoded as base64 only when writing content.
pub const Binary = struct {
    mime_type: []const u8,
    data: []const u8,
};

/// Only explicitly public application messages belong in defined_error.
pub const Value = union(enum) {
    empty,
    text: []const u8,
    json: []const u8,
    binary: Binary,
    defined_error: []const u8,
    internal_error,
};

pub fn initialize(
    output: []u8,
    id: []const u8,
    version: []const u8,
    server_name: []const u8,
    server_version: []const u8,
    list_changed: bool,
) WriteError![]const u8 {
    if (wire.negotiated_version(version) == null) return error.InvalidResult;
    var writer = Writer.fixed(output);
    try writer.writeAll(result_prefix ++ "{\"protocolVersion\":");
    try write_string(&writer, version);
    try writer.writeAll(",\"capabilities\":{\"tools\":{\"listChanged\":");
    try writer.writeAll(if (list_changed) "true" else "false");
    try writer.writeAll("}},\"serverInfo\":{\"name\":");
    try write_string(&writer, server_name);
    try writer.writeAll(",\"version\":");
    try write_string(&writer, server_version);
    try writer.writeAll("}}");
    return finish(&writer, id);
}

pub fn ping(output: []u8, id: []const u8) WriteError![]const u8 {
    var writer = Writer.fixed(output);
    try writer.writeAll(result_prefix ++ "{}");
    return finish(&writer, id);
}

pub fn failure(
    output: []u8,
    id: ?[]const u8,
    code: i32,
    message: []const u8,
) WriteError![]const u8 {
    if (id) |raw| if (!wire.valid_id(raw)) return error.InvalidResult;
    if (!std.unicode.utf8ValidateSlice(message)) return error.InvalidResult;
    var writer = Writer.fixed(output);
    try rpc.write_error(&writer, code, message, id);
    return writer.buffered();
}

pub fn progress(
    output: []u8,
    token: []const u8,
    amount: f64,
    total: ?f64,
    message: ?[]const u8,
) WriteError![]const u8 {
    if (!wire.valid_id(token)) return error.InvalidResult;
    if (!std.math.isFinite(amount)) return error.InvalidResult;
    var writer = Writer.fixed(output);
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"," ++
        "\"params\":{\"progressToken\":");
    try writer.writeAll(token);
    try writer.print(",\"progress\":{d}", .{amount});
    if (total) |value| {
        if (!std.math.isFinite(value)) return error.InvalidResult;
        try writer.print(",\"total\":{d}", .{value});
    }
    if (message) |text| {
        if (text.len > wire.max_message_bytes) return error.InvalidResult;
        try writer.writeAll(",\"message\":");
        try write_string(&writer, text);
    }
    try writer.writeAll("}}");
    return writer.buffered();
}

pub fn call(output: []u8, id: []const u8, value: Value) WriteError![]const u8 {
    var writer = Writer.fixed(output);
    try writer.writeAll(result_prefix ++ "{\"content\":[");
    switch (value) {
        .empty => try writer.writeByte(']'),
        .text => |text| try text_result(&writer, text, false),
        .defined_error => |text| try text_result(&writer, text, true),
        .internal_error => try text_result(&writer, "Internal error", true),
        .json => |raw| try json_result(&writer, raw),
        .binary => |binary| try binary_result(&writer, binary),
    }
    try writer.writeByte('}');
    return finish(&writer, id);
}

/// An advertised outputSchema applies to every structuredContent object.
/// Keep the bounded error object as JSON text outside the success contract.
pub fn schema_error(output: []u8, id: []const u8, message: []const u8) WriteError![]const u8 {
    var scratch: [256]u8 = undefined;
    var body = Writer.fixed(&scratch);
    try body.writeAll("{\"error\":");
    try write_string(&body, message);
    try body.writeByte('}');
    var writer = Writer.fixed(output);
    try writer.writeAll(result_prefix ++ "{\"content\":[{\"type\":\"text\",\"text\":");
    try write_string(&writer, body.buffered());
    try writer.writeAll("}],\"isError\":true}");
    return finish(&writer, id);
}

fn finish(writer: *Writer, id: []const u8) WriteError![]const u8 {
    if (!wire.valid_id(id)) return error.InvalidResult;
    try writer.writeAll(",\"id\":");
    try writer.writeAll(id);
    try writer.writeByte('}');
    return writer.buffered();
}

fn write_string(writer: *Writer, text: []const u8) WriteError!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidResult;
    try std.json.Stringify.encodeJsonString(text, .{}, writer);
}

fn text_content(writer: *Writer, text: []const u8) WriteError!void {
    try writer.writeAll("{\"type\":\"text\",\"text\":");
    try write_string(writer, text);
    try writer.writeAll("}],\"structuredContent\":");
}

fn text_result(writer: *Writer, text: []const u8, failed: bool) WriteError!void {
    try text_content(writer, text);
    try writer.writeAll(if (failed) "{\"error\":" else "{\"text\":");
    try write_string(writer, text);
    try writer.writeByte('}');
    if (failed) try writer.writeAll(",\"isError\":true");
}

fn json_result(writer: *Writer, raw: []const u8) WriteError!void {
    if (!wire.valid_json(raw)) return error.InvalidResult;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    try text_content(writer, value);
    // Both MCP revisions require structuredContent to be an object.
    if (value[0] != '{') try writer.writeAll("{\"value\":");
    // Valid JSON has no literal CR/LF inside strings. Keep SSE data on one line.
    var lines = std.mem.tokenizeAny(u8, value, "\r\n");
    while (lines.next()) |line| try writer.writeAll(line);
    if (value[0] != '{') try writer.writeByte('}');
}

fn binary_result(writer: *Writer, binary: Binary) WriteError!void {
    const mime = binary.mime_type;
    const slash = std.mem.indexOfScalar(u8, mime, '/') orelse return error.InvalidResult;
    const kind = mime[0..slash];
    if (!media_name(kind) or !media_name(mime[slash + 1 ..])) return error.InvalidResult;
    const image = std.ascii.eqlIgnoreCase(kind, "image");
    const audio = std.ascii.eqlIgnoreCase(kind, "audio");
    if (image or audio) {
        try writer.writeAll(if (image) "{\"type\":\"image\"" else "{\"type\":\"audio\"");
        try writer.writeAll(",\"mimeType\":");
        try write_string(writer, mime);
        try writer.writeAll(",\"data\":\"");
    } else {
        // Opaque, local identifier. Embedded content must never trigger a fetch.
        try writer.writeAll("{\"type\":\"resource\",\"resource\":{" ++
            "\"uri\":\"urn:mcp:tool-result\",\"mimeType\":");
        try write_string(writer, mime);
        try writer.writeAll(",\"blob\":\"");
    }
    try std.base64.standard.Encoder.encodeWriter(writer, binary.data);
    try writer.writeAll(if (image or audio) "\"}]" else "\"}}]");
}

// RFC 6838 section 4.2 restricted-name. Parameters are outside this wire type.
fn media_name(name: []const u8) bool {
    if (name.len == 0 or name.len > 127) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name[1..]) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "!#$&-^_.+", byte) == null) return false;
    }
    return true;
}

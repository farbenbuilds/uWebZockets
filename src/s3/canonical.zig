//! Canonical bytes for S3, including its exception to path normalization.

const std = @import("std");
const client = @import("../client/types.zig");
const request = @import("../client/request.zig");
const subtle = @import("../crypto/subtle.zig");

pub const max_target = client.max_request_head_bytes;
pub const max_fields = client.max_request_head_bytes;
pub const max_query = 16;
pub const max_extra_headers = 8;
pub const max_headers = max_extra_headers + 4;
pub const max_names = max_headers * (max_name + 1);
const max_name = 128;
const max_presigned_query = max_query + 6;

/// Failures while preparing the exact HTTP target and header fields.
pub const Error = error{
    InvalidPath,
    InvalidQuery,
    InvalidHeader,
    BufferTooSmall,
};

/// Raw query bytes. Empty values include an equals sign on the wire.
pub const Query = struct {
    name: []const u8,
    value: []const u8,
};

/// The target is already escaped and sorted. The Host field participates only in the hash.
pub const Request = struct {
    target: []const u8,
    headers: []const client.Header,
    signed_headers: []const u8,
    payload_hash: []const u8,
    method: client.Method,
};

/// Authentication parameters belong to the signer alone.
pub fn validate_query(query: []const Query) Error!void {
    if (query.len > max_query) return error.BufferTooSmall;
    for (query) |field| {
        if (field.name.len == 0) return error.InvalidQuery;
        if (field.name.len > max_target or field.value.len > max_target) return error.BufferTooSmall;
        if (std.ascii.startsWithIgnoreCase(field.name, "x-amz-")) return error.InvalidQuery;
        if (std.ascii.eqlIgnoreCase(field.name, "AWSAccessKeyId")) return error.InvalidQuery;
        if (std.ascii.eqlIgnoreCase(field.name, "Signature")) return error.InvalidQuery;
    }
}

/// Preserve repeated slashes and dot segments. A literal percent is always escaped.
pub fn encode_path(output: []u8, path: []const u8) Error![]const u8 {
    if (path.len == 0 or path[0] != '/') return error.InvalidPath;
    var writer = std.Io.Writer.fixed(output[0..@min(output.len, max_target)]);
    return encode(&writer, path, true);
}

fn encode(writer: *std.Io.Writer, raw: []const u8, keep_slash: bool) Error![]const u8 {
    const hex = "0123456789ABCDEF";
    if (raw.len > writer.unusedCapacitySlice().len) return error.BufferTooSmall;
    const start = writer.end;
    for (raw) |byte| {
        const literal = switch (byte) {
            '0'...'9', 'A'...'Z', 'a'...'z', '-', '_', '.', '~' => true,
            '/' => keep_slash,
            else => false,
        };
        if (literal) {
            writer.writeByte(byte) catch return error.BufferTooSmall;
            continue;
        }
        writer.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 15] }) catch return error.BufferTooSmall;
    }
    return writer.buffered()[start..];
}

fn before_query(_: void, a: Query, b: Query) bool {
    return switch (std.mem.order(u8, a.name, b.name)) {
        .lt => true,
        .eq => std.mem.lessThan(u8, a.value, b.value),
        .gt => false,
    };
}

/// Sort after escaping. Sorting caller-owned raw fields first changes the signature.
pub fn target(output: *[max_target]u8, path: []const u8, query: []const Query) Error![]const u8 {
    if (query.len > max_presigned_query) return error.BufferTooSmall;
    const uri = try encode_path(output, path);
    if (query.len == 0) return uri;

    var scratch: [max_target]u8 = undefined;
    var encoded = std.Io.Writer.fixed(&scratch);
    defer std.crypto.secureZero(u8, encoded.buffered());
    var entries: [max_presigned_query]Query = undefined;
    const fields = entries[0..query.len];
    for (fields, query) |*field, raw| {
        field.name = try encode(&encoded, raw.name, false);
        field.value = try encode(&encoded, raw.value, false);
    }
    std.sort.insertion(Query, fields, {}, before_query);

    var writer = std.Io.Writer.fixed(output);
    writer.advance(uri.len);
    for (fields, 0..) |field, i| {
        writer.writeByte(if (i == 0) '?' else '&') catch return error.BufferTooSmall;
        writer.print("{s}={s}", .{ field.name, field.value }) catch return error.BufferTooSmall;
    }
    return writer.buffered();
}

fn reserved(name: []const u8) bool {
    if (request.is_reserved_header(name)) return true;
    const owned = [_][]const u8{
        "authorization",       "x-amz-date",       "x-amz-content-sha256", "x-amz-security-token",
        "connection",          "te",               "trailer",              "upgrade",
        "proxy-authorization", "proxy-connection", "keep-alive",           "traceparent",
        "tracestate",
    };
    for (owned) |field| {
        if (std.ascii.eqlIgnoreCase(name, field)) return true;
    }
    return false;
}

/// Sign and send the same normalized value, including the trimming of leading and trailing OWS.
pub fn extra_header(writer: *std.Io.Writer, raw: client.Header) Error!client.Header {
    if (raw.name.len > max_name or raw.value.len > max_fields) return error.BufferTooSmall;
    if (!request.valid_header_name(raw.name) or reserved(raw.name)) return error.InvalidHeader;
    const output = writer.writableSlice(raw.name.len) catch return error.BufferTooSmall;
    const name = std.ascii.lowerString(output, raw.name);
    const start = writer.end;
    var space = false;
    for (raw.value) |byte| {
        if (byte == ' ' or byte == '\t') {
            space = writer.end != start;
            continue;
        }
        if (byte < 0x21 or byte > 0x7e) return error.InvalidHeader;
        if (space) writer.writeByte(' ') catch return error.BufferTooSmall;
        space = false;
        writer.writeByte(byte) catch return error.BufferTooSmall;
    }
    return .{ .name = name, .value = writer.buffered()[start..] };
}

fn before_header(_: void, a: client.Header, b: client.Header) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Multiple values under one name are ambiguous once intermediaries combine them.
pub fn names(output: *[max_names]u8, headers: []client.Header) Error![]const u8 {
    std.sort.insertion(client.Header, headers, {}, before_header);
    var writer = std.Io.Writer.fixed(output);
    for (headers, 0..) |header, i| {
        if (i > 0) {
            if (std.mem.eql(u8, headers[i - 1].name, header.name)) return error.InvalidHeader;
            writer.writeByte(';') catch return error.BufferTooSmall;
        }
        writer.writeAll(header.name) catch return error.BufferTooSmall;
    }
    return writer.buffered();
}

/// The spare bytes cover the method, host, signer-owned names, delimiters and payload hash.
pub fn digest(input: Request) Error![subtle.sha256_length]u8 {
    var bytes: [max_target + max_fields + max_names + 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    defer std.crypto.secureZero(u8, writer.buffered());
    const end = std.mem.indexOfScalar(u8, input.target, '?') orelse input.target.len;
    const query = if (end == input.target.len) "" else input.target[end + 1 ..];
    writer.print("{s}\n{s}\n{s}\n", .{
        request.method_name(input.method), input.target[0..end], query,
    }) catch return error.BufferTooSmall;
    for (input.headers) |header| {
        writer.print("{s}:{s}\n", .{ header.name, header.value }) catch return error.BufferTooSmall;
    }
    writer.print("\n{s}\n{s}", .{ input.signed_headers, input.payload_hash }) catch return error.BufferTooSmall;
    return subtle.digest_sha256(writer.buffered());
}

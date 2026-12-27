//! Bounded format conformance for S3 request targets, HTTP responses and XML.
const std = @import("std");
const assert = std.debug.assert;
const canonical = @import("../s3/canonical.zig");
const xml = @import("../s3/xml.zig");
pub const http_response = @import("s3_response.zig");

pub const canonical_seeds = [_][]const u8{
    "/bucket/a b//c+%?uploads&x=1&x=/",
    "/a/../b?z=0&.=2&%=4&z=3",
    "/\xff\x00?#=+",
};

pub const xml_seeds = [_][]const u8{
    "<Error><Code>SlowDown</Code><RequestId>R&amp;1</RequestId></Error>",
    "<ListBucketResult><Contents><Key>a</Key><Size>1</Size></Contents><IsTruncated>false</IsTruncated></ListBucketResult>",
    "<InitiateMultipartUploadResult><UploadId>u</UploadId></InitiateMultipartUploadResult>",
    "<CopyObjectResult><ETag>&quot;copy&quot;</ETag></CopyObjectResult>",
    "<CompleteMultipartUploadResult><ETag>done</ETag></CompleteMultipartUploadResult>",
    "<Error><Code>missing end",
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;v=t\r\nab\r\n0\r\nX-T: t\r\n\r\n",
    "HTTP/1.1 503 Busy\r\nRetry-After: Thu, 01 Jan 1970 00:00:07 GMT\r\n\r\n<Error><Code>SlowDown</Code></Error>",
    "HTTP/1.1 429 Busy\r\nRetry-After: 9999999999999999999999\r\n\r\n",
    "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nabc",
};

/// Split synthetic raw components before escaping, preserving duplicate names.
pub fn check_target(input: []const u8) void {
    if (input.len > canonical.max_target + 1) return;
    const end = std.mem.findScalar(u8, input, '?') orelse input.len;
    var absolute: [canonical.max_target + 2]u8 = undefined;
    absolute[0] = '/';
    @memcpy(absolute[1..][0..end], input[0..end]);
    const start: usize = @intFromBool(end != 0 and input[0] == '/');
    const path = absolute[start .. end + 1];
    var fields: [canonical.max_query]canonical.Query = undefined;
    var count: usize = 0;
    var needed = encoded_size(path, true);
    if (end < input.len) {
        var pairs = std.mem.splitScalar(u8, input[end + 1 ..], '&');
        while (pairs.next()) |pair| {
            if (count == fields.len) return;
            const equals = std.mem.findScalar(u8, pair, '=') orelse pair.len;
            const name = pair[0..equals];
            const value = pair[@min(equals + 1, pair.len)..];
            fields[count] = .{ .name = name, .value = value };
            needed += 2 + encoded_size(name, false) + encoded_size(value, false);
            count += 1;
        }
    }
    const query = fields[0..count];
    canonical.validate_query(query) catch return;
    var wire: [canonical.max_target]u8 = undefined;
    const target = canonical.target(&wire, path, query) catch |err| {
        assert(err == error.BufferTooSmall);
        assert(needed > wire.len);
        return;
    };
    assert(target.len == needed);
    const split = std.mem.findScalar(u8, target, '?') orelse target.len;
    assert(matches(path, target[0..split], true));
    if (split == target.len) return assert(count == 0);
    check_pairs(query, target[split + 1 ..]);
}

fn literal(c: u8, path: bool) bool {
    if (path and c == '/') return true;
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null;
}

fn encoded_size(bytes: []const u8, path: bool) usize {
    var size = bytes.len;
    for (bytes) |c| {
        if (!literal(c, path)) size += 2;
    }
    return size;
}

fn matches(raw: []const u8, escaped: []const u8, path: bool) bool {
    var tail = escaped;
    for (raw) |c| {
        if (tail.len == 0) return false;
        if (literal(c, path)) {
            if (tail[0] != c) return false;
            tail = tail[1..];
            continue;
        }
        if (tail.len < 3 or tail[0] != '%') return false;
        if (std.ascii.isLower(tail[1]) or std.ascii.isLower(tail[2])) return false;
        const hi = std.fmt.charToDigit(tail[1], 16) catch return false;
        const lo = std.fmt.charToDigit(tail[2], 16) catch return false;
        if (hi * 16 + lo != c) return false;
        tail = tail[3..];
    }
    return tail.len == 0;
}

/// Every encoded pair must consume exactly one raw pair in sorted wire order.
fn check_pairs(fields: []canonical.Query, encoded: []const u8) void {
    var remaining = fields;
    var previous: canonical.Query = .{ .name = "", .value = "" };
    var pairs = std.mem.splitScalar(u8, encoded, '&');
    while (pairs.next()) |pair| {
        const name, const value = std.mem.cutScalar(u8, pair, '=') orelse @panic("missing query separator");
        const order = std.mem.order(u8, previous.name, name);
        assert(order != .gt);
        if (order == .eq) assert(!std.mem.lessThan(u8, value, previous.value));
        previous = .{ .name = name, .value = value };
        for (remaining) |*field| {
            if (!matches(field.name, name, false) or !matches(field.value, value, false)) continue;
            field.* = remaining[remaining.len - 1];
            remaining = remaining[0 .. remaining.len - 1];
            break;
        } else @panic("unknown encoded query pair");
    }
    assert(remaining.len == 0);
}

pub fn check_xml(input: []const u8) void {
    if (input.len > 64 * 1024 + 1) return;
    http_response.check(input);
    var text: [4096]u8 = undefined;
    check_error(input, &text);
    check_list(input, &text);
    // The same candidate can match at most one of the three response schemas.
    if (xml.parse_create(input, &text) catch null) |id| check_text(&text, id, xml.max_upload_id_bytes);
    if (xml.parse_copy(input, &text) catch null) |tag| check_text(&text, tag, xml.max_etag_bytes);
    if (xml.parse_complete(input, &text) catch null) |tag| check_text(&text, tag, xml.max_etag_bytes);
    if (input.len != 0) round_trip(input[0..@min(input.len, 128)]);
}

fn check_error(input: []const u8, text: []u8) void {
    const response = xml.parse_error(input, text) catch return;
    assert(response.code.len != 0);
    check_text(text, response.code, 128);
    check_text(text, response.request_id, 128);
    check_text(text, response.region, 128);
}

fn check_list(input: []const u8, text: []u8) void {
    var entries: [8]xml.Entry = undefined;
    const page = xml.parse_list(input, text, &entries, entries.len) catch return;
    assert(page.entries.len <= entries.len);
    assert(page.entries.ptr == &entries);
    assert(page.is_truncated == (page.next_continuation_token != null));
    if (page.next_continuation_token) |token| check_text(text, token, xml.max_token_bytes);
    check_text(text, page.prefix, xml.max_key_bytes);
    for (page.entries) |entry| {
        assert(entry.key.len > 0);
        check_text(text, entry.key, xml.max_key_bytes);
        check_text(text, entry.etag, xml.max_etag_bytes);
    }
}

fn check_text(storage: []const u8, value: []const u8, limit: usize) void {
    if (value.len == 0) return;
    assert(value.len <= limit);
    assert(@intFromPtr(value.ptr) >= @intFromPtr(storage.ptr));
    assert(@intFromPtr(value.ptr) + value.len <= @intFromPtr(storage.ptr) + storage.len);
    assert(std.unicode.utf8ValidateSlice(value));
}

/// Printable ETags keep generated inputs inside the supported XML grammar.
/// Reuse the writer's escaped text in valid error and list response envelopes.
fn round_trip(input: []const u8) void {
    var printable: [128]u8 = undefined;
    const value = printable[0..input.len];
    for (input, value) |c, *byte| byte.* = if (std.ascii.isPrint(c)) c else '&';
    const parts = [_]xml.Part{.{ .number = 1, .etag = value }};
    var output: [1024]u8 = undefined;
    const body = xml.write_complete(&output, &parts) catch @panic("bounded multipart output");
    const prefix = "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>";
    const suffix = "</ETag></Part></CompleteMultipartUpload>";
    const tail = std.mem.cutPrefix(u8, body, prefix) orelse @panic("missing multipart prefix");
    const encoded = std.mem.cutSuffix(u8, tail, suffix) orelse @panic("missing multipart suffix");
    var wire: [1024]u8 = undefined;
    var text: [128]u8 = undefined;
    const message = std.fmt.bufPrint(&wire, "<Error><Code>{s}</Code></Error>", .{encoded}) catch
        @panic("bounded error envelope");
    const response = xml.parse_error(message, &text) catch @panic("error field round trip");
    assert(std.mem.eql(u8, response.code, value));
    const listing = std.fmt.bufPrint(&wire, "<ListBucketResult><Contents><Key>{s}</Key><Size>1</Size></Contents>" ++
        "<IsTruncated>false</IsTruncated></ListBucketResult>", .{encoded}) catch @panic("bounded list envelope");
    var entry: [1]xml.Entry = undefined;
    const page = xml.parse_list(listing, &text, &entry, 1) catch @panic("list key round trip");
    assert(page.entries.len == 1);
    assert(std.mem.eql(u8, page.entries[0].key, value));
}

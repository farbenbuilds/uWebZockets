//! A non-recursive reader for the UTF-8 subset emitted by S3.
//! Only the operation-specific caller can enter a container.

const std = @import("std");
const whitespace = " \t\r\n";
const max_document_bytes = 64 * 1024;
const s3_namespace = "http://s3.amazonaws.com/doc/2006-03-01/";

/// Peer document failures and caller storage exhaustion are distinct.
pub const Error = error{ InvalidXml, XmlTooLarge, BufferTooSmall, EmbeddedError };

/// S3 wire names double as keys for duplicate detection.
pub const Tag = enum {
    Error,
    Code,
    RequestId,
    Region,
    Message,
    HostId,
    Bucket,
    BucketName,
    Key,
    Resource,
    Endpoint,
    ServerTime,
    RequestTime,
    MaxAllowedSkewMilliseconds,
    Expires,
    ArgumentName,
    ArgumentValue,
    AWSAccessKeyId,
    StringToSign,
    SignatureProvided,
    StringToSignBytes,
    CanonicalRequest,
    CanonicalRequestBytes,
    ExpectedDigest,
    CalculatedDigest,
    ActualObjectSize,
    RangeRequested,
    ProposedSize,
    MinSizeAllowed,
    MaxSizeAllowed,
    UploadId,
    PartNumber,
    ETag,
    ListBucketResult,
    IsTruncated,
    Contents,
    ChecksumAlgorithm,
    ChecksumType,
    LastModified,
    Owner,
    DisplayName,
    ID,
    RestoreStatus,
    IsRestoreInProgress,
    RestoreExpiryDate,
    Size,
    StorageClass,
    Name,
    Prefix,
    Delimiter,
    MaxKeys,
    EncodingType,
    KeyCount,
    ContinuationToken,
    NextContinuationToken,
    StartAfter,
    InitiateMultipartUploadResult,
    CopyObjectResult,
    CompleteMultipartUploadResult,
    Location,
    ChecksumCRC32,
    ChecksumCRC32C,
    ChecksumCRC64NVME,
    ChecksumSHA1,
    ChecksumSHA256,
    ChecksumSHA512,
    ChecksumMD5,
    ChecksumXXHASH64,
    ChecksumXXHASH3,
    ChecksumXXHASH128,
};

/// One schema level. The parent owns the set of already consumed fields.
pub const Element = struct {
    seen: std.enums.EnumSet(Tag) = .{},
    tag: Tag,
    empty: bool,
};

/// Each field consumes input. Only selected fields use the caller's output.
pub const Reader = struct {
    input: []const u8,
    output: []u8,
    used: usize = 0,
};

/// Validate the envelope before exposing the first field.
pub fn begin(reader: *Reader, expected: Tag) Error!Element {
    if (reader.input.len > max_document_bytes) return error.XmlTooLarge;
    if (!valid_text(reader.input)) return error.InvalidXml;
    reader.input = std.mem.cutPrefix(u8, reader.input, "\u{feff}") orelse reader.input;
    reader.input = std.mem.trimStart(u8, reader.input, whitespace);
    if (std.mem.startsWith(u8, reader.input, "<?xml")) try declaration(reader);
    const root = try open(reader, true);
    if (root.tag == expected) return root;
    if (root.tag == .Error) return error.EmbeddedError;
    return error.InvalidXml;
}

// XML 1.0, section 2.2. Numeric references must obey the same limits.
fn valid_character(value: u21) bool {
    return switch (value) {
        9, 10, 13, 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => true,
        else => false,
    };
}

fn valid_text(value: []const u8) bool {
    const view = std.unicode.Utf8View.init(value) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |codepoint| {
        if (!valid_character(codepoint)) return false;
    }
    return true;
}

fn declaration(reader: *Reader) Error!void {
    const attrs, const tail = std.mem.cut(u8, reader.input[5..], "?>") orelse
        return error.InvalidXml;
    var remaining = attrs;
    const version = try attribute(&remaining, "version") orelse return error.InvalidXml;
    if (!std.mem.eql(u8, version, "1.0")) return error.InvalidXml;
    if (try attribute(&remaining, "encoding")) |encoding| {
        if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8")) return error.InvalidXml;
    }
    if (try attribute(&remaining, "standalone")) |standalone| {
        const yes = std.mem.eql(u8, standalone, "yes");
        if (!yes and !std.mem.eql(u8, standalone, "no")) return error.InvalidXml;
    }
    if (std.mem.trimStart(u8, remaining, whitespace).len != 0) return error.InvalidXml;
    reader.input = std.mem.trimStart(u8, tail, whitespace);
}

fn attribute(input: *[]const u8, name: []const u8) Error!?[]const u8 {
    const key = std.mem.trimStart(u8, input.*, whitespace);
    const after = std.mem.cutPrefix(u8, key, name) orelse return null;
    if (key.len == input.len) return error.InvalidXml;
    const equals = std.mem.trimStart(u8, after, whitespace);
    if (equals.len == 0 or equals[0] != '=') return error.InvalidXml;
    const quoted = std.mem.trimStart(u8, equals[1..], whitespace);
    if (quoted.len < 2) return error.InvalidXml;
    if (quoted[0] != '"' and quoted[0] != '\'') return error.InvalidXml;
    const value, const tail = std.mem.cutScalar(u8, quoted[1..], quoted[0]) orelse
        return error.InvalidXml;
    input.* = tail;
    return value;
}

fn open(reader: *Reader, root: bool) Error!Element {
    const content = std.mem.cutPrefix(u8, reader.input, "<") orelse return error.InvalidXml;
    const start, const tail = std.mem.cutScalar(u8, content, '>') orelse return error.InvalidXml;
    const head = std.mem.cutSuffix(u8, start, "/") orelse start;
    const end = std.mem.findAny(u8, head, whitespace) orelse head.len;
    const tag = std.meta.stringToEnum(Tag, head[0..end]) orelse return error.InvalidXml;
    var attrs = head[end..];
    if (root) {
        if (try attribute(&attrs, "xmlns")) |namespace| {
            if (!std.mem.eql(u8, namespace, s3_namespace)) return error.InvalidXml;
        }
    }
    if (std.mem.trimStart(u8, attrs, whitespace).len != 0) return error.InvalidXml;
    reader.input = tail;
    return .{ .tag = tag, .empty = head.len != start.len };
}

fn close(reader: *Reader, tag: Tag) Error!void {
    const start = std.mem.cutPrefix(u8, reader.input, "</") orelse return error.InvalidXml;
    const tail = std.mem.cutPrefix(u8, start, @tagName(tag)) orelse return error.InvalidXml;
    const end = std.mem.trimStart(u8, tail, whitespace);
    reader.input = std.mem.cutPrefix(u8, end, ">") orelse return error.InvalidXml;
}

/// Reject free text and duplicate singleton fields in every container.
pub fn next(reader: *Reader, parent: *Element) Error!?Element {
    if (parent.empty) return null;
    reader.input = std.mem.trimStart(u8, reader.input, whitespace);
    if (std.mem.startsWith(u8, reader.input, "</")) {
        try close(reader, parent.tag);
        return null;
    }
    const field = try open(reader, false);
    switch (field.tag) {
        .Contents, .ChecksumAlgorithm => return field,
        else => if (parent.seen.contains(field.tag)) return error.InvalidXml,
    }
    parent.seen.insert(field.tag);
    return field;
}

/// No other documents or trailing data can share a response.
pub fn finish(reader: *const Reader) Error!void {
    if (std.mem.trimStart(u8, reader.input, whitespace).len != 0) return error.InvalidXml;
}

/// Scalar fields must contain character data followed by their own close tag.
pub fn scalar(reader: *Reader, field: Element) Error![]const u8 {
    if (field.empty) return "";
    const end = std.mem.findScalar(u8, reader.input, '<') orelse return error.InvalidXml;
    const raw = reader.input[0..end];
    if (std.mem.find(u8, raw, "]]>") != null) return error.InvalidXml;
    reader.input = reader.input[end..];
    try close(reader, field.tag);
    return raw;
}

/// Decode a selected field into the next contiguous slice of caller storage.
pub fn save(reader: *Reader, field: Element, limit: usize) Error![]const u8 {
    const start = reader.used;
    const raw = try scalar(reader, field);
    reader.used += try decode(raw, reader.output[start..], limit);
    return reader.output[start..reader.used];
}

/// Ignored fields still have to be well-formed, bounded scalars.
pub fn discard(reader: *Reader, field: Element, limit: usize) Error!void {
    const raw = try scalar(reader, field);
    _ = try decode(raw, null, limit);
}

fn decode(raw: []const u8, output: ?[]u8, limit: usize) Error!usize {
    var remaining = raw;
    var used: usize = 0;
    errdefer if (output) |bytes| @memset(bytes[0..used], 0);
    while (remaining.len != 0) {
        var utf8: [4]u8 = undefined;
        const chunk = try decode_chunk(&remaining, &utf8);
        if (chunk.len > limit - used) return error.XmlTooLarge;
        if (output) |bytes| {
            if (chunk.len > bytes.len - used) return error.BufferTooSmall;
            @memcpy(bytes[used..][0..chunk.len], chunk);
        }
        used += chunk.len;
    }
    return used;
}

fn decode_chunk(raw: *[]const u8, utf8: *[4]u8) Error![]const u8 {
    const bytes = raw.*;
    switch (bytes[0]) {
        '&' => {
            const name, const tail = std.mem.cutScalar(u8, bytes[1..], ';') orelse
                return error.InvalidXml;
            const codepoint = try reference(name);
            const len = std.unicode.utf8Encode(codepoint, utf8) catch return error.InvalidXml;
            raw.* = tail;
            return utf8[0..len];
        },
        '\r' => {
            // Normalize literal CRLF and CR, preserving a referenced carriage return.
            raw.* = std.mem.cutPrefix(u8, bytes[1..], "\n") orelse bytes[1..];
            return "\n";
        },
        else => {
            const end = std.mem.findAny(u8, bytes, "&\r") orelse bytes.len;
            raw.* = bytes[end..];
            return bytes[0..end];
        },
    }
}

fn reference(name: []const u8) Error!u21 {
    if (std.mem.eql(u8, name, "lt")) return '<';
    if (std.mem.eql(u8, name, "gt")) return '>';
    if (std.mem.eql(u8, name, "amp")) return '&';
    if (std.mem.eql(u8, name, "apos")) return '\'';
    if (std.mem.eql(u8, name, "quot")) return '"';
    const value = std.mem.cutPrefix(u8, name, "#") orelse return error.InvalidXml;
    const hex = std.mem.startsWith(u8, value, "x");
    const digits = if (hex) value[1..] else value;
    if (digits.len == 0 or digits.len > 10) return error.InvalidXml;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit) and !(hex and std.ascii.isHex(digit))) {
            return error.InvalidXml;
        }
    }
    const codepoint = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch
        return error.InvalidXml;
    if (!valid_character(codepoint)) return error.InvalidXml;
    return codepoint;
}

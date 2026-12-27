//! Bounded S3 response shapes. Output slices borrow disjoint caller storage.
//! Errors expose no partial results. A failed parse clears the fields it wrote.

const std = @import("std");
const reader = @import("xml_reader.zig");

/// Bounds apply after XML unescaping, in UTF-8 bytes.
pub const max_key_bytes = 1024;
pub const max_token_bytes = 2048;
pub const max_etag_bytes = 256;
pub const max_upload_id_bytes = 1024;
/// The protocol also limits each individual part number to this value.
pub const max_parts = 10_000;

/// Operation-specific S3 XML failures.
pub const Error = reader.Error || error{InvalidPart};

/// Only fields used for error mapping and support. Treat each as untrusted.
pub const ServiceError = struct {
    code: []const u8 = "",
    request_id: []const u8 = "",
    region: []const u8 = "",
};

/// One object in a ListObjectsV2 page. ETags retain their original quotes.
pub const Entry = struct {
    key: []const u8 = "",
    etag: []const u8 = "",
    size: u64 = 0,
};

/// A page borrows both caller-provided arrays, including any opaque token.
pub const Page = struct {
    entries: []const Entry = &.{},
    prefix: []const u8 = "",
    next_continuation_token: ?[]const u8 = null,
    is_truncated: bool = false,
};

/// A successfully uploaded part and its exact response ETag.
pub const Part = struct {
    etag: []const u8,
    number: u16,
};

/// Decode the error envelope without retaining messages or request details.
pub fn parse_error(body: []const u8, text: []u8) Error!ServiceError {
    var input: reader.Reader = .{ .input = body, .output = text };
    errdefer @memset(text[0..input.used], 0);
    var root = try reader.begin(&input, .Error);
    var result: ServiceError = .{};
    while (try reader.next(&input, &root)) |field| {
        switch (field.tag) {
            .Code => result.code = try reader.save(&input, field, 128),
            .RequestId => result.request_id = try reader.save(&input, field, 128),
            .Region => result.region = try reader.save(&input, field, 128),
            .Message,
            .HostId,
            .Bucket,
            .BucketName,
            .Key,
            .Resource,
            .Endpoint,
            .ServerTime,
            .RequestTime,
            .MaxAllowedSkewMilliseconds,
            .Expires,
            .ArgumentName,
            .ArgumentValue,
            .AWSAccessKeyId,
            .StringToSign,
            .SignatureProvided,
            .StringToSignBytes,
            .CanonicalRequest,
            .CanonicalRequestBytes,
            .ExpectedDigest,
            .CalculatedDigest,
            .ActualObjectSize,
            .RangeRequested,
            .ProposedSize,
            .MinSizeAllowed,
            .MaxSizeAllowed,
            .UploadId,
            .PartNumber,
            .ETag,
            => try reader.discard(&input, field, 4096),
            else => return error.InvalidXml,
        }
    }
    try reader.finish(&input);
    if (result.code.len == 0) return error.InvalidXml;
    return result;
}

/// Only the undelimited, unencoded shape issued by this client is supported.
pub fn parse_list(
    body: []const u8,
    text: []u8,
    entries: []Entry,
    max_keys: u16,
) Error!Page {
    if (max_keys == 0 or max_keys > 1000) return error.XmlTooLarge;
    var input: reader.Reader = .{ .input = body, .output = text };
    var count: usize = 0;
    errdefer {
        @memset(text[0..input.used], 0);
        @memset(entries[0..count], .{});
    }
    var root = try reader.begin(&input, .ListBucketResult);
    var result: Page = .{};
    var key_count: ?u64 = null;
    var page_size: u64 = max_keys;
    while (try reader.next(&input, &root)) |field| {
        switch (field.tag) {
            .Contents => {
                if (count == max_keys) return error.XmlTooLarge;
                if (count == entries.len) return error.BufferTooSmall;
                entries[count] = try parse_entry(&input, field);
                count += 1;
            },
            .Prefix => result.prefix = try reader.save(&input, field, max_key_bytes),
            .IsTruncated => result.is_truncated = try boolean(&input, field),
            .NextContinuationToken => {
                const token = try reader.save(&input, field, max_token_bytes);
                if (token.len != 0) result.next_continuation_token = token;
            },
            .MaxKeys => page_size = try number(&input, field),
            .KeyCount => key_count = try number(&input, field),
            .Name, .StartAfter => try reader.discard(&input, field, max_key_bytes),
            .ContinuationToken => try reader.discard(&input, field, max_token_bytes),
            .Delimiter, .EncodingType => {
                if ((try reader.scalar(&input, field)).len != 0) return error.InvalidXml;
            },
            else => return error.InvalidXml,
        }
    }
    try reader.finish(&input);
    if (!root.seen.contains(.IsTruncated)) return error.InvalidXml;
    if (result.is_truncated != (result.next_continuation_token != null)) return error.InvalidXml;
    if (page_size > max_keys) return error.XmlTooLarge;
    if (page_size == 0 or count > page_size) return error.InvalidXml;
    if (key_count orelse count != count) return error.InvalidXml;
    result.entries = entries[0..count];
    return result;
}

fn parse_entry(input: *reader.Reader, contents: reader.Element) Error!Entry {
    var parent = contents;
    var result: Entry = .{};
    while (try reader.next(input, &parent)) |field| {
        switch (field.tag) {
            .Key => result.key = try reader.save(input, field, max_key_bytes),
            .ETag => result.etag = try save_token(input, field, max_etag_bytes),
            .Size => result.size = try number(input, field),
            .ChecksumAlgorithm, .ChecksumType, .LastModified, .StorageClass => {
                try reader.discard(input, field, 128);
            },
            .Owner, .RestoreStatus => try discard_metadata(input, field),
            else => return error.InvalidXml,
        }
    }
    if (result.key.len == 0 or !parent.seen.contains(.Size)) return error.InvalidXml;
    return result;
}

fn discard_metadata(input: *reader.Reader, container: reader.Element) Error!void {
    var parent = container;
    while (try reader.next(input, &parent)) |field| {
        switch (field.tag) {
            .ID, .DisplayName => {
                if (container.tag != .Owner) return error.InvalidXml;
                try reader.discard(input, field, 256);
            },
            .IsRestoreInProgress => {
                if (container.tag != .RestoreStatus) return error.InvalidXml;
                _ = try boolean(input, field);
            },
            .RestoreExpiryDate => {
                if (container.tag != .RestoreStatus) return error.InvalidXml;
                try reader.discard(input, field, 128);
            },
            else => return error.InvalidXml,
        }
    }
}

fn number(input: *reader.Reader, field: reader.Element) Error!u64 {
    const bytes = try reader.scalar(input, field);
    if (bytes.len == 0 or bytes.len > 20) return error.InvalidXml;
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidXml;
    }
    return std.fmt.parseInt(u64, bytes, 10) catch return error.InvalidXml;
}

fn boolean(input: *reader.Reader, field: reader.Element) Error!bool {
    const bytes = try reader.scalar(input, field);
    if (std.mem.eql(u8, bytes, "true")) return true;
    if (std.mem.eql(u8, bytes, "false")) return false;
    return error.InvalidXml;
}

/// Extract an opaque upload ID from InitiateMultipartUploadResult.
pub fn parse_create(body: []const u8, text: []u8) Error![]const u8 {
    return parse_result(body, text, .InitiateMultipartUploadResult);
}

/// Require CopyObjectResult, since a 200 response may still contain Error.
pub fn parse_copy(body: []const u8, text: []u8) Error![]const u8 {
    return parse_result(body, text, .CopyObjectResult);
}

/// Require CompleteMultipartUploadResult after any keep-alive whitespace.
pub fn parse_complete(body: []const u8, text: []u8) Error![]const u8 {
    return parse_result(body, text, .CompleteMultipartUploadResult);
}

fn parse_result(
    body: []const u8,
    text: []u8,
    expected: reader.Tag,
) Error![]const u8 {
    var input: reader.Reader = .{ .input = body, .output = text };
    errdefer @memset(text[0..input.used], 0);
    var root = try reader.begin(&input, expected);
    var result: []const u8 = "";
    const create = expected == .InitiateMultipartUploadResult;
    while (try reader.next(&input, &root)) |field| {
        switch (field.tag) {
            .UploadId => {
                if (!create) return error.InvalidXml;
                result = try save_token(&input, field, max_upload_id_bytes);
            },
            .ETag => {
                if (create) return error.InvalidXml;
                result = try save_token(&input, field, max_etag_bytes);
            },
            .Bucket, .Key => {
                if (expected == .CopyObjectResult) return error.InvalidXml;
                try reader.discard(&input, field, max_key_bytes);
            },
            .LastModified => {
                if (expected != .CopyObjectResult) return error.InvalidXml;
                try reader.discard(&input, field, 128);
            },
            .Location => {
                if (expected != .CompleteMultipartUploadResult) return error.InvalidXml;
                try reader.discard(&input, field, 4096);
            },
            .ChecksumType,
            .ChecksumCRC32,
            .ChecksumCRC32C,
            .ChecksumCRC64NVME,
            .ChecksumSHA1,
            .ChecksumSHA256,
            .ChecksumSHA512,
            .ChecksumMD5,
            .ChecksumXXHASH64,
            .ChecksumXXHASH3,
            .ChecksumXXHASH128,
            => {
                if (create) return error.InvalidXml;
                try reader.discard(&input, field, 128);
            },
            else => return error.InvalidXml,
        }
    }
    try reader.finish(&input);
    if (result.len == 0) return error.InvalidXml;
    return result;
}

fn save_token(input: *reader.Reader, field: reader.Element, limit: usize) Error![]const u8 {
    const token = try reader.save(input, field, limit);
    if (!valid_token(token)) return error.InvalidXml;
    return token;
}

fn valid_token(token: []const u8) bool {
    if (token.len == 0) return false;
    for (token) |byte| {
        if (!std.ascii.isPrint(byte)) return false;
    }
    return true;
}

/// Validate part order and exact escaped length before modifying output.
/// The input array and its ETags must not overlap the output buffer.
pub fn write_complete(output: []u8, parts: []const Part) Error![]const u8 {
    if (parts.len == 0 or parts.len > max_parts) return error.InvalidPart;
    var scratch: [128]u8 = undefined;
    var count = std.Io.Writer.Discarding.init(&scratch);
    try emit_complete(&count.writer, parts);
    if (count.fullCount() > output.len) return error.BufferTooSmall;
    var writer = std.Io.Writer.fixed(output);
    try emit_complete(&writer, parts);
    std.debug.assert(count.fullCount() == writer.end);
    return writer.buffered();
}

fn emit_complete(writer: *std.Io.Writer, parts: []const Part) Error!void {
    writer.writeAll("<CompleteMultipartUpload>") catch return error.BufferTooSmall;
    var previous: u16 = 0;
    for (parts) |part| {
        if (part.number <= previous or part.number > max_parts) return error.InvalidPart;
        if (part.etag.len > max_etag_bytes or !valid_token(part.etag)) return error.InvalidPart;
        previous = part.number;
        writer.print("<Part><PartNumber>{d}</PartNumber><ETag>", .{part.number}) catch
            return error.BufferTooSmall;
        write_etag(writer, part.etag) catch return error.BufferTooSmall;
        writer.writeAll("</ETag></Part>") catch return error.BufferTooSmall;
    }
    writer.writeAll("</CompleteMultipartUpload>") catch return error.BufferTooSmall;
}

fn write_etag(writer: *std.Io.Writer, etag: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (etag, 0..) |byte, index| {
        const escaped: []const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            else => continue,
        };
        try writer.writeAll(etag[start..index]);
        try writer.writeAll(escaped);
        start = index + 1;
    }
    try writer.writeAll(etag[start..]);
}

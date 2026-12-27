//! AWS Signature Version 4 for S3. Inputs are borrowed for the duration of signing.

const std = @import("std");
const client = @import("../client/types.zig");
const request = @import("../client/request.zig");
const subtle = @import("../crypto/subtle.zig");
const canonical = @import("canonical.zig");

pub const Credentials = @import("credentials.zig").Credentials;
pub const Query = canonical.Query;
pub const encode_path = canonical.encode_path;

const algorithm = "AWS4-HMAC-SHA256";
const unsigned = "UNSIGNED-PAYLOAD";
const max_id = 128;
const max_secret = 256;
const max_token = 4096;
const max_region = 63;
const max_scope = "YYYYMMDD/".len + max_region + "/s3/aws4_request".len;
const max_expiry = 7 * 24 * 60 * 60;

/// No credential material or peer-controlled diagnostics travel in failures.
pub const Error = canonical.Error || error{
    InvalidCredentials,
    InvalidRegion,
    InvalidHost,
    InvalidMethod,
    InvalidTimestamp,
    InvalidExpiry,
    UnverifiedTls,
};

/// A non-rewindable producer may opt into a verified TLS transport instead of prehashing.
pub const Payload = union(enum) {
    bytes: []const u8,
    unsigned_payload,
};

/// The host includes a nondefault port. The absolute path and query components are raw bytes.
pub const SignInput = struct {
    credentials: Credentials,
    region: []const u8,
    host: []const u8,
    path: []const u8,
    timestamp: []const u8,
    query: []const Query = &.{},
    headers: []const client.Header = &.{},
    payload: Payload = .{ .bytes = "" },
    method: client.Method,
    verified_tls: bool = false,
};

/// HTTPS-only GET or PUT with host binding and a validity of one second through seven days.
pub const PresignInput = struct {
    credentials: Credentials,
    region: []const u8,
    host: []const u8,
    path: []const u8,
    timestamp: []const u8,
    query: []const Query = &.{},
    expires_seconds: u32,
    method: client.Method,
};

/// Caller-owned wire bytes. Keep stable until transport completion, then call `clear`.
pub const Storage = struct {
    target: [canonical.max_target]u8 = undefined,
    fields: [canonical.max_fields]u8 = undefined,
    headers: [canonical.max_headers]client.Header = undefined,
};

/// Borrows storage. Host is emitted separately by the HTTP request builder.
pub const Signed = struct {
    path: []const u8,
    headers: []const client.Header,
};

/// Erase all signed data and invalidate every outstanding borrow.
pub fn clear(storage: *Storage) void {
    std.crypto.secureZero(u8, std.mem.asBytes(storage));
}

/// The access key becomes part of a header. The token must survive canonicalization verbatim.
pub fn validate_credentials(credentials: Credentials) Error!void {
    const id = credentials.access_key_id;
    if (id.len == 0 or id.len > max_id) return error.InvalidCredentials;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') {
            return error.InvalidCredentials;
        }
    }
    const secret = credentials.secret_access_key;
    if (secret.len == 0 or secret.len > max_secret) return error.InvalidCredentials;
    for (secret) |byte| {
        if (byte < 0x20 or byte > 0x7e) return error.InvalidCredentials;
    }
    const token = credentials.session_token orelse return;
    if (token.len == 0 or token.len > max_token) return error.InvalidCredentials;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidCredentials;
    }
}

/// A single lowercase credential scope component, with no path separators.
pub fn validate_region(region: []const u8) Error!void {
    if (region.len == 0 or region.len > max_region) return error.InvalidRegion;
    if (region[0] == '-' or region[region.len - 1] == '-') return error.InvalidRegion;
    for (region) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-') return error.InvalidRegion;
    }
}

/// The client emits the configured DNS authority and omits the default HTTPS port.
pub fn validate_host(host: []const u8) Error!void {
    if (host.len > 253 + ":65535".len) return error.InvalidHost;
    const end = std.mem.indexOfScalar(u8, host, ':') orelse host.len;
    if (!request.valid_authority(host[0..end])) return error.InvalidHost;
    for (host[0..end]) |byte| {
        if (std.ascii.isUpper(byte)) return error.InvalidHost;
    }
    if (end == host.len) return;
    const port = host[end + 1 ..];
    if (port.len == 0 or port.len > 5 or port[0] == '0') return error.InvalidHost;
    for (port) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidHost;
    }
    const number = std.fmt.parseUnsigned(u16, port, 10) catch return error.InvalidHost;
    if (number == 443) return error.InvalidHost;
}

fn validate_timestamp(timestamp: []const u8) Error!void {
    if (timestamp.len != 16 or timestamp[8] != 'T' or timestamp[15] != 'Z') return error.InvalidTimestamp;
    for (timestamp, 0..) |byte, i| {
        if (i != 8 and i != 15 and !std.ascii.isDigit(byte)) return error.InvalidTimestamp;
    }
    const year = std.fmt.parseUnsigned(u16, timestamp[0..4], 10) catch return error.InvalidTimestamp;
    const month = std.fmt.parseUnsigned(u8, timestamp[4..6], 10) catch return error.InvalidTimestamp;
    const day = std.fmt.parseUnsigned(u8, timestamp[6..8], 10) catch return error.InvalidTimestamp;
    if (year == 0 or month == 0 or month > 12) return error.InvalidTimestamp;
    const last = std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)));
    if (day == 0 or day > last) return error.InvalidTimestamp;
    if (std.mem.lessThan(u8, "23", timestamp[9..11])) return error.InvalidTimestamp;
    if (timestamp[11] > '5' or timestamp[13] > '5') return error.InvalidTimestamp;
}

fn credential_scope(
    buffer: *[max_scope]u8,
    credentials: Credentials,
    host: []const u8,
    region: []const u8,
    timestamp: []const u8,
) Error![]const u8 {
    try validate_credentials(credentials);
    try validate_host(host);
    try validate_region(region);
    try validate_timestamp(timestamp);
    return std.fmt.bufPrint(buffer, "{s}/{s}/s3/aws4_request", .{ timestamp[0..8], region }) catch error.BufferTooSmall;
}

/// No derived key survives this call, including when formatting fails.
fn signature(
    secret: []const u8,
    timestamp: []const u8,
    region: []const u8,
    scope: []const u8,
    digest: [subtle.sha256_length]u8,
) Error![subtle.sha256_length * 2]u8 {
    var message: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&message, algorithm ++ "\n{s}\n{s}\n{x}", .{
        timestamp, scope, &digest,
    }) catch return error.BufferTooSmall;
    var seed: [4 + max_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    @memcpy(seed[0..4], "AWS4");
    @memcpy(seed[4..][0..secret.len], secret);
    var date_key = subtle.sign_hmac_sha256(seed[0 .. 4 + secret.len], timestamp[0..8]);
    defer std.crypto.secureZero(u8, &date_key);
    var region_key = subtle.sign_hmac_sha256(&date_key, region);
    defer std.crypto.secureZero(u8, &region_key);
    var service_key = subtle.sign_hmac_sha256(&region_key, "s3");
    defer std.crypto.secureZero(u8, &service_key);
    var signing_key = subtle.sign_hmac_sha256(&service_key, "aws4_request");
    defer std.crypto.secureZero(u8, &signing_key);
    var mac = subtle.sign_hmac_sha256(&signing_key, text);
    defer std.crypto.secureZero(u8, &mac);
    return std.fmt.bytesToHex(mac, .lower);
}

fn fixed_header(writer: *std.Io.Writer, name: []const u8, value: []const u8) Error!client.Header {
    const start = writer.end;
    writer.writeAll(value) catch return error.BufferTooSmall;
    return .{ .name = name, .value = writer.buffered()[start..] };
}

/// All input slices must be disjoint from storage. Signing never reads a clock or environment.
pub fn sign(storage: *Storage, input: SignInput) Error!Signed {
    errdefer clear(storage);
    switch (input.method) {
        .get, .head, .post, .put, .delete => {},
        else => return error.InvalidMethod,
    }
    if (input.headers.len > canonical.max_extra_headers) return error.BufferTooSmall;
    if (input.payload == .unsigned_payload and !input.verified_tls) return error.UnverifiedTls;
    var scope_bytes: [max_scope]u8 = undefined;
    const scope = try credential_scope(&scope_bytes, input.credentials, input.host, input.region, input.timestamp);
    try canonical.validate_query(input.query);
    const target = try canonical.target(&storage.target, input.path, input.query);

    var writer = std.Io.Writer.fixed(&storage.fields);
    const headers = &storage.headers;
    headers[0] = .{ .name = "host", .value = input.host };
    headers[1] = try fixed_header(&writer, "x-amz-date", input.timestamp);
    const hash_name = "x-amz-content-sha256";
    headers[2] = switch (input.payload) {
        .bytes => |bytes| try fixed_header(&writer, hash_name, &std.fmt.bytesToHex(subtle.digest_sha256(bytes), .lower)),
        .unsigned_payload => try fixed_header(&writer, hash_name, unsigned),
    };
    const payload_hash = headers[2].value;
    var count: usize = 3;
    if (input.credentials.session_token) |token| {
        headers[count] = try fixed_header(&writer, "x-amz-security-token", token);
        count += 1;
    }
    for (input.headers) |header| {
        headers[count] = try canonical.extra_header(&writer, header);
        count += 1;
    }
    var name_bytes: [canonical.max_names]u8 = undefined;
    const names = try canonical.names(&name_bytes, headers[0..count]);
    const digest = try canonical.digest(.{
        .method = input.method,
        .target = target,
        .headers = headers[0..count],
        .signed_headers = names,
        .payload_hash = payload_hash,
    });
    var mac = try signature(input.credentials.secret_access_key, input.timestamp, input.region, scope, digest);
    defer std.crypto.secureZero(u8, &mac);
    const start = writer.end;
    writer.print(algorithm ++ " Credential={s}/{s},SignedHeaders={s},Signature={s}", .{
        input.credentials.access_key_id, scope, names, &mac,
    }) catch return error.BufferTooSmall;
    // Host is already emitted by the client. Reuse its slot to avoid another header array.
    for (headers[0..count]) |*header| {
        if (!std.mem.eql(u8, header.name, "host")) continue;
        header.* = .{ .name = "authorization", .value = writer.buffered()[start..] };
        break;
    }
    return .{ .path = target, .headers = headers[0..count] };
}

fn query_target(output: *[canonical.max_target]u8, input: PresignInput, scope: []const u8) Error![]const u8 {
    try canonical.validate_query(input.query);
    var id: [max_id + 1 + max_scope]u8 = undefined;
    defer std.crypto.secureZero(u8, &id);
    const credential = std.fmt.bufPrint(&id, "{s}/{s}", .{
        input.credentials.access_key_id, scope,
    }) catch return error.BufferTooSmall;
    var seconds: [6]u8 = undefined;
    const expiry = std.fmt.bufPrint(&seconds, "{d}", .{input.expires_seconds}) catch return error.BufferTooSmall;
    var fields: [canonical.max_query + 6]Query = undefined;
    fields[0] = .{ .name = "X-Amz-Algorithm", .value = algorithm };
    fields[1] = .{ .name = "X-Amz-Credential", .value = credential };
    fields[2] = .{ .name = "X-Amz-Date", .value = input.timestamp };
    fields[3] = .{ .name = "X-Amz-Expires", .value = expiry };
    fields[4] = .{ .name = "X-Amz-SignedHeaders", .value = "host" };
    var count: usize = 5;
    if (input.credentials.session_token) |token| {
        fields[count] = .{ .name = "X-Amz-Security-Token", .value = token };
        count += 1;
    }
    @memcpy(fields[count..][0..input.query.len], input.query);
    return canonical.target(output, input.path, fields[0 .. count + input.query.len]);
}

/// The returned URL conveys a bearer capability. Keep it private and erase it after use.
pub fn presign(output: []u8, input: PresignInput) Error![]const u8 {
    if (input.method != .get and input.method != .put) return error.InvalidMethod;
    if (input.expires_seconds == 0 or input.expires_seconds > max_expiry) return error.InvalidExpiry;
    var scope_bytes: [max_scope]u8 = undefined;
    const scope = try credential_scope(&scope_bytes, input.credentials, input.host, input.region, input.timestamp);
    var scratch: [canonical.max_target]u8 = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    const target = try query_target(&scratch, input, scope);
    const prefix = "https://";
    const suffix = "&X-Amz-Signature=";
    const size = prefix.len + input.host.len + target.len + suffix.len + subtle.sha256_length * 2;
    if (output.len < size) return error.BufferTooSmall;
    const digest = try canonical.digest(.{
        .method = input.method,
        .target = target,
        .headers = &.{.{ .name = "host", .value = input.host }},
        .signed_headers = "host",
        .payload_hash = unsigned,
    });
    var mac = try signature(input.credentials.secret_access_key, input.timestamp, input.region, scope, digest);
    defer std.crypto.secureZero(u8, &mac);
    return std.fmt.bufPrint(output, prefix ++ "{s}{s}" ++ suffix ++ "{s}", .{
        input.host, target, &mac,
    }) catch error.BufferTooSmall;
}

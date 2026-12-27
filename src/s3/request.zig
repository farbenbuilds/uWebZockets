const std = @import("std");
const client = @import("../client/types.zig");
const http = @import("../client/request.zig");
const configuration = @import("config.zig");
const Config = configuration.Config;
const Operation = @import("policy.zig").Operation;
const signing = @import("signing.zig");
const xml = @import("xml.zig");

pub const Error = configuration.Error || error{
    InvalidBucket,
    InvalidKey,
    InvalidUploadId,
    InvalidPart,
    InvalidPage,
    EntityTooLarge,
};

/// Keys are raw UTF-8, with slashes preserved. Never pre-escape a component.
pub const Object = struct { bucket: []const u8, key: []const u8 };

/// Writes can arrive before final framing is verified. Discard prefixes on failure.
pub const Destination = union(enum) { buffer: []u8, sink: client.BodySink };
pub const Get = struct { object: Object, destination: Destination };

/// Bytes are prehashed. Producers use UNSIGNED-PAYLOAD on the verified TLS connection.
pub const Body = union(enum) { bytes: []const u8, producer: client.BodySource };
pub const Put = struct { object: Object, body: Body };
pub const Copy = struct { source: Object, destination: Object };

/// Each page decodes into the caller's entry table and disjoint UTF-8 text buffer.
pub const List = struct {
    bucket: []const u8,
    prefix: []const u8 = "",
    continuation_token: ?[]const u8 = null,
    max_keys: u16,
    entries: []xml.Entry,
    text: []u8,
};

/// Keep the opaque initiation ID paired with the same bucket and key.
pub const Upload = struct { object: Object, id: []const u8 };
pub const UploadPart = struct { upload: Upload, number: u16, body: Body };
/// The XML body is written into buffer, which must not overlap any input.
pub const Complete = struct { upload: Upload, parts: []const xml.Part, buffer: []u8 };

/// Borrow request data and callback contexts through completion.
pub const Request = union(Operation) {
    head_object: Object,
    get_object: Get,
    put_object: Put,
    delete_object: Object,
    copy_object: Copy,
    list_objects_v2: List,
    create_multipart_upload: Object,
    upload_part: UploadPart,
    complete_multipart_upload: Complete,
    abort_multipart_upload: Upload,
};

/// Explicit UTC instant keeps presigning independent of clocks and I/O.
pub const Presign = struct {
    object: Object,
    method: client.Method,
    expires_seconds: u32,
    unix_seconds: u64,
};

const max_path = 1 + 63 + 1 + xml.max_key_bytes;
const Path = [max_path]u8;
const Authority = [253 + ":65535".len]u8;
const Timestamp = [16]u8;

fn host(buffer: *Authority, config: Config) Error![]const u8 {
    const endpoint = config.endpoint;
    if (endpoint.port == 443) return endpoint.authority;
    return std.fmt.bufPrint(buffer, "{s}:{d}", .{ endpoint.authority, endpoint.port }) catch error.InvalidHost;
}

fn timestamp(buffer: *Timestamp, seconds: u64) Error![]const u8 {
    if (seconds > 253_402_300_799) return error.InvalidTimestamp; // Last second of 9999.
    const instant: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year = instant.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    const time = instant.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year.year,              @backingInt(day.month),    day.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch error.InvalidTimestamp;
}

fn validate_bucket(bucket: []const u8) Error!void {
    if (bucket.len < 3 or bucket.len > 63 or !http.valid_authority(bucket)) return error.InvalidBucket;
    for (bucket) |c| {
        if (std.ascii.isUpper(c)) return error.InvalidBucket;
    }
    if (std.Io.net.Ip4Address.parse(bucket, 0)) |_| return error.InvalidBucket else |_| {}
}

fn validate_text(text: []const u8) Error!void {
    if (text.len > xml.max_key_bytes) return error.InvalidKey;
    _ = std.unicode.Utf8View.init(text) catch return error.InvalidKey;
    for (text) |c| {
        if (c < ' ' or c == 0x7f) return error.InvalidKey;
    }
}

fn object_path(buffer: *Path, object: Object) Error![]const u8 {
    try validate_bucket(object.bucket);
    if (object.key.len == 0) return error.InvalidKey;
    try validate_text(object.key);
    // Intermediaries and URL consumers can normalize standalone period segments.
    var segments = std.mem.splitScalar(u8, object.key, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidKey;
    }
    return std.fmt.bufPrint(buffer, "/{s}/{s}", .{ object.bucket, object.key }) catch error.BufferTooSmall;
}

/// Returns a private HTTPS capability for the configured endpoint.
pub fn presign(output: []u8, config: Config, options: Presign) Error![]const u8 {
    try configuration.validate_config(config);
    var authority: Authority = undefined;
    var path: Path = undefined;
    var date: Timestamp = undefined;
    return signing.presign(output, .{
        .credentials = config.credentials,
        .region = config.region,
        .host = try host(&authority, config),
        .method = options.method,
        .path = try object_path(&path, options.object),
        .timestamp = try timestamp(&date, options.unix_seconds),
        .expires_seconds = options.expires_seconds,
    });
}

/// Every borrow into this scratch is consumed by sign before prepare returns.
const Draft = struct {
    path: Path = undefined,
    number: [5]u8 = undefined,
    copy_source: [max_path * 3]u8 = undefined,
    query: [4]signing.Query = undefined,
    count: usize = 0,
    header: [1]client.Header = undefined,
    has_header: bool = false,
    body: Body = .{ .bytes = "" },
};

fn add_query(draft: *Draft, name: []const u8, value: []const u8) void {
    std.debug.assert(draft.count < draft.query.len);
    draft.query[draft.count] = .{ .name = name, .value = value };
    draft.count += 1;
}

fn list_path(draft: *Draft, list: List) Error![]const u8 {
    try validate_bucket(list.bucket);
    try validate_text(list.prefix);
    if (list.max_keys == 0 or list.max_keys > 1000) return error.InvalidPage;
    if (list.max_keys > list.entries.len) return error.BufferTooSmall;
    add_query(draft, "list-type", "2");
    const limit = std.fmt.bufPrint(&draft.number, "{d}", .{list.max_keys}) catch return error.InvalidPage;
    add_query(draft, "max-keys", limit);
    if (list.prefix.len != 0) add_query(draft, "prefix", list.prefix);
    if (list.continuation_token) |token| {
        if (token.len == 0 or token.len > xml.max_token_bytes) return error.InvalidPage;
        add_query(draft, "continuation-token", token);
    }
    return std.fmt.bufPrint(&draft.path, "/{s}", .{list.bucket}) catch error.BufferTooSmall;
}

fn upload_path(draft: *Draft, upload: Upload) Error![]const u8 {
    if (upload.id.len == 0 or upload.id.len > xml.max_upload_id_bytes) return error.InvalidUploadId;
    add_query(draft, "uploadId", upload.id);
    return object_path(&draft.path, upload.object);
}

fn set_body(draft: *Draft, body: Body, limit: u64) Error!void {
    const size = switch (body) {
        .bytes => |data| data.len,
        .producer => |source| source.length,
    };
    if (size > limit) return error.EntityTooLarge;
    draft.body = body;
}

fn build(draft: *Draft, request: Request, config: Config) Error![]const u8 {
    switch (request) {
        .head_object, .delete_object => |object| return object_path(&draft.path, object),
        .get_object => |get| return object_path(&draft.path, get.object),
        .put_object => |put| {
            try set_body(draft, put.body, configuration.max_upload_bytes);
            return object_path(&draft.path, put.object);
        },
        .copy_object => |copy| {
            const source = try object_path(&draft.path, copy.source);
            draft.header[0] = .{ .name = "x-amz-copy-source", .value = try signing.encode_path(&draft.copy_source, source) };
            draft.has_header = true;
            return object_path(&draft.path, copy.destination);
        },
        .list_objects_v2 => |list| return list_path(draft, list),
        .create_multipart_upload => |object| {
            add_query(draft, "uploads", "");
            return object_path(&draft.path, object);
        },
        .upload_part => |part| {
            if (part.number == 0 or part.number > xml.max_parts) return error.InvalidPart;
            const number = std.fmt.bufPrint(&draft.number, "{d}", .{part.number}) catch return error.InvalidPart;
            add_query(draft, "partNumber", number);
            try set_body(draft, part.body, config.max_part_bytes);
            return upload_path(draft, part.upload);
        },
        .complete_multipart_upload => |complete| {
            const path = try upload_path(draft, complete.upload);
            draft.header[0] = .{ .name = "content-type", .value = "application/xml" };
            draft.has_header = true;
            draft.body = .{ .bytes = xml.write_complete(complete.buffer, complete.parts) catch |err| switch (err) {
                error.BufferTooSmall => return error.BufferTooSmall,
                else => return error.InvalidPart,
            } };
            return path;
        },
        .abort_multipart_upload => |upload| return upload_path(draft, upload),
    }
}

fn verb(operation: Operation) client.Method {
    return switch (operation) {
        .head_object => .head,
        .get_object, .list_objects_v2 => .get,
        .put_object, .copy_object, .upload_part => .put,
        .delete_object, .abort_multipart_upload => .delete,
        .create_multipart_upload, .complete_multipart_upload => .post,
    };
}

/// Only the HTTPS service may consume this request. Config is validated at startup.
pub fn prepare(storage: *signing.Storage, config: Config, request: Request, unix_seconds: u64) Error!client.Request {
    var draft: Draft = .{};
    const path = try build(&draft, request, config);
    var authority: Authority = undefined;
    var date: Timestamp = undefined;
    const method = verb(request);
    const signed = try signing.sign(storage, .{
        .credentials = config.credentials,
        .region = config.region,
        .host = try host(&authority, config),
        .method = method,
        .path = path,
        .query = draft.query[0..draft.count],
        .headers = draft.header[0..@intFromBool(draft.has_header)],
        .timestamp = try timestamp(&date, unix_seconds),
        .payload = switch (draft.body) {
            .bytes => |data| .{ .bytes = data },
            .producer => .unsigned_payload,
        },
        .verified_tls = true,
    });
    return .{
        .method = method,
        .host = config.endpoint.peer,
        .authority = config.endpoint.authority,
        .path = signed.path,
        .headers = signed.headers,
        .body = if (draft.body == .bytes) draft.body.bytes else "",
        .source = if (draft.body == .producer) draft.body.producer else null,
    };
}

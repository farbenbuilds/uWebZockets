const std = @import("std");
const client = @import("../client/types.zig");
const policy = @import("policy.zig");
const Config = @import("config.zig").Config;
const Request = @import("request.zig").Request;
const xml = @import("xml.zig");

/// Length and type describe only a retrieved object, never a control document.
pub const Metadata = struct {
    etag: []const u8 = "",
    content_length: ?u64 = null,
    content_type: []const u8 = "",
};

/// A GET success reports metadata. Its bytes have already reached the destination.
pub const Outcome = union(enum) {
    object: Metadata,
    page: xml.Page,
    upload_id: []const u8,
    done,
    failure: policy.Failure,
};

/// Borrow the request ID, metadata and upload ID only during the callback.
/// Page storage belongs to the caller. Status is zero without an HTTP response.
pub const Result = struct {
    outcome: Outcome,
    status: u16 = 0,
    request_id: []const u8 = "",
    attempts: u8 = 1,
    /// Body bytes across attempts, including any buffered service errors.
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    /// GET bytes accepted by the destination. Discard this prefix on failure.
    delivered_bytes: u64 = 0,
};

/// The HTTP slot can be released before the application callback runs.
pub const Storage = struct {
    id: [128]u8 = undefined,
    data: [xml.max_upload_id_bytes]u8 = undefined,
    media_type: [256]u8 = undefined,
};

fn header(headers: []const client.Header, name: []const u8) error{InvalidResponse}!?[]const u8 {
    var result: ?[]const u8 = null;
    for (headers) |field| {
        if (!std.ascii.eqlIgnoreCase(field.name, name)) continue;
        if (result != null) return error.InvalidResponse;
        result = field.value;
    }
    return result;
}

fn copy_text(output: []u8, value: []const u8) []const u8 {
    std.debug.assert(value.len <= output.len);
    @memcpy(output[0..value.len], value);
    return output[0..value.len];
}

fn support_id(storage: *Storage, config: Config, headers: []const client.Header, fallback: []const u8) []const u8 {
    const id = (header(headers, "x-amz-request-id") catch null) orelse "";
    const raw_id = if (id.len > 0) id else fallback;
    return copy_text(&storage.id, policy.safe_id(raw_id, config.credentials));
}

fn failure(storage: *Storage, config: Config, view: client.ResponseView) Result {
    var text: [384]u8 = undefined;
    const detail: xml.ServiceError = if (view.body.len == 0) .{} else xml.parse_error(view.body, &text) catch .{};
    const request_id = support_id(storage, config, view.headers, detail.request_id);
    const region = header(view.headers, "x-amz-bucket-region") catch null;
    var reason = policy.service_failure(view.status, detail.code);
    if (reason == error.Redirect) {
        const reported = region orelse detail.region;
        if (reported.len != 0 and !std.mem.eql(u8, config.region, reported)) reason = error.RegionMismatch;
    }
    return .{ .outcome = .{ .failure = reason }, .status = view.status, .request_id = request_id };
}

/// A valid error status still controls replay after an interrupted body.
/// Never interpret a partial XML envelope or turn an incomplete 2xx into success.
pub fn interrupted(
    storage: *Storage,
    config: Config,
    status: u16,
    headers: []const client.Header,
    reason: policy.Failure,
) Result {
    if (status >= 300 and (reason == error.Closed or reason == error.Timeout)) {
        return failure(storage, config, .{ .status = status, .headers = headers, .body = "" });
    }
    return .{
        .outcome = .{ .failure = reason },
        .status = status,
        .request_id = support_id(storage, config, headers, ""),
    };
}

fn object_metadata(storage: *Storage, operation: policy.Operation, headers: []const client.Header) error{InvalidResponse}!Metadata {
    const etag = try header(headers, "etag") orelse "";
    if (etag.len > xml.max_etag_bytes or (operation == .upload_part and etag.len == 0)) return error.InvalidResponse;
    for (etag) |c| {
        if (c < ' ' or c > '~') return error.InvalidResponse;
    }
    var meta: Metadata = .{ .etag = copy_text(&storage.data, etag) };
    if (operation != .head_object and operation != .get_object) return meta;
    if (try header(headers, "content-length")) |length| {
        meta.content_length = std.fmt.parseUnsigned(u64, length, 10) catch return error.InvalidResponse;
    }
    if (try header(headers, "content-type")) |value| {
        if (value.len > storage.media_type.len) return error.InvalidResponse;
        meta.content_type = copy_text(&storage.media_type, value);
    }
    return meta;
}

const ResponseError = xml.Error || error{InvalidResponse};

fn success(storage: *Storage, request: Request, view: client.ResponseView) ResponseError!Outcome {
    if (request == .delete_object or request == .abort_multipart_upload) {
        if (view.status == 204 or (view.status == 200 and view.body.len == 0)) return .done;
        return error.InvalidResponse;
    }
    if (view.status != 200) return error.InvalidResponse;
    return switch (request) {
        .head_object, .get_object, .put_object, .upload_part => .{ .object = try object_metadata(storage, request, view.headers) },
        .list_objects_v2 => |list| .{ .page = try xml.parse_list(view.body, list.text, list.entries, list.max_keys) },
        .create_multipart_upload => .{ .upload_id = try xml.parse_create(view.body, &storage.data) },
        .copy_object => .{ .object = .{ .etag = try xml.parse_copy(view.body, &storage.data) } },
        .complete_multipart_upload => .{ .object = .{ .etag = try xml.parse_complete(view.body, &storage.data) } },
        .delete_object, .abort_multipart_upload => unreachable,
    };
}

/// Consume the entire response before declaring success. Copy and completion
/// may return XML errors after having already sent their 200 response headers.
pub fn parse(storage: *Storage, config: Config, request: Request, view: client.ResponseView) Result {
    if (view.status < 200 or view.status >= 300) return failure(storage, config, view);
    const outcome: Outcome = success(storage, request, view) catch |err| switch (err) {
        error.EmbeddedError => return failure(storage, config, view),
        error.BufferTooSmall => .{ .failure = error.BufferTooSmall },
        else => .{ .failure = error.InvalidResponse },
    };
    return .{
        .outcome = outcome,
        .status = view.status,
        .request_id = support_id(storage, config, view.headers, ""),
    };
}

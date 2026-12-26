//! Flat application records for sealed-cookie sessions.
const std = @import("std");
const envelope = @import("envelope.zig");

/// Maximum number of scalar fields in one JSON object.
pub const max_fields = 16;
/// Serialized bytes passed to Handle.login or Handle.rotate.
pub const Buffer = [envelope.max_payload_bytes]u8;

/// Decoded strings borrow this scratch until the next decode or clear.
pub const Storage = struct {
    bytes: [4096]u8 align(16),

    pub fn clear(self: *Storage) void {
        std.crypto.secureZero(u8, &self.bytes);
    }
};

/// Failure to fit or interpret one application record.
pub const Error = error{ InvalidPayload, PayloadTooLarge, TooManyFields, CapacityExceeded };

/// Encodes a Zig record of JSON scalars into caller-owned scratch.
/// Clear the buffer after passing the returned slice to the session handle.
pub fn encode(comptime T: type, value: T, out: *Buffer) Error![]const u8 {
    errdefer std.crypto.secureZero(u8, out);
    var writer = std.Io.Writer.fixed(out);
    std.json.Stringify.value(value, .{}, &writer) catch return error.PayloadTooLarge;
    const encoded = writer.buffered();
    try check_object(encoded);
    return encoded;
}

/// Decodes an authenticated Session.payload into a Zig record of JSON scalars.
/// The standard struct decoder rejects duplicate and unknown fields.
pub fn decode(comptime T: type, payload: []const u8, storage: *Storage) Error!T {
    errdefer storage.clear();
    if (payload.len > envelope.max_payload_bytes) return error.PayloadTooLarge;
    try check_object(payload);
    var fixed = std.heap.FixedBufferAllocator.init(&storage.bytes);
    return std.json.parseFromSliceLeaky(T, fixed.allocator(), payload, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.CapacityExceeded,
        else => error.InvalidPayload,
    };
}

fn check_object(input: []const u8) Error!void {
    // Only the opening object needs space in the scanner's bit stack.
    var bytes: [std.atomic.cache_line + 4]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), input);
    defer scanner.deinit();
    if ((scanner.next() catch return error.InvalidPayload) != .object_begin) return error.InvalidPayload;
    var count: usize = 0;
    while ((scanner.peekNextTokenType() catch return error.InvalidPayload) == .string) {
        if (count == max_fields) return error.TooManyFields;
        count += 1;
        scanner.skipValue() catch return error.InvalidPayload;
        switch (scanner.peekNextTokenType() catch return error.InvalidPayload) {
            .string, .number, .true, .false, .null => scanner.skipValue() catch return error.InvalidPayload,
            else => return error.InvalidPayload,
        }
    }
    if ((scanner.next() catch return error.InvalidPayload) != .object_end) return error.InvalidPayload;
    if ((scanner.next() catch return error.InvalidPayload) != .end_of_document) return error.InvalidPayload;
}

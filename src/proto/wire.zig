//! Common wire primitives for the raw and typed protobuf codecs.

const std = @import("std");

/// Caller-selected bounds. Field budgets include nested wire records.
pub const Limits = struct {
    max_message_bytes: usize = 1024 * 1024,
    max_field_bytes: usize = 1024 * 1024,
    max_fields: usize = 4096,
    max_repeated: usize = 1024,
    max_depth: u8 = 32,
};

/// Stable errors from wire parsing, schema validation, and capacity checks.
pub const Error = error{
    Truncated,
    OverlongVarint,
    VarintOverflow,
    InvalidFieldNumber,
    InvalidWireType,
    InvalidUtf8,
    MessageLimit,
    FieldLengthLimit,
    FieldCountLimit,
    RepeatedLimit,
    DepthLimit,
    NoSpace,
};

pub const max_message_bytes = 0x7fff_ffff;
pub const max_depth: u8 = 64;

/// Wire tags supported by the bounded codec.
pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    bytes = 2,
    fixed32 = 5,
};

/// Raw wire values. Length-delimited contents borrow the input storage.
pub const Value = union(WireType) {
    varint: u64,
    fixed64: u64,
    bytes: []const u8,
    fixed32: u32,
};

/// A wire record and its field number.
pub const Field = struct {
    number: u29,
    value: Value,
};

pub fn read_varint(input: []const u8, offset: *usize) Error!u64 {
    var value: u64 = 0;
    for (0..10) |index| {
        if (offset.* == input.len) return error.Truncated;
        const byte = input[offset.*];
        offset.* += 1;
        if (index == 9 and byte > 1) return error.VarintOverflow;
        value |= @as(u64, byte & 0x7f) << @intCast(index * 7);
        if (byte & 0x80 != 0) continue;
        if (index != 0 and byte == 0) return error.OverlongVarint;
        return value;
    }
    unreachable; // At index 9 the only valid bytes terminate the value.
}

pub fn read_value(input: []const u8, offset: *usize, kind: WireType, limit: usize) Error!Value {
    return switch (kind) {
        .varint => .{ .varint = try read_varint(input, offset) },
        .fixed32 => .{ .fixed32 = std.mem.readInt(u32, (try take(input, offset, 4))[0..4], .little) },
        .fixed64 => .{ .fixed64 = std.mem.readInt(u64, (try take(input, offset, 8))[0..8], .little) },
        .bytes => .{ .bytes = try read_bytes(input, offset, limit) },
    };
}

fn read_bytes(input: []const u8, offset: *usize, limit: usize) Error![]const u8 {
    const len = try read_varint(input, offset);
    if (len > @min(limit, max_message_bytes)) return error.FieldLengthLimit;
    return take(input, offset, @intCast(len));
}

fn take(input: []const u8, offset: *usize, len: usize) Error![]const u8 {
    if (len > input.len - offset.*) return error.Truncated;
    const start = offset.*;
    offset.* += len;
    return input[start..offset.*];
}

pub fn varint_len(value: u64) usize {
    const bits: usize = 64 - @clz(value | 1);
    return (bits + 6) / 7;
}

pub fn write_varint(dst: []u8, len: usize, value: u64) void {
    var remaining = value;
    for (dst[0 .. len - 1]) |*byte| {
        byte.* = @as(u8, @truncate(remaining)) | 0x80;
        remaining >>= 7;
    }
    dst[len - 1] = @intCast(remaining);
}

pub fn value_len(value: Value) usize {
    return switch (value) {
        .varint => |v| varint_len(v),
        .fixed32 => 4,
        .fixed64 => 8,
        .bytes => |bytes| varint_len(bytes.len) + bytes.len,
    };
}

pub fn write_value(dst: []u8, value: Value) void {
    switch (value) {
        .varint => |v| write_varint(dst, dst.len, v),
        .fixed32 => |v| std.mem.writeInt(u32, dst[0..4], v, .little),
        .fixed64 => |v| std.mem.writeInt(u64, dst[0..8], v, .little),
        .bytes => |bytes| {
            const len = dst.len - bytes.len;
            write_varint(dst, len, bytes.len);
            @memmove(dst[len..], bytes);
        },
    }
}

pub fn field_key(number: u29, kind: WireType) u32 {
    return (@as(u32, number) << 3) | @intFromEnum(kind);
}

//! Conversion between typed protobuf scalars and their wire representation.

const std = @import("std");
const schema = @import("schema.zig");
const wire = @import("wire.zig");

pub fn from_wire(comptime T: type, comptime kind: schema.Kind, value: wire.Value) wire.Error!?T {
    return switch (kind) {
        .int32 => narrow_i32(value.varint),
        .int64 => @as(i64, @bitCast(value.varint)),
        .uint32 => @as(u32, @truncate(value.varint)),
        .uint64 => value.varint,
        .sint32 => unzigzag(i32, u32, @truncate(value.varint)),
        .sint64 => unzigzag(i64, u64, value.varint),
        .boolean => value.varint != 0,
        .enum_value => if (T == i32) narrow_i32(value.varint) else std.enums.fromInt(T, narrow_i32(value.varint)),
        .fixed32 => value.fixed32,
        .fixed64 => value.fixed64,
        .sfixed32 => @as(i32, @bitCast(value.fixed32)),
        .sfixed64 => @as(i64, @bitCast(value.fixed64)),
        .float => @as(f32, @bitCast(value.fixed32)),
        .double => @as(f64, @bitCast(value.fixed64)),
        .bytes => value.bytes,
        .string => try utf8(value.bytes),
        .message => @compileError("embedded messages are not protobuf scalars"),
    };
}

pub fn to_wire(comptime T: type, comptime kind: schema.Kind, value: T) wire.Error!wire.Value {
    return switch (kind) {
        .int32, .int64 => .{ .varint = @bitCast(@as(i64, value)) },
        .uint32, .uint64 => .{ .varint = value },
        .sint32 => .{ .varint = zigzag(i32, u32, value) },
        .sint64 => .{ .varint = zigzag(i64, u64, value) },
        .boolean => .{ .varint = @intFromBool(value) },
        .enum_value => .{ .varint = @bitCast(@as(i64, if (T == i32) value else @intFromEnum(value))) },
        .fixed32 => .{ .fixed32 = value },
        .fixed64 => .{ .fixed64 = value },
        .sfixed32, .float => .{ .fixed32 = @bitCast(value) },
        .sfixed64, .double => .{ .fixed64 = @bitCast(value) },
        .bytes => .{ .bytes = value },
        .string => .{ .bytes = try utf8(value) },
        .message => @compileError("embedded messages are not protobuf scalars"),
    };
}

pub fn eql(comptime T: type, lhs: T, rhs: T) bool {
    return switch (T) {
        []const u8 => std.mem.eql(u8, lhs, rhs),
        f32 => @as(u32, @bitCast(lhs)) == @as(u32, @bitCast(rhs)),
        f64 => @as(u64, @bitCast(lhs)) == @as(u64, @bitCast(rhs)),
        else => lhs == rhs,
    };
}

fn narrow_i32(value: u64) i32 {
    return @bitCast(@as(u32, @truncate(value)));
}

fn utf8(bytes: []const u8) wire.Error![]const u8 {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}

fn zigzag(comptime Signed: type, comptime Unsigned: type, value: Signed) Unsigned {
    const bits: Unsigned = @bitCast(value);
    const sign: Unsigned = @bitCast(value >> (@bitSizeOf(Signed) - 1));
    return (bits << 1) ^ sign;
}

fn unzigzag(comptime Signed: type, comptime Unsigned: type, bits: Unsigned) Signed {
    return @bitCast((bits >> 1) ^ (0 -% (bits & 1)));
}

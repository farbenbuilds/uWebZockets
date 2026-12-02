const std = @import("std");
const scalar = @import("scalar.zig");
const schema = @import("schema.zig");
const wire = @import("wire.zig");
const Error = wire.Error;

/// Bounded scanner for one message. Unknown fields can be discarded as read.
pub const Decoder = struct {
    input: []const u8,
    offset: usize = 0,
    remaining_fields: usize,
    max_field_bytes: usize,

    pub fn init(input: []const u8, limits: wire.Limits) Error!Decoder {
        if (input.len > @min(limits.max_message_bytes, wire.max_message_bytes)) return error.MessageLimit;
        return .{ .input = input, .remaining_fields = limits.max_fields, .max_field_bytes = limits.max_field_bytes };
    }

    /// Returns the next field without advancing on error.
    pub fn next(scanner: *Decoder) Error!?wire.Field {
        if (scanner.offset == scanner.input.len) return null;
        if (scanner.remaining_fields == 0) return error.FieldCountLimit;
        var offset = scanner.offset;
        const key = try wire.read_varint(scanner.input, &offset);
        const number = std.math.cast(u29, key >> 3) orelse return error.InvalidFieldNumber;
        if (number == 0) return error.InvalidFieldNumber;
        const kind: wire.WireType = switch (key & 7) {
            0 => .varint,
            1 => .fixed64,
            2 => .bytes,
            5 => .fixed32,
            else => return error.InvalidWireType,
        };
        const value = try wire.read_value(scanner.input, &offset, kind, scanner.max_field_bytes);
        scanner.offset = offset;
        scanner.remaining_fields -= 1;
        return .{ .number = number, .value = value };
    }
};

const DecodeScope = struct {
    limits: wire.Limits,
    remaining_fields: *usize,
    depth: u8,
};

/// Decodes a message with an explicit `T.proto_fields` declaration. Byte slices borrow input.
pub fn decode(comptime T: type, input: []const u8, limits: wire.Limits) Error!T {
    var result: T = .{};
    var remaining_fields = limits.max_fields;
    _ = try decode_message(T, &result, input, .{ .limits = limits, .remaining_fields = &remaining_fields, .depth = 0 }, null);
    return result;
}

fn decode_message(
    comptime T: type,
    result: *T,
    input: []const u8,
    scope: DecodeScope,
    comptime ClosedMapValue: ?type,
) Error!bool {
    comptime schema.validate(T);
    var scanner = try Decoder.init(input, scope.limits);
    scanner.remaining_fields = scope.remaining_fields.*;
    const fields: []const schema.FieldSpec = T.proto_fields;
    const inner: DecodeScope = .{
        .limits = scope.limits,
        .remaining_fields = &scanner.remaining_fields,
        .depth = scope.depth,
    };
    var retain = true;
    while (try scanner.next()) |record| {
        if (ClosedMapValue != null and record.number == 2 and record.value == .varint) {
            if (try scalar.from_wire(ClosedMapValue.?, .enum_value, record.value)) |known| {
                result.value = known;
            } else {
                // Discard the entry, but charge every field to the shared limit.
                retain = false;
            }
            continue;
        }
        try apply_field(T, fields, result, record, inner);
    }
    scope.remaining_fields.* = scanner.remaining_fields;
    return retain;
}

fn apply_field(
    comptime T: type,
    comptime fields: []const schema.FieldSpec,
    result: *T,
    record: wire.Field,
    scope: DecodeScope,
) Error!void {
    inline for (fields) |spec| {
        if (spec.number == record.number) return decode_field(T, spec, result, record.value, scope);
    }
}

fn decode_field(comptime T: type, comptime spec: schema.FieldSpec, result: *T, value: wire.Value, scope: DecodeScope) Error!void {
    const Element = schema.element_type(T, spec);
    const Member = @FieldType(T, spec.field);
    const member = &@field(result, spec.field);
    const kind = comptime schema.kind_wire(spec.kind);
    if (spec.mode == .repeated or spec.mode == .packed_repeated) {
        if (kind != .bytes and value == .bytes) {
            return decode_packed(Element, Member.capacity, spec.kind, member, value.bytes, scope);
        }
    }
    if (value != kind) return;
    switch (spec.mode) {
        .implicit => _ = try decode_value(Element, spec.kind, member, value, scope),
        .optional => try decode_optional(Element, spec.kind, member, value, scope),
        .oneof => try decode_oneof(Member, spec, member, value, scope),
        .repeated, .packed_repeated => try append_value(Element, Member.capacity, spec.kind, member, value, scope),
        .map => try decode_map(Element, Member.capacity, member, value, scope),
    }
}

fn decode_optional(comptime T: type, comptime kind: schema.Kind, result: *?T, value: wire.Value, scope: DecodeScope) Error!void {
    if (result.*) |*present| {
        _ = try decode_value(T, kind, present, value, scope);
        return;
    }
    var decoded: T = if (kind == .message) .{} else undefined;
    if (try decode_value(T, kind, &decoded, value, scope)) result.* = decoded;
}

fn decode_oneof(
    comptime Member: type,
    comptime spec: schema.FieldSpec,
    result: *Member,
    value: wire.Value,
    scope: DecodeScope,
) Error!void {
    const Choice = @typeInfo(Member).optional.child;
    const branch = spec.branch.?;
    const Element = @FieldType(Choice, branch);
    if (result.*) |*present| {
        if (std.meta.activeTag(present.*) == @field(std.meta.Tag(Choice), branch)) {
            _ = try decode_value(Element, spec.kind, &@field(present, branch), value, scope);
            return;
        }
    }
    var decoded: Element = if (spec.kind == .message) .{} else undefined;
    if (try decode_value(Element, spec.kind, &decoded, value, scope)) {
        result.* = @unionInit(Choice, branch, decoded);
    }
}

fn decode_value(comptime T: type, comptime kind: schema.Kind, result: *T, value: wire.Value, scope: DecodeScope) Error!bool {
    if (kind == .message) return decode_message(T, result, value.bytes, try descend(scope), null);
    result.* = (try scalar.from_wire(T, kind, value)) orelse return false;
    return true;
}

fn descend(scope: DecodeScope) Error!DecodeScope {
    if (scope.depth == @min(scope.limits.max_depth, wire.max_depth)) return error.DepthLimit;
    var inner = scope;
    inner.depth += 1;
    return inner;
}

fn decode_packed(
    comptime T: type,
    comptime capacity: usize,
    comptime kind: schema.Kind,
    result: *schema.repeated(T, capacity),
    bytes: []const u8,
    scope: DecodeScope,
) Error!void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const value = try wire.read_value(bytes, &offset, schema.kind_wire(kind), scope.limits.max_field_bytes);
        try append_value(T, capacity, kind, result, value, scope);
    }
}

fn append_value(
    comptime T: type,
    comptime capacity: usize,
    comptime kind: schema.Kind,
    result: *schema.repeated(T, capacity),
    value: wire.Value,
    scope: DecodeScope,
) Error!void {
    var decoded: T = if (kind == .message) .{} else undefined;
    if (!try decode_value(T, kind, &decoded, value, scope)) return;
    if (result.len >= @min(result.items.len, scope.limits.max_repeated)) return error.RepeatedLimit;
    result.items[result.len] = decoded;
    result.len += 1;
}

fn decode_map(
    comptime Entry: type,
    comptime capacity: usize,
    result: *schema.repeated(Entry, capacity),
    value: wire.Value,
    scope: DecodeScope,
) Error!void {
    const Value = @FieldType(Entry, "value");
    const Element = if (@typeInfo(Value) == .optional) @typeInfo(Value).optional.child else Value;
    const ClosedEnum: ?type = if (@typeInfo(Element) == .@"enum" and @typeInfo(Element).@"enum".mode == .exhaustive) Element else null;
    var entry: Entry = .{};
    if (!try decode_message(Entry, &entry, value.bytes, try descend(scope), ClosedEnum)) return;
    const Key = @FieldType(Entry, "key");
    for (result.items[0..result.len]) |*previous| {
        if (!scalar.eql(Key, previous.key, entry.key)) continue;
        previous.* = entry;
        return;
    }
    if (result.len >= @min(result.items.len, scope.limits.max_repeated)) return error.RepeatedLimit;
    result.items[result.len] = entry;
    result.len += 1;
}

const std = @import("std");
const scalar = @import("scalar.zig");
const schema = @import("schema.zig");
const wire = @import("wire.zig");
const Error = wire.Error;

/// Bounded writer into caller-owned storage. Input and output must not overlap.
pub const Encoder = struct {
    output: []u8,
    offset: usize = 0,
    remaining_fields: usize,
    max_message_bytes: usize,
    max_field_bytes: usize,

    pub fn init(output: []u8, limits: wire.Limits) Encoder {
        return .{
            .output = output,
            .remaining_fields = limits.max_fields,
            .max_message_bytes = @min(limits.max_message_bytes, wire.max_message_bytes),
            .max_field_bytes = @min(limits.max_field_bytes, wire.max_message_bytes),
        };
    }

    pub fn written(writer: *const Encoder) []const u8 {
        return writer.output[0..writer.offset];
    }

    /// Appends one record without changing the storage or cursor on error.
    pub fn write(writer: *Encoder, number: u29, value: wire.Value) Error!void {
        if (number == 0) return error.InvalidFieldNumber;
        if (writer.remaining_fields == 0) return error.FieldCountLimit;
        if (value == .bytes and value.bytes.len > writer.max_field_bytes) return error.FieldLengthLimit;

        const key = wire.field_key(number, value);
        const key_len = wire.varint_len(key);
        const len = key_len + wire.value_len(value);
        const dst = try reserve(writer, len);
        wire.write_varint(dst[0..key_len], key_len, key);
        wire.write_value(dst[key_len..], value);
        writer.remaining_fields -= 1;
    }
};

fn reserve(writer: *Encoder, len: usize) Error![]u8 {
    if (len > writer.max_message_bytes - writer.offset) return error.MessageLimit;
    if (len > writer.output.len - writer.offset) return error.NoSpace;
    const start = writer.offset;
    writer.offset += len;
    return writer.output[start..writer.offset];
}

/// Encodes a message with an explicit `T.proto_fields` declaration.
/// A failed encode may modify output. Message slices and output must not overlap.
pub fn encode(comptime T: type, message: *const T, output: []u8, limits: wire.Limits) Error![]const u8 {
    var writer = Encoder.init(output, limits);
    try encode_message(T, message, &writer, .{
        .max_depth = @min(limits.max_depth, wire.max_depth),
        .max_repeated = limits.max_repeated,
    });
    return writer.written();
}

const EncodeScope = struct {
    max_repeated: usize,
    max_depth: u8,
    depth: u8 = 0,
};

fn encode_message(comptime T: type, message: *const T, writer: *Encoder, scope: EncodeScope) Error!void {
    comptime schema.validate(T);
    const fields: []const schema.FieldSpec = T.proto_fields;
    inline for (fields) |spec| {
        try encode_field(T, spec, message, writer, scope);
    }
}

fn encode_field(comptime T: type, comptime spec: schema.FieldSpec, message: *const T, writer: *Encoder, scope: EncodeScope) Error!void {
    const Element = schema.element_type(T, spec);
    const member = &@field(message, spec.field);
    switch (spec.mode) {
        .implicit => {
            const defaults: T = .{};
            if (scalar.eql(Element, member.*, @field(defaults, spec.field))) return;
            try encode_value(Element, spec, member, writer, scope);
        },
        .optional => if (member.*) |*value| try encode_value(Element, spec, value, writer, scope),
        .repeated, .packed_repeated, .map => {
            if (member.len > @min(member.items.len, scope.max_repeated)) return error.RepeatedLimit;
            const items = member.items[0..member.len];
            if (spec.mode == .packed_repeated) return encode_packed(Element, spec, items, writer);
            for (items) |*value| try encode_value(Element, spec, value, writer, scope);
        },
        .oneof => if (member.*) |*choice| {
            const branch = spec.branch.?;
            const Choice = @typeInfo(@FieldType(T, spec.field)).optional.child;
            if (std.meta.activeTag(choice.*) != @field(std.meta.Tag(Choice), branch)) return;
            try encode_value(Element, spec, &@field(choice, branch), writer, scope);
        },
    }
}

fn encode_value(comptime T: type, comptime spec: schema.FieldSpec, value: *const T, writer: *Encoder, scope: EncodeScope) Error!void {
    if (spec.kind != .message) return writer.write(spec.number, try scalar.to_wire(T, spec.kind, value.*));
    if (scope.depth == scope.max_depth) return error.DepthLimit;
    const length_offset = try begin_delimited(writer, spec.number);
    var inner = scope;
    inner.depth += 1;
    try encode_message(T, value, writer, inner);
    try finish_delimited(writer, length_offset);
}

fn encode_packed(comptime T: type, comptime spec: schema.FieldSpec, items: []const T, writer: *Encoder) Error!void {
    if (items.len == 0) return;
    const length_offset = try begin_delimited(writer, spec.number);
    for (items) |item| {
        const value = try scalar.to_wire(T, spec.kind, item);
        const dst = try reserve(writer, wire.value_len(value));
        wire.write_value(dst, value);
    }
    try finish_delimited(writer, length_offset);
}

fn begin_delimited(writer: *Encoder, number: u29) Error!usize {
    if (writer.remaining_fields == 0) return error.FieldCountLimit;
    const key = wire.field_key(number, .bytes);
    const len = wire.varint_len(key);
    const dst = try reserve(writer, len + 1);
    wire.write_varint(dst[0..len], len, key);
    writer.remaining_fields -= 1;
    return writer.offset - 1;
}

fn finish_delimited(writer: *Encoder, length_offset: usize) Error!void {
    const payload_start = length_offset + 1;
    const end = writer.offset;
    const payload_length = end - payload_start;
    if (payload_length > writer.max_field_bytes) return error.FieldLengthLimit;
    const prefix_length = wire.varint_len(payload_length);

    // Reserve one byte up front so even an exactly sized buffer is usable.
    if (prefix_length > 1) {
        _ = try reserve(writer, prefix_length - 1);
        @memmove(writer.output[payload_start + prefix_length - 1 .. writer.offset], writer.output[payload_start..end]);
    }
    wire.write_varint(writer.output[length_offset..], prefix_length, payload_length);
}

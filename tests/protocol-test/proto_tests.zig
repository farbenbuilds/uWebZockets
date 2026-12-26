const std = @import("std");
const proto = @import("uz.proto");

const testing = std.testing;

test "protobuf: canonical varint, UTF-8 length, and fixed width wire records" {
    const golden = "\x08\x96\x01\x12\x07testing\x1d\x00\x00\x80\x3f\x21\x00\x00\x00\x00\x00\x00\xf0\x3f";
    var scanner = try proto.Decoder.init(golden, .{});
    try testing.expectEqual(proto.Field{ .number = 1, .value = .{ .varint = 150 } }, (try scanner.next()).?);
    const borrowed = (try scanner.next()).?;
    try testing.expectEqual(@as(u29, 2), borrowed.number);
    try testing.expectEqualStrings("testing", borrowed.value.bytes);
    try testing.expectEqual(golden[5..].ptr, borrowed.value.bytes.ptr);
    try testing.expectEqual(proto.Field{ .number = 3, .value = .{ .fixed32 = 0x3f800000 } }, (try scanner.next()).?);
    try testing.expectEqual(proto.Field{ .number = 4, .value = .{ .fixed64 = 0x3ff0000000000000 } }, (try scanner.next()).?);
    try testing.expectEqual(null, try scanner.next());

    var storage: [golden.len]u8 = undefined;
    var writer = proto.Encoder.init(&storage, .{});
    try writer.write(1, .{ .varint = 150 });
    try writer.write(2, .{ .bytes = "testing" });
    try writer.write(3, .{ .fixed32 = 0x3f800000 });
    try writer.write(4, .{ .fixed64 = 0x3ff0000000000000 });
    try testing.expectEqualSlices(u8, golden, writer.written());
}

test "protobuf: truncated, non-minimal, overflowing, and invalid wire records" {
    const Case = struct { input: []const u8, err: proto.Error };
    const cases = [_]Case{
        .{ .input = "\x08\x80", .err = error.Truncated },
        .{ .input = "\x08\x80\x00", .err = error.OverlongVarint },
        .{ .input = "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x02", .err = error.VarintOverflow },
        .{ .input = "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x81", .err = error.VarintOverflow },
        .{ .input = "\x12\x05abcd", .err = error.Truncated },
        .{ .input = "\x0d\x00\x00\x00", .err = error.Truncated },
        .{ .input = "\x00\x01", .err = error.InvalidFieldNumber },
        .{ .input = "\x80\x80\x80\x80\x10\x01", .err = error.InvalidFieldNumber },
        .{ .input = "\x0e", .err = error.InvalidWireType },
        .{ .input = "\x0b\x0c", .err = error.InvalidWireType },
    };
    for (cases) |case| {
        var scanner = try proto.Decoder.init(case.input, .{});
        try testing.expectError(case.err, scanner.next());
        try testing.expectError(case.err, scanner.next());
    }
}

test "protobuf: wire size, field, and output bounds fail before commit" {
    try testing.expectError(error.MessageLimit, proto.Decoder.init("\x08\x01", .{ .max_message_bytes = 1 }));
    var limited_bytes = try proto.Decoder.init("\x0a\x04data", .{ .max_field_bytes = 3 });
    try testing.expectError(error.FieldLengthLimit, limited_bytes.next());
    var limited_fields = try proto.Decoder.init("\x08\x01\x10\x02", .{ .max_fields = 1 });
    _ = try limited_fields.next();
    try testing.expectError(error.FieldCountLimit, limited_fields.next());

    var storage = @as([6]u8, @splat(0xaa));
    var writer = proto.Encoder.init(&storage, .{ .max_field_bytes = 3, .max_fields = 2 });
    try writer.write(1, .{ .varint = 150 });
    try testing.expectError(error.InvalidFieldNumber, writer.write(0, .{ .varint = 0 }));
    try testing.expectError(error.FieldLengthLimit, writer.write(2, .{ .bytes = "data" }));
    try testing.expectError(error.NoSpace, writer.write(2, .{ .bytes = "ok" }));
    try testing.expectEqualSlices(u8, "\x08\x96\x01\xaa\xaa\xaa", &storage);
    try writer.write(2, .{ .varint = 0 });
    try testing.expectError(error.FieldCountLimit, writer.write(3, .{ .varint = 0 }));
    try testing.expectEqualSlices(u8, "\x08\x96\x01\x10\x00", writer.written());
}

const Small = struct {
    value: i32 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 1, .field = "value", .kind = .int32 }};
};

const Golden = struct {
    label: []const u8 = "",
    parent: ?Small = null,
    values: proto.repeated(i32, 4) = .{},

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 2, .field = "label", .kind = .string },
        .{ .number = 3, .field = "parent", .kind = .message, .mode = .optional },
        .{ .number = 5, .field = "values", .kind = .int32, .mode = .packed_repeated },
    };
};

test "protobuf: published singular, embedded, and packed encoding vectors" {
    const golden = "\x12\x07testing\x1a\x03\x08\x96\x01\x2a\x03\x01\x02\x03";
    const parsed = try proto.decode(Golden, golden, .{});
    try testing.expectEqualStrings("testing", parsed.label);
    try testing.expectEqual(golden[2..].ptr, parsed.label.ptr);
    try testing.expectEqual(@as(i32, 150), parsed.parent.?.value);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, parsed.values.items[0..parsed.values.len]);

    var output: [golden.len]u8 = undefined;
    try testing.expectEqualSlices(u8, golden, try proto.encode(Golden, &parsed, &output, .{}));
}

test "protobuf: accepts multiple packed records and unpacked numeric occurrences" {
    const input = "\x28\x01\x12\x01x\x2a\x02\x02\x03\x28\x04";
    const parsed = try proto.decode(Golden, input, .{});
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3, 4 }, parsed.values.items[0..parsed.values.len]);
    try testing.expectError(error.RepeatedLimit, proto.decode(Golden, input, .{ .max_repeated = 3 }));
    try testing.expectError(error.RepeatedLimit, proto.decode(Golden, input ++ "\x28\x05", .{}));
    try testing.expectError(error.Truncated, proto.decode(Golden, "\x2a\x01\x80", .{}));
}

test "protobuf: typed length, depth, aggregate fields, and output bounds" {
    const input = "\x1a\x02\x08\x01\x38\x01";
    try testing.expectError(error.DepthLimit, proto.decode(Golden, input, .{ .max_depth = 0 }));
    try testing.expectError(error.FieldCountLimit, proto.decode(Golden, input, .{ .max_fields = 2 }));
    try testing.expectError(error.FieldLengthLimit, proto.decode(Golden, "\x3a\x02xx", .{ .max_field_bytes = 1 }));
    try testing.expectError(error.InvalidUtf8, proto.decode(Golden, "\x12\x01\xff", .{}));

    const parsed = try proto.decode(Golden, input, .{ .max_fields = 3 });
    var output: [4]u8 = undefined;
    try testing.expectEqualSlices(u8, input[0..4], try proto.encode(Golden, &parsed, &output, .{ .max_fields = 2 }));
    try testing.expectError(error.DepthLimit, proto.encode(Golden, &parsed, &output, .{ .max_depth = 0 }));
    try testing.expectError(error.FieldCountLimit, proto.encode(Golden, &parsed, &output, .{ .max_fields = 1 }));
    try testing.expectError(error.FieldLengthLimit, proto.encode(Golden, &parsed, &output, .{ .max_field_bytes = 1 }));
    try testing.expectError(error.MessageLimit, proto.encode(Golden, &parsed, &output, .{ .max_message_bytes = 3 }));
    try testing.expectError(error.NoSpace, proto.encode(Golden, &parsed, output[0..3], .{}));
    try testing.expectError(error.InvalidUtf8, proto.encode(Golden, &.{ .label = "\xff" }, &output, .{}));
}

const Phase = enum(i32) { none = 0, ready = 2 };
const OpenPhase = enum(i32) { none = 0, _ };

const ScalarVector = struct {
    negative: i32 = 0,
    minimum: i64 = 0,
    limit32: u32 = 0,
    limit64: u64 = 0,
    zigzag32: i32 = 0,
    zigzag64: i64 = 0,
    active: bool = false,
    state: Phase = .none,
    open_state: OpenPhase = .none,
    fixed32: u32 = 0,
    fixed64: u64 = 0,
    signed_fixed32: i32 = 0,
    signed_fixed64: i64 = 0,
    single: f32 = 0,
    double: f64 = 0,
    bytes: []const u8 = "",

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "negative", .kind = .int32 },
        .{ .number = 2, .field = "minimum", .kind = .int64 },
        .{ .number = 3, .field = "limit32", .kind = .uint32 },
        .{ .number = 4, .field = "limit64", .kind = .uint64 },
        .{ .number = 5, .field = "zigzag32", .kind = .sint32 },
        .{ .number = 6, .field = "zigzag64", .kind = .sint64 },
        .{ .number = 7, .field = "active", .kind = .boolean },
        .{ .number = 8, .field = "state", .kind = .enum_value },
        .{ .number = 9, .field = "open_state", .kind = .enum_value },
        .{ .number = 10, .field = "fixed32", .kind = .fixed32 },
        .{ .number = 11, .field = "fixed64", .kind = .fixed64 },
        .{ .number = 12, .field = "signed_fixed32", .kind = .sfixed32 },
        .{ .number = 13, .field = "signed_fixed64", .kind = .sfixed64 },
        .{ .number = 14, .field = "single", .kind = .float },
        .{ .number = 15, .field = "double", .kind = .double },
        .{ .number = 16, .field = "bytes", .kind = .bytes },
    };
};

test "protobuf: scalar canonical encodings preserve sign and maximum values" {
    const value: ScalarVector = .{
        .negative = -1,
        .minimum = std.math.minInt(i64),
        .limit32 = std.math.maxInt(u32),
        .limit64 = std.math.maxInt(u64),
        .zigzag32 = std.math.minInt(i32),
        .zigzag64 = std.math.minInt(i64),
        .active = true,
        .state = .ready,
        .open_state = @fromBackingInt(@intCast(17)),
        .fixed32 = 0xffffffff,
        .fixed64 = 0x0123456789abcdef,
        .signed_fixed32 = -2,
        .signed_fixed64 = -2,
        .single = -0.0,
        .double = -1.25,
        .bytes = "\x00\xff",
    };
    const golden = "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" ++
        "\x10\x80\x80\x80\x80\x80\x80\x80\x80\x80\x01" ++
        "\x18\xff\xff\xff\xff\x0f" ++
        "\x20\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" ++
        "\x28\xff\xff\xff\xff\x0f" ++
        "\x30\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" ++
        "\x38\x01\x40\x02\x48\x11\x55\xff\xff\xff\xff" ++
        "\x59\xef\xcd\xab\x89\x67\x45\x23\x01\x65\xfe\xff\xff\xff" ++
        "\x69\xfe\xff\xff\xff\xff\xff\xff\xff\x75\x00\x00\x00\x80" ++
        "\x79\x00\x00\x00\x00\x00\x00\xf4\xbf\x82\x01\x02\x00\xff";
    var output: [golden.len]u8 = undefined;
    try testing.expectEqualSlices(u8, golden, try proto.encode(ScalarVector, &value, &output, .{}));
    const parsed = try proto.decode(ScalarVector, golden, .{});
    try testing.expectEqualDeep(value, parsed);
    try testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(parsed.single)));
}

test "protobuf: closed enums ignore unknown values and booleans accept nonzero" {
    const message = try proto.decode(ScalarVector, "\x40\x02\x40\x17\x38\x02", .{});
    try testing.expectEqual(Phase.ready, message.state);
    try testing.expect(message.active);
    try testing.expectEqual(Phase.none, (try proto.decode(ScalarVector, "\x40\x17", .{})).state);
}

fn enum_entries(comptime Value: type, comptime default_value: Value, comptime mode: proto.Mode) type {
    const Entry = struct {
        key: u32 = 0,
        value: Value = default_value,

        pub const proto_fields: []const proto.FieldSpec = &.{
            .{ .number = 1, .field = "key", .kind = .uint32 },
            .{ .number = 2, .field = "value", .kind = .enum_value, .mode = mode },
        };
    };
    return proto.repeated(Entry, 2);
}

const EnumMaps = struct {
    closed: enum_entries(Phase, .none, .implicit) = .{},
    optional: enum_entries(?Phase, null, .optional) = .{},
    open: enum_entries(OpenPhase, .none, .implicit) = .{},

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "closed", .kind = .message, .mode = .map },
        .{ .number = 2, .field = "optional", .kind = .message, .mode = .map },
        .{ .number = 3, .field = "open", .kind = .message, .mode = .map },
    };
};

test "protobuf: closed enum maps discard entries containing unknown numerals" {
    const known = "\x0a\x04\x08\x01\x10\x02";
    const duplicate_unknown = "\x0a\x04\x08\x01\x10\x17";
    const parsed = try proto.decode(EnumMaps, known ++ duplicate_unknown, .{});
    try testing.expectEqual(1, parsed.closed.len);
    try testing.expectEqual(Phase.ready, parsed.closed.items[0].value);

    const early_unknown = "\x0a\x06\x08\x02\x10\x17\x10\x02";
    try testing.expectError(error.FieldCountLimit, proto.decode(EnumMaps, early_unknown, .{ .max_fields = 3 }));
    const discarded = early_unknown ++ "\x0a\x06\x08\x03\x10\x02\x10\x17";
    const absent = "\x0a\x02\x08\x04";
    const last_known = "\x0a\x06\x08\x05\x10\x00\x10\x02";
    const remaining = try proto.decode(EnumMaps, discarded ++ absent ++ last_known, .{});
    try testing.expectEqual(2, remaining.closed.len);
    try testing.expectEqual(4, remaining.closed.items[0].key);
    try testing.expectEqual(Phase.none, remaining.closed.items[0].value);
    try testing.expectEqual(5, remaining.closed.items[1].key);
    try testing.expectEqual(Phase.ready, remaining.closed.items[1].value);

    const other = try proto.decode(EnumMaps, "\x12\x04\x08\x01\x10\x17\x12\x02\x08\x02\x1a\x04\x08\x01\x10\x17", .{});
    try testing.expectEqual(1, other.optional.len);
    try testing.expectEqual(2, other.optional.items[0].key);
    try testing.expectEqual(null, other.optional.items[0].value);
    try testing.expectEqual(1, other.open.len);
    try testing.expectEqual(23, @backingInt(other.open.items[0].value));
}

const MapEntry = struct {
    key: []const u8 = "",
    value: i32 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "key", .kind = .string },
        .{ .number = 2, .field = "value", .kind = .int32 },
    };
};

const Nested = struct {
    first: u32 = 0,
    second: u32 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "first", .kind = .uint32 },
        .{ .number = 2, .field = "second", .kind = .uint32 },
    };
};

const Choice = union(enum) { name: []const u8, nested: Nested };

const Shapes = struct {
    identifier: ?u32 = null,
    choice: ?Choice = null,
    entries: proto.repeated(MapEntry, 2) = .{},
    names: proto.repeated([]const u8, 2) = .{},
    nested: ?Nested = null,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "identifier", .kind = .uint32, .mode = .optional },
        .{ .number = 2, .field = "choice", .kind = .string, .mode = .oneof, .branch = "name" },
        .{ .number = 3, .field = "choice", .kind = .message, .mode = .oneof, .branch = "nested" },
        .{ .number = 4, .field = "entries", .kind = .message, .mode = .map },
        .{ .number = 5, .field = "names", .kind = .string, .mode = .repeated },
        .{ .number = 6, .field = "nested", .kind = .message, .mode = .optional },
    };
};

test "protobuf: presence, oneof merge, map duplicates, and unknown fields" {
    const input = "\x08\x00\x1a\x02\x08\x07\x12\x01n\x1a\x02\x08\x05\x1a\x02\x10\x06" ++
        "\x22\x05\x0a\x01a\x10\x01\x22\x05\x0a\x01a\x10\x02\x22\x00" ++
        "\x2a\x01x\x32\x02\x08\x07\x2a\x01y\x32\x02\x10\x08\x38\x09\x0a\x01z";
    const parsed = try proto.decode(Shapes, input, .{});
    try testing.expectEqual(@as(?u32, 0), parsed.identifier);
    try testing.expectEqual(Nested{ .first = 5, .second = 6 }, parsed.choice.?.nested);
    try testing.expectEqual(Nested{ .first = 7, .second = 8 }, parsed.nested.?);
    try testing.expectEqual(@as(usize, 2), parsed.entries.len);
    try testing.expectEqualDeep(MapEntry{ .key = "a", .value = 2 }, parsed.entries.items[0]);
    try testing.expectEqualDeep(MapEntry{}, parsed.entries.items[1]);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "x", "y" }), parsed.names.items[0..parsed.names.len]);
    try testing.expectError(error.RepeatedLimit, proto.decode(Shapes, input, .{ .max_repeated = 1 }));
    try testing.expectError(error.RepeatedLimit, proto.decode(Shapes, input ++ "\x22\x03\x0a\x01b", .{}));

    const golden = "\x08\x00\x1a\x04\x08\x05\x10\x06\x22\x05\x0a\x01a\x10\x02" ++
        "\x22\x00\x2a\x01x\x2a\x01y\x32\x04\x08\x07\x10\x08";
    var output: [golden.len]u8 = undefined;
    try testing.expectEqualSlices(u8, golden, try proto.encode(Shapes, &parsed, &output, .{}));
    try testing.expectError(error.RepeatedLimit, proto.encode(Shapes, &parsed, &output, .{ .max_repeated = 1 }));
    try testing.expectEqual(null, (try proto.decode(Shapes, "", .{})).identifier);
}

const Delimited = struct {
    parent: ?Golden = null,

    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 1, .field = "parent", .kind = .message, .mode = .optional }};
};

test "protobuf: nested multibyte lengths fit exactly sized caller storage" {
    const payload = &@as([128]u8, @splat('x'));
    const golden = "\x0a\x83\x01\x12\x80\x01" ++ payload.*;
    var output: [golden.len]u8 = undefined;
    const value: Delimited = .{ .parent = .{ .label = payload } };
    try testing.expectEqualSlices(u8, golden, try proto.encode(Delimited, &value, &output, .{}));
    try testing.expectError(error.NoSpace, proto.encode(Delimited, &value, output[0 .. output.len - 1], .{}));
    const parsed = try proto.decode(Delimited, golden, .{});
    try testing.expectEqualStrings(value.parent.?.label, parsed.parent.?.label);
}

const PackedFixed = struct {
    values: proto.repeated(u32, 2) = .{},

    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 1, .field = "values", .kind = .fixed32, .mode = .repeated }};
};

test "protobuf: expanded fixed-size declaration also accepts packed input" {
    const parsed = try proto.decode(PackedFixed, "\x0a\x08\x01\x00\x00\x00\x02\x00\x00\x00", .{});
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, parsed.values.items[0..parsed.values.len]);
    try testing.expectError(error.Truncated, proto.decode(PackedFixed, "\x0a\x03\x01\x00\x00", .{}));
    const golden = "\x0d\x01\x00\x00\x00\x0d\x02\x00\x00\x00";
    var output: [golden.len]u8 = undefined;
    try testing.expectEqualSlices(u8, golden, try proto.encode(PackedFixed, &parsed, &output, .{}));
}

const Span = struct {
    trace_id: []const u8 = "",
    span_id: []const u8 = "",
    name: []const u8 = "",
    kind: i32 = 0,
    started: u64 = 0,
    ended: u64 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "trace_id", .kind = .bytes },
        .{ .number = 2, .field = "span_id", .kind = .bytes },
        .{ .number = 5, .field = "name", .kind = .string },
        .{ .number = 6, .field = "kind", .kind = .enum_value },
        .{ .number = 7, .field = "started", .kind = .fixed64 },
        .{ .number = 8, .field = "ended", .kind = .fixed64 },
    };
};

const ScopeSpans = struct {
    spans: proto.repeated(Span, 1) = .{},

    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 2, .field = "spans", .kind = .message, .mode = .repeated }};
};

const ResourceSpans = struct {
    scopes: proto.repeated(ScopeSpans, 1) = .{},

    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 2, .field = "scopes", .kind = .message, .mode = .repeated }};
};

const ExportTraceServiceRequest = struct {
    resources: proto.repeated(ResourceSpans, 1) = .{},

    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 1, .field = "resources", .kind = .message, .mode = .repeated }};
};

test "protobuf: OTLP ExportTraceServiceRequest payload uses the same codec" {
    const trace_id = "0123456789abcdef";
    const span_id = "12345678";
    const span: Span = .{ .trace_id = trace_id, .span_id = span_id, .name = "echo", .kind = 2, .started = 1, .ended = 2 };
    const scope: ScopeSpans = .{ .spans = .{ .items = .{span}, .len = 1 } };
    const resource: ResourceSpans = .{ .scopes = .{ .items = .{scope}, .len = 1 } };
    const message: ExportTraceServiceRequest = .{ .resources = .{ .items = .{resource}, .len = 1 } };
    const golden = "\x0a\x3a\x12\x38\x12\x36\x0a\x10" ++ trace_id ++ "\x12\x08" ++ span_id ++
        "\x2a\x04echo\x30\x02\x39\x01\x00\x00\x00\x00\x00\x00\x00\x41\x02\x00\x00\x00\x00\x00\x00\x00";
    var output: [golden.len]u8 = undefined;
    const limits: proto.Limits = .{ .max_fields = 9, .max_depth = 3, .max_repeated = 1 };
    try testing.expectEqualSlices(u8, golden, try proto.encode(ExportTraceServiceRequest, &message, &output, limits));
    const parsed = try proto.decode(ExportTraceServiceRequest, golden, limits);
    try testing.expectEqualDeep(message, parsed);
    try testing.expectEqual(golden[8..].ptr, parsed.resources.items[0].scopes.items[0].spans.items[0].trace_id.ptr);
}

test "fuzz: bounded protobuf schemas normalize to stable wire records" {
    try testing.fuzz({}, fuzz_proto, .{ .corpus = &.{
        "",
        "\x08\x80",
        "\x08\x80\x00",
        "\x08\x00\x1a\x02\x10\x01\x22\x03\x0a\x01a\x2a\x01y",
        "\x28\x01\x12\x01x\x2a\x02\x02\x03\x28\x04",
        &@as([64]u8, @splat(0xff)),
    } });
}

fn fuzz_proto(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var input: [128]u8 = undefined;
    const length = smith.sliceWeightedBytes(&input, &.{
        .rangeAtMost(u8, 0, 255, 4),
        .rangeAtMost(u8, 0, 31, 4),
        .value(u8, 0xff, 4),
    });
    try check_normalization(Golden, input[0..length]);
    try check_normalization(Shapes, input[0..length]);
}

fn check_normalization(comptime T: type, input: []const u8) !void {
    const limits: proto.Limits = .{ .max_message_bytes = 512, .max_field_bytes = 128, .max_fields = 64 };
    // Invalid candidates are expected. Successful ones have a stable normalized encoding.
    const parsed = proto.decode(T, input, limits) catch return;
    var storage: [512]u8 = undefined;
    const encoded = try proto.encode(T, &parsed, &storage, limits);
    const reparsed = try proto.decode(T, encoded, limits);
    var second: [512]u8 = undefined;
    try testing.expectEqualSlices(u8, encoded, try proto.encode(T, &reparsed, &second, limits));
}

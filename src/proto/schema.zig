//! Explicit comptime mappings between named Zig fields and protobuf tags.

const std = @import("std");
const wire = @import("wire.zig");

/// Protobuf interpretation of a field's wire value.
pub const Kind = enum {
    int32,
    int64,
    uint32,
    uint64,
    sint32,
    sint64,
    boolean,
    enum_value,
    fixed32,
    fixed64,
    sfixed32,
    sfixed64,
    float,
    double,
    bytes,
    string,
    message,
};

/// Presence and storage contract for one mapped field.
pub const Mode = enum { implicit, optional, repeated, packed_repeated, map, oneof };

/// A numbered schema entry declared on the corresponding Zig message type.
pub const FieldSpec = struct {
    number: u29,
    field: []const u8,
    kind: Kind,
    mode: Mode = .implicit,
    branch: ?[]const u8 = null,
};

/// Inline repeated storage with a caller-chosen capacity and no allocator.
pub fn repeated(comptime T: type, comptime max_items: usize) type {
    return struct {
        pub const Element = T;
        pub const capacity = max_items;

        items: [max_items]T = undefined,
        len: usize = 0,
    };
}

pub fn kind_wire(kind: Kind) wire.WireType {
    return switch (kind) {
        .int32, .int64, .uint32, .uint64, .sint32, .sint64, .boolean, .enum_value => .varint,
        .fixed32, .sfixed32, .float => .fixed32,
        .fixed64, .sfixed64, .double => .fixed64,
        .bytes, .string, .message => .bytes,
    };
}

pub fn element_type(comptime T: type, comptime spec: FieldSpec) type {
    const Member = @FieldType(T, spec.field);
    return switch (spec.mode) {
        .implicit => Member,
        .optional => optional_child(Member),
        .repeated, .packed_repeated, .map => repeated_child(Member),
        .oneof => oneof_child(Member, spec.branch orelse @compileError("protobuf oneof requires a branch name")),
    };
}

fn optional_child(comptime Member: type) type {
    if (@typeInfo(Member) != .optional) @compileError("protobuf explicit presence requires an optional Zig field");
    return @typeInfo(Member).optional.child;
}

fn repeated_child(comptime Member: type) type {
    if (@typeInfo(Member) != .@"struct" or !@hasDecl(Member, "Element") or !@hasDecl(Member, "capacity")) {
        @compileError("protobuf repeated and map fields require proto.repeated storage");
    }
    if (Member != repeated(Member.Element, Member.capacity)) {
        @compileError("protobuf repeated and map fields require proto.repeated storage");
    }
    return Member.Element;
}

fn oneof_child(comptime Member: type, comptime branch: []const u8) type {
    const Choice = optional_child(Member);
    if (@typeInfo(Choice) != .@"union" or @typeInfo(Choice).@"union".tag_type == null) {
        @compileError("protobuf oneof requires an optional tagged union");
    }
    if (!@hasField(Choice, branch)) @compileError("protobuf oneof branch is absent from the Zig union");
    return @FieldType(Choice, branch);
}

pub fn validate(comptime T: type) void {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "proto_fields")) {
        @compileError("protobuf messages require a struct with an explicit proto_fields schema");
    }
    const fields: []const FieldSpec = T.proto_fields;
    // Duplicate validation compares pairs, including oneof branches that share a member.
    const comparisons = fields.len * fields.len;
    @setEvalBranchQuota(@intCast(@min(10_000 + comparisons * 20, std.math.maxInt(u32))));
    const defaults: T = .{};
    for (fields, 0..) |spec, index| {
        if (spec.number == 0 or (spec.number >= 19000 and spec.number <= 19999)) {
            @compileError("protobuf schema has an invalid field number");
        }
        if (!@hasField(T, spec.field)) @compileError("protobuf schema names a missing Zig field");
        if (spec.mode != .oneof and spec.branch != null) @compileError("only a protobuf oneof may name a branch");

        const Element = element_type(T, spec);
        validate_kind(Element, spec.kind);
        switch (spec.mode) {
            .implicit => {
                if (spec.kind == .message) @compileError("singular protobuf messages require optional presence");
                if (spec.kind == .string and !std.unicode.utf8ValidateSlice(@field(defaults, spec.field))) {
                    @compileError("protobuf string defaults must be valid UTF-8");
                }
            },
            .optional => if (@field(defaults, spec.field) != null) @compileError("protobuf optional defaults must be null"),
            .repeated, .packed_repeated, .map => {
                if (@field(defaults, spec.field).len != 0) @compileError("protobuf repeated defaults must be empty");
                if (spec.mode == .packed_repeated and kind_wire(spec.kind) == .bytes) {
                    @compileError("protobuf cannot pack length-delimited values");
                }
                if (spec.mode == .map) validate_map(Element, spec.kind);
            },
            .oneof => {
                if (@field(defaults, spec.field) != null) @compileError("protobuf oneof default must be null");
                validate_oneof(T, spec.field);
            },
        }
        for (fields[0..index]) |previous| verify_unique(previous, spec);
    }
}

fn validate_kind(comptime T: type, comptime kind: Kind) void {
    const valid = switch (kind) {
        .int32, .sint32, .sfixed32 => T == i32,
        .int64, .sint64, .sfixed64 => T == i64,
        .uint32, .fixed32 => T == u32,
        .uint64, .fixed64 => T == u64,
        .boolean => T == bool,
        .float => T == f32,
        .double => T == f64,
        .bytes, .string => T == []const u8,
        .message => @typeInfo(T) == .@"struct" and @hasDecl(T, "proto_fields"),
        .enum_value => T == i32 or (@typeInfo(T) == .@"enum" and @typeInfo(T).@"enum".tag_type == i32),
    };
    if (!valid) @compileError("protobuf field type does not match its schema kind");
}

fn validate_oneof(comptime T: type, comptime field_name: []const u8) void {
    const Choice = optional_child(@FieldType(T, field_name));
    for (@typeInfo(Choice).@"union".fields) |branch| {
        if (!oneof_branch_mapped(T.proto_fields, field_name, branch.name)) {
            @compileError("protobuf oneof requires one field number for each Zig union branch");
        }
    }
}

fn oneof_branch_mapped(comptime fields: []const FieldSpec, comptime field_name: []const u8, comptime branch: []const u8) bool {
    for (fields) |spec| {
        if (spec.mode != .oneof or !std.mem.eql(u8, spec.field, field_name)) continue;
        if (std.mem.eql(u8, spec.branch orelse continue, branch)) return true;
    }
    return false;
}

fn verify_unique(comptime previous: FieldSpec, comptime spec: FieldSpec) void {
    if (previous.number == spec.number) @compileError("duplicate protobuf field number");
    if (!std.mem.eql(u8, previous.field, spec.field)) return;
    if (previous.mode != .oneof or spec.mode != .oneof) @compileError("duplicate protobuf Zig field mapping");
    if (std.mem.eql(u8, previous.branch.?, spec.branch.?)) @compileError("duplicate protobuf oneof branch mapping");
}

fn validate_map(comptime Entry: type, comptime kind: Kind) void {
    if (kind != .message) @compileError("protobuf map entries must be messages");
    const fields: []const FieldSpec = Entry.proto_fields;
    if (fields.len != 2) @compileError("protobuf map entries require two fields");
    const key = if (fields[0].number == 1) fields[0] else fields[1];
    const value = if (fields[0].number == 1) fields[1] else fields[0];
    if (key.number != 1 or key.mode != .implicit or !std.mem.eql(u8, key.field, "key")) {
        @compileError("protobuf map keys must be implicit field 1 named key");
    }
    if (value.number != 2 or !std.mem.eql(u8, value.field, "value")) {
        @compileError("protobuf map values must be field 2 named value");
    }
    if (value.mode != .implicit and value.mode != .optional) {
        @compileError("protobuf map values must be implicit or optional");
    }
    switch (key.kind) {
        .int32, .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64, .boolean, .string => {},
        else => @compileError("protobuf map keys must be integers, booleans, or strings"),
    }
}

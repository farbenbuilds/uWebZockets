//! Explicit, closed JSON Schema declarations shared by OpenAPI and MCP.
const std = @import("std");

pub const max_depth = 8;
pub const max_nodes = 64;
pub const max_fields = 16;
pub const max_key_bytes = 64;
pub const max_value_bytes = 64 * 1024;

/// One object member. All names and descendant declarations are borrowed.
pub const Field = struct {
    name: []const u8,
    schema: Schema,
    required: bool = true,
};

/// JSON Schema string lengths count Unicode scalar values.
pub const String = struct {
    min_length: ?u32 = null,
    max_length: ?u32 = null,
};

/// Inclusive integer bounds.
pub const Integer = struct {
    minimum: ?i64 = null,
    maximum: ?i64 = null,
};

/// Inclusive finite floating-point bounds.
pub const Number = struct {
    minimum: ?f64 = null,
    maximum: ?f64 = null,
};

/// Closed objects reject unknown fields. Arrays have a single element schema.
pub const Schema = union(enum) {
    object: []const Field,
    array: *const Schema,
    string: String,
    integer: Integer,
    number: Number,
    boolean,
};

const DeclarationError = error{InvalidSchema};
const ValueError = std.json.Scanner.NextError || error{InvalidValue};
// Scanner uses a BitStack for containers and a growable byte list for escaped
// keys. Both include the target-dependent ArrayList capacity increment.
const stack_scratch_bytes = std.ArrayList(u8).growCapacity(@divCeil(max_depth + 1, 8));
const key_scratch_bytes = std.ArrayList(u8).growCapacity(max_key_bytes);

/// Checks the entire declaration before registration, including shared subtrees.
pub fn validate(declaration: Schema) DeclarationError!void {
    var remaining: usize = max_nodes;
    try check_declaration(declaration, 1, &remaining);
}

fn check_declaration(declaration: Schema, depth: usize, remaining: *usize) DeclarationError!void {
    if (depth > max_depth or remaining.* == 0) return error.InvalidSchema;
    remaining.* -= 1;
    switch (declaration) {
        .object => |fields| {
            if (fields.len > max_fields) return error.InvalidSchema;
            for (fields, 0..) |field, index| {
                try check_key(field.name, fields[0..index]);
                try check_declaration(field.schema, depth + 1, remaining);
            }
        },
        .array => |item| try check_declaration(item.*, depth + 1, remaining),
        .string => |bounds| {
            if ((bounds.min_length orelse 0) > (bounds.max_length orelse max_value_bytes)) {
                return error.InvalidSchema;
            }
        },
        .integer => |bounds| {
            const minimum = bounds.minimum orelse std.math.minInt(i64);
            if (minimum > (bounds.maximum orelse std.math.maxInt(i64))) return error.InvalidSchema;
        },
        .number => |bounds| {
            const minimum = bounds.minimum orelse -std.math.floatMax(f64);
            const maximum = bounds.maximum orelse std.math.floatMax(f64);
            if (!std.math.isFinite(minimum)) return error.InvalidSchema;
            if (!std.math.isFinite(maximum)) return error.InvalidSchema;
            if (minimum > maximum) return error.InvalidSchema;
        },
        .boolean => {},
    }
}

fn check_key(key: []const u8, previous: []const Field) DeclarationError!void {
    if (key.len == 0 or key.len > max_key_bytes) return error.InvalidSchema;
    if (!public_text(key)) return error.InvalidSchema;
    for (previous) |field| if (std.mem.eql(u8, field.name, key)) return error.InvalidSchema;
}

/// Catches common copy/paste mistakes in bounded metadata and schema keys.
/// Only the application can decide whether a value is safe to publish.
pub fn public_text(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (std.ascii.isControl(byte)) return false;
    for ([_][]const u8{
        "://",       "authorization:", "bearer ", "cookie:",     "api_key=", "api-key=",
        "password=", "secret=",        "token=",  "-----BEGIN ",
    }) |marker| {
        if (std.ascii.findIgnoreCase(text, marker) != null) return false;
    }
    return true;
}

/// Route and OpenAPI path parameter names correspond to top-level properties.
pub fn path_field(input: ?Schema, name: []const u8) ?*const Field {
    const declared = input orelse return null;
    if (declared != .object or declared.object.len > max_fields) return null;
    for (declared.object) |*field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    return null;
}

/// Every capture must be present in the validated object before dispatch.
pub fn validate_parameters(input: ?Schema, path: []const u8) DeclarationError!void {
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment[0] != ':' and segment[0] != '*') continue;
        const capture = path_field(input, segment[1..]) orelse return error.InvalidSchema;
        if (!capture.required) return error.InvalidSchema;
        switch (capture.schema) {
            .integer, .number => {},
            .string => |bounds| if (bounds.max_length == 0) return error.InvalidSchema,
            else => return error.InvalidSchema,
        }
    }
}

/// Emits a JSON Schema document without accepting unchecked JSON fragments.
pub fn write(writer: *std.Io.Writer, declaration: Schema) !void {
    try validate(declaration);
    try write_schema(writer, declaration);
}

/// MCP tool inputs are objects even when the corresponding HTTP body is scalar.
pub fn write_input(writer: *std.Io.Writer, input: ?Schema) !void {
    const declared = input orelse Schema{ .object = &.{} };
    try validate(declared);
    if (declared == .object) return write_schema(writer, declared);
    try write_schema(writer, .{ .object = &.{.{ .name = "input", .schema = declared }} });
}

fn write_schema(writer: *std.Io.Writer, declaration: Schema) std.Io.Writer.Error!void {
    try writer.print("{{\"type\":\"{s}\"", .{@tagName(declaration)});
    switch (declaration) {
        .object => |fields| try write_fields(writer, fields),
        .array => |item| {
            try writer.writeAll(",\"items\":");
            try write_schema(writer, item.*);
        },
        .integer => |bounds| {
            if (bounds.minimum) |min| try writer.print(",\"minimum\":{d}", .{min});
            if (bounds.maximum) |max| try writer.print(",\"maximum\":{d}", .{max});
        },
        .number => |bounds| {
            if (bounds.minimum) |min| try writer.print(",\"minimum\":{d}", .{min});
            if (bounds.maximum) |max| try writer.print(",\"maximum\":{d}", .{max});
        },
        .string => |bounds| {
            if (bounds.min_length) |min| try writer.print(",\"minLength\":{d}", .{min});
            if (bounds.max_length) |max| try writer.print(",\"maxLength\":{d}", .{max});
        },
        .boolean => {},
    }
    try writer.writeByte('}');
}

fn write_fields(writer: *std.Io.Writer, fields: []const Field) std.Io.Writer.Error!void {
    try writer.writeAll(",\"properties\":{");
    for (fields, 0..) |field, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print("{f}:", .{std.json.fmt(field.name, .{})});
        try write_schema(writer, field.schema);
    }
    try writer.writeAll("},\"additionalProperties\":false,\"required\":[");
    var first = true;
    for (fields) |field| {
        if (!field.required) continue;
        if (!first) try writer.writeByte(',');
        try writer.print("{f}", .{std.json.fmt(field.name, .{})});
        first = false;
    }
    try writer.writeByte(']');
}

/// Returns the validated HTTP body borrowed directly from the MCP arguments.
pub fn arguments(input: ?Schema, raw: []const u8) error{InvalidArguments}![]const u8 {
    const declared = input orelse Schema{ .object = &.{} };
    return read_document(declared, raw, declared != .object) catch error.InvalidArguments;
}

/// A missing output declaration promises no structured result.
pub fn validate_output(output: ?Schema, raw: []const u8) error{InvalidOutput}!void {
    const declared = output orelse return;
    if (declared != .object) return error.InvalidOutput;
    _ = read_document(declared, raw, false) catch return error.InvalidOutput;
}

fn read_document(declared: Schema, raw: []const u8, wrapped: bool) ValueError![]const u8 {
    if (raw.len > max_value_bytes) return error.InvalidValue;
    var scratch: [stack_scratch_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), raw);
    defer scanner.deinit();
    if (wrapped) {
        if (try scanner.next() != .object_begin) return error.InvalidValue;
        var key: [key_scratch_bytes]u8 = undefined;
        if (!std.mem.eql(u8, try read_key(&scanner, &key), "input")) return error.InvalidValue;
        // Advance over the colon and whitespace before borrowing the value.
        _ = try scanner.peekNextTokenType();
    }
    const start = scanner.cursor;
    try read_value(&scanner, declared, 1);
    const end = scanner.cursor;
    if (wrapped and try scanner.next() != .object_end) return error.InvalidValue;
    if (try scanner.next() != .end_of_document) return error.InvalidValue;
    return if (wrapped) raw[start..end] else raw;
}

fn read_value(scanner: *std.json.Scanner, declared: Schema, depth: usize) ValueError!void {
    if (depth > max_depth) return error.InvalidValue;
    switch (declared) {
        .object => |fields| try read_object(scanner, fields, depth),
        .array => |item| {
            if (try scanner.next() != .array_begin) return error.InvalidValue;
            while (try scanner.peekNextTokenType() != .array_end) {
                try read_value(scanner, item.*, depth + 1);
            }
            _ = try scanner.next();
        },
        .string => |bounds| {
            const length = try read_length(scanner);
            if (length < (bounds.min_length orelse 0)) return error.InvalidValue;
            if (length > (bounds.max_length orelse max_value_bytes)) return error.InvalidValue;
        },
        .integer => |bounds| {
            const raw = try read_number(scanner);
            const value = try integer_value(raw);
            if (value < (bounds.minimum orelse std.math.minInt(i64))) return error.InvalidValue;
            if (value > (bounds.maximum orelse std.math.maxInt(i64))) return error.InvalidValue;
        },
        .number => |bounds| {
            const raw = try read_number(scanner);
            const value = std.fmt.parseFloat(f64, raw) catch return error.InvalidValue;
            if (!std.math.isFinite(value)) return error.InvalidValue;
            if (value < (bounds.minimum orelse -std.math.floatMax(f64))) return error.InvalidValue;
            if (value > (bounds.maximum orelse std.math.floatMax(f64))) return error.InvalidValue;
        },
        .boolean => switch (try scanner.next()) {
            .true, .false => {},
            else => return error.InvalidValue,
        },
    }
}

fn read_object(scanner: *std.json.Scanner, fields: []const Field, depth: usize) ValueError!void {
    if (fields.len > max_fields) return error.InvalidValue;
    if (try scanner.next() != .object_begin) return error.InvalidValue;
    var seen: [max_fields]bool = @splat(false);
    var scratch: [key_scratch_bytes]u8 = undefined;
    while (try scanner.peekNextTokenType() != .object_end) {
        const key = try read_key(scanner, &scratch);
        const index = for (fields, 0..) |field, i| {
            if (std.mem.eql(u8, field.name, key)) break i;
        } else return error.InvalidValue;
        if (seen[index]) return error.InvalidValue;
        seen[index] = true;
        try read_value(scanner, fields[index].schema, depth + 1);
    }
    _ = try scanner.next();
    for (fields, 0..) |field, index| {
        if (field.required and !seen[index]) return error.InvalidValue;
    }
}

fn read_key(scanner: *std.json.Scanner, scratch: []u8) ValueError![]const u8 {
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const token = scanner.nextAllocMax(fixed.allocator(), .alloc_if_needed, max_key_bytes) catch {
        return error.InvalidValue;
    };
    return switch (token) {
        .string => |key| key,
        .allocated_string => |key| key,
        else => error.InvalidValue,
    };
}

fn read_number(scanner: *std.json.Scanner) ValueError![]const u8 {
    return switch (try scanner.next()) {
        .number => |raw| raw,
        else => error.InvalidValue,
    };
}

/// Normalize a scanner-validated JSON number for schema bounds and path
/// captures. Convert 4.2e1 exactly without rounding fractional tails.
pub fn integer_value(raw: []const u8) ValueError!i64 {
    if (std.mem.indexOfAny(u8, raw, ".eE") == null) {
        return std.fmt.parseInt(i64, raw, 10) catch error.InvalidValue;
    }
    const negative = raw[0] == '-';
    const unsigned = raw[@intFromBool(negative)..];
    const end = std.mem.indexOfAny(u8, unsigned, "eE") orelse unsigned.len;
    const mantissa = unsigned[0..end];
    const significant = std.mem.trimEnd(u8, mantissa, "0.");
    if (significant.len == 0) return 0;
    const exponent: i64 = if (end == unsigned.len)
        0
    else
        std.fmt.parseInt(i32, unsigned[end + 1 ..], 10) catch return error.InvalidValue;
    const point = std.mem.indexOfScalar(u8, mantissa, '.') orelse mantissa.len;
    const digits = significant.len - @intFromBool(point < significant.len);
    const scale = exponent + @as(i64, @intCast(point)) - @as(i64, @intCast(digits));
    if (scale < 0 or scale > 18) return error.InvalidValue;

    var normalized: [20]u8 = undefined;
    var writer = std.Io.Writer.fixed(&normalized);
    if (negative) writer.writeByte('-') catch return error.InvalidValue;
    for (std.mem.trimStart(u8, significant, "0.")) |digit| {
        if (digit != '.') writer.writeByte(digit) catch return error.InvalidValue;
    }
    writer.splatByteAll('0', @intCast(scale)) catch return error.InvalidValue;
    return std.fmt.parseInt(i64, writer.buffered(), 10) catch error.InvalidValue;
}

fn read_length(scanner: *std.json.Scanner) ValueError!usize {
    var length: usize = 0;
    while (true) {
        const token = try scanner.next();
        switch (token) {
            .string, .partial_string => |chunk| {
                length += std.unicode.utf8CountCodepoints(chunk) catch return error.InvalidValue;
                if (token == .string) return length;
            },
            .partial_string_escaped_1,
            .partial_string_escaped_2,
            .partial_string_escaped_3,
            .partial_string_escaped_4,
            => length += 1,
            else => return error.InvalidValue,
        }
    }
}

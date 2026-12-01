//! Compile-time HTML templates with typed model access and automatic escaping.
const std = @import("std");
const escape = @import("escape.zig");
const html = @import("html.zig");

const Writer = std.Io.Writer;
const max_template_bytes = 64 * 1024;
const max_instructions = 1024;
const max_depth = 16;
const whitespace = " \t\r\n";

/// Bounds the instructions and temporary HTML state used at compile time.
const Plan = struct {
    instructions: [max_instructions]Instruction = undefined,
    len: usize = 0,
};

/// A slice of the source or a typed operation over the caller's model.
const Instruction = union(enum) {
    literal: []const u8,
    value: []const u8,
    condition: Block,
    loop: Loop,
};

/// The body length in instructions and the path that controls the block.
const Block = struct {
    path: []const u8,
    len: usize = undefined,
};

/// A block and the local name bound to each element.
const Loop = struct {
    block: Block,
    name: []const u8,
};

/// HTML opened inside a block must also close inside that block.
const Frame = struct {
    instruction: usize,
    html_depth: usize,
};

/// The scope slot and remaining field path after resolving a local name.
const Access = struct {
    slot: usize,
    path: []const u8,
};

/// Render trusted HTML source into a caller-owned writer without allocation.
///
/// The model is a struct. `{{ path.to.field }}` accepts byte slices, byte
/// arrays, pointers to byte arrays, and integers. Text is HTML-escaped.
/// `{{ if path }}` takes a bool. `{{ for item in path }}` takes a slice,
/// array, or pointer to an array and binds a local name. Both close with
/// `{{ end }}`. Locals shadow outer names within their block.
///
/// This strict HTML subset allows directives only in HTML text, requires
/// explicit element nesting and quoted attribute values, and rejects script,
/// style, foreign, and title interpolation. Tags and comments must be
/// complete. Blocks preserve element nesting. Serve the output as UTF-8 HTML.
/// The writer may retain a partial result on failure. The caller owns its
/// capacity and flushing.
pub fn render(writer: *Writer, comptime source: []const u8, model: anytype) Writer.Error!void {
    if (comptime @typeInfo(@TypeOf(model)) != .@"struct") @compileError("template: model must be a struct");
    const instructions = comptime parsed: {
        if (source.len > max_template_bytes) @compileError("template: source exceeds 64 KiB");
        // Markup classification and bounded field lookups make linear passes
        // over the source. Dense short tags and deep scopes need extra steps.
        @setEvalBranchQuota(1024 + 128 * source.len);
        const plan = compile_template(source);
        const instructions = plan.instructions[0..plan.len];
        validate_types(instructions, &.{}, &.{@TypeOf(model)});
        break :parsed instructions;
    };
    try render_block(writer, instructions, &.{}, .{model});
}

fn compile_template(comptime source: []const u8) Plan {
    var plan: Plan = .{};
    var elements: html.Elements = .{};
    var frames: [max_depth]Frame = undefined;
    var depth: usize = 0;
    var remaining = source;

    while (true) {
        const start = std.mem.indexOf(u8, remaining, "{{") orelse remaining.len;
        const literal = remaining[0..start];
        if (std.mem.indexOf(u8, literal, "}}") != null) @compileError("template: unexpected closing delimiter");
        html.scan(literal, if (depth == 0) 0 else frames[depth - 1].html_depth, &elements);
        if (literal.len != 0) append(&plan, .{ .literal = literal });
        if (start == remaining.len) break;

        const after_open = remaining[start + 2 ..];
        const end = std.mem.indexOf(u8, after_open, "}}") orelse @compileError("template: unclosed directive");
        const directive = after_open[0..end];
        remaining = after_open[end + 2 ..];
        if (std.mem.eql(u8, std.mem.trim(u8, directive, whitespace), "end")) {
            if (depth == 0) @compileError("template: unexpected end");
            depth -= 1;
            close_block(&plan, frames[depth], elements.depth);
            continue;
        }

        const instruction = parse_directive(directive);
        if (instruction == .condition or instruction == .loop) {
            if (depth == frames.len) @compileError("template: block nesting exceeds 16");
            frames[depth] = .{ .instruction = plan.len, .html_depth = elements.depth };
            depth += 1;
        }
        append(&plan, instruction);
    }
    if (depth != 0) @compileError("template: unclosed block");
    if (elements.depth != 0) @compileError("template: unclosed HTML element");
    return plan;
}

fn append(plan: *Plan, instruction: Instruction) void {
    if (plan.len == plan.instructions.len) @compileError("template: more than 1024 instructions");
    plan.instructions[plan.len] = instruction;
    plan.len += 1;
}

fn close_block(plan: *Plan, frame: Frame, html_depth: usize) void {
    if (html_depth != frame.html_depth) @compileError("template: block crosses an HTML element boundary");
    // Only condition and loop instructions create frames.
    switch (plan.instructions[frame.instruction]) {
        .condition => |*block| block.len = plan.len - frame.instruction - 1,
        .loop => |*loop| loop.block.len = plan.len - frame.instruction - 1,
        else => unreachable,
    }
}

fn parse_directive(directive: []const u8) Instruction {
    var words = std.mem.tokenizeAny(u8, directive, whitespace);
    const first = words.next() orelse @compileError("template: empty directive");
    if (std.mem.eql(u8, first, "for")) {
        const name = words.next() orelse @compileError("template: expected 'for name in path'");
        const separator = words.next() orelse @compileError("template: expected 'for name in path'");
        const path = words.next() orelse @compileError("template: expected 'for name in path'");
        if (!is_identifier(name) or is_keyword(name) or
            !std.mem.eql(u8, separator, "in") or words.next() != null)
        {
            @compileError("template: expected 'for name in path'");
        }
        return .{ .loop = .{ .name = name, .block = .{ .path = checked_path(path) } } };
    }
    if (std.mem.eql(u8, first, "if")) {
        const path = words.next() orelse @compileError("template: expected 'if path'");
        if (words.next() != null) @compileError("template: expected 'if path'");
        return .{ .condition = .{ .path = checked_path(path) } };
    }
    if (is_keyword(first) or words.next() != null) @compileError("template: expected a field path");
    return .{ .value = checked_path(first) };
}

fn is_keyword(word: []const u8) bool {
    return std.mem.eql(u8, word, "if") or std.mem.eql(u8, word, "for") or std.mem.eql(u8, word, "end");
}

fn is_identifier(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |char| if (!(std.ascii.isAlphanumeric(char) or char == '_')) return false;
    return true;
}

fn checked_path(path: []const u8) []const u8 {
    var count: usize = 0;
    var components = std.mem.splitScalar(u8, path, '.');
    while (components.next()) |name| {
        if (!is_identifier(name)) @compileError("template: invalid field path");
        count += 1;
        if (count > max_depth) @compileError("template: field path exceeds 16 components");
    }
    return path;
}

fn render_block(
    writer: *Writer,
    comptime instructions: []const Instruction,
    comptime names: []const []const u8,
    scope: anytype,
) Writer.Error!void {
    comptime var index: usize = 0;
    inline while (index < instructions.len) : (index += 1) {
        switch (instructions[index]) {
            .literal => |bytes| try writer.writeAll(bytes),
            .value => |path| try write_value(writer, resolve(names, path, scope)),
            .condition => |block| {
                const body = instructions[index + 1 ..][0..block.len];
                const condition = resolve(names, block.path, scope);
                if (condition) try render_block(writer, body, names, scope);
                index += block.len;
            },
            .loop => |loop| {
                const body = instructions[index + 1 ..][0..loop.block.len];
                const collection = resolve(names, loop.block.path, scope);
                const items = as_collection(collection);
                for (items) |item| {
                    try render_block(writer, body, names ++ .{loop.name}, scope ++ .{item});
                }
                index += loop.block.len;
            },
        }
    }
}

fn validate_types(
    comptime instructions: []const Instruction,
    comptime names: []const []const u8,
    comptime types: []const type,
) void {
    var index: usize = 0;
    while (index < instructions.len) : (index += 1) {
        switch (instructions[index]) {
            .literal => {},
            .value => |path| {
                const Value = checked_type(names, path, types);
                switch (@typeInfo(Value)) {
                    .int, .comptime_int => {},
                    else => if (!is_byte_string(Value)) @compileError("template: field must be a byte string or integer"),
                }
            },
            .condition => |block| {
                if (checked_type(names, block.path, types) != bool) @compileError("template: if path must resolve to a bool");
                validate_types(instructions[index + 1 ..][0..block.len], names, types);
                index += block.len;
            },
            .loop => |loop| {
                const Item = collection_element(checked_type(names, loop.block.path, types));
                validate_types(instructions[index + 1 ..][0..loop.block.len], names ++ .{loop.name}, types ++ .{Item});
                index += loop.block.len;
            },
        }
    }
}

fn checked_type(comptime names: []const []const u8, comptime path: []const u8, comptime types: []const type) type {
    const selected = access(names, path);
    return path_type(types[selected.slot], selected.path);
}

fn access(comptime names: []const []const u8, comptime path: []const u8) Access {
    const separator = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    var slot = names.len;
    while (slot > 0) : (slot -= 1) {
        if (!std.mem.eql(u8, path[0..separator], names[slot - 1])) continue;
        return .{ .slot = slot, .path = path[@min(separator + 1, path.len)..] };
    }
    return .{ .slot = 0, .path = path };
}

fn access_type(comptime names: []const []const u8, comptime path: []const u8, comptime Scope: type) type {
    const selected = access(names, path);
    return path_type(@typeInfo(Scope).@"struct".field_types[selected.slot], selected.path);
}

fn resolve(comptime names: []const []const u8, comptime path: []const u8, scope: anytype) access_type(names, path, @TypeOf(scope)) {
    const selected = comptime access(names, path);
    return read_path(scope[selected.slot], selected.path);
}

fn path_type(comptime Model: type, comptime path: []const u8) type {
    if (path.len == 0) return Model;
    const dot = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    const name = path[0..dot];
    if (@typeInfo(Model) != .@"struct" or !@hasField(Model, name)) {
        @compileError("template: unknown model field '" ++ name ++ "'");
    }
    return path_type(@FieldType(Model, name), path[@min(dot + 1, path.len)..]);
}

fn read_path(model: anytype, comptime path: []const u8) path_type(@TypeOf(model), path) {
    if (path.len == 0) return model;
    const dot = comptime std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    return read_path(@field(model, path[0..dot]), path[@min(dot + 1, path.len)..]);
}

fn collection_element(comptime Collection: type) type {
    switch (@typeInfo(Collection)) {
        .array => |array| return array.child,
        .pointer => |pointer| {
            if (!pointer.attrs.@"volatile" and pointer.size == .slice) return pointer.child;
            if (!pointer.attrs.@"volatile" and pointer.size == .one and @typeInfo(pointer.child) == .array) {
                return @typeInfo(pointer.child).array.child;
            }
        },
        else => {},
    }
    @compileError("template: for path must resolve to an array or slice");
}

fn as_collection(collection: anytype) switch (@typeInfo(@TypeOf(collection))) {
    .array => @TypeOf(collection),
    else => []const collection_element(@TypeOf(collection)),
} {
    return collection;
}

fn write_value(writer: *Writer, value: anytype) Writer.Error!void {
    if (comptime !is_byte_string(@TypeOf(value))) return writer.print("{d}", .{value});
    const bytes: []const u8 = if (@typeInfo(@TypeOf(value)) == .array) &value else value;
    try escape.write_escaped(writer, bytes);
}

fn is_byte_string(comptime Value: type) bool {
    switch (@typeInfo(Value)) {
        .array => |array| return array.child == u8,
        .pointer => |pointer| {
            if (pointer.attrs.@"volatile") return false;
            return switch (pointer.size) {
                .slice => pointer.child == u8,
                .one => @typeInfo(pointer.child) == .array and @typeInfo(pointer.child).array.child == u8,
                else => false,
            };
        },
        else => return false,
    }
}

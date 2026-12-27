//! Worker-local index over immutable, explicitly exposed route declarations.
const std = @import("std");
const radix = @import("../router/radix.zig");
const openapi = @import("../http/openapi.zig");
const schema = @import("schema.zig");

pub const max_tools = 16;
pub const max_name_bytes = openapi.max_name_bytes;

/// A discovered operation. The registry owns the name, while the worker owns
/// the path and declaration. All returned slices expire with their owner.
pub const Tool = struct {
    path: []const u8,
    metadata: *const openapi.Metadata,
    method: radix.HttpMethod,
    name_buffer: [max_name_bytes]u8 = undefined,
    name_len: u8 = 0,

    /// Returns only the initialized bytes of the derived or overridden name.
    pub fn name(self: *const Tool) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    /// Discovery hints can strengthen enforcement, never weaken it.
    pub fn destructive(self: *const Tool) bool {
        if (!read_only(self.method)) return true;
        const hints = self.metadata.mcp.?.annotations;
        return hints.destructive_hint orelse !(hints.read_only_hint orelse true);
    }

    /// Validates tool arguments and borrows the exact corresponding HTTP body.
    pub fn arguments(self: *const Tool, raw: []const u8) error{InvalidArguments}![]const u8 {
        return schema.arguments(self.metadata.input_schema, raw);
    }

    /// Enforces the specific output contract used to advertise this tool.
    pub fn validate_output(self: *const Tool, raw: []const u8) error{InvalidOutput}!void {
        try schema.validate_output(self.metadata.output_schema, raw);
    }

    /// Writes one public MCP tool without publishing routing or procedure details.
    pub fn write(self: *const Tool, writer: *std.Io.Writer) !void {
        const metadata = self.metadata;
        const options = &metadata.mcp.?;
        const title = if (options.title.len != 0) options.title else metadata.summary;
        var description = options.description;
        if (description.len == 0) description = metadata.description;
        if (description.len == 0) description = metadata.summary;
        try writer.print("{{\"name\":{f}", .{std.json.fmt(self.name(), .{})});
        if (title.len != 0) try writer.print(",\"title\":{f}", .{std.json.fmt(title, .{})});
        if (description.len != 0) {
            try writer.print(",\"description\":{f}", .{std.json.fmt(description, .{})});
        }
        try writer.writeAll(",\"inputSchema\":");
        try schema.write_input(writer, metadata.input_schema);
        if (metadata.output_schema) |output| {
            try writer.writeAll(",\"outputSchema\":");
            try schema.write(writer, output);
        }
        try write_annotations(writer, self.method, options.annotations);
        if (options.icons.len != 0) try write_icons(writer, options.icons);
        try writer.writeByte('}');
    }
};

/// The worker builds the index once before serving requests. A failed build
/// never exposes a partial list. Rebuilding invalidates all prior tool pointers.
pub const Registry = struct {
    tools: [max_tools]Tool = undefined,
    count: u8 = 0,

    pub fn build(self: *Registry, router: *const radix.Router) !void {
        self.count = 0;
        errdefer self.count = 0;
        for (router.route_records[0..router.route_record_count]) |record| {
            if (record.websocket) continue;
            const metadata = record.metadata orelse continue;
            const options = metadata.tool() orelse continue;
            var tool = Tool{
                .path = router.openapi_route(record).path,
                .metadata = metadata,
                .method = record.method,
            };
            const explicit = if (options.name.len != 0) options.name else metadata.operation_id;
            tool.name_len = try write_name(&tool.name_buffer, explicit, tool.path);
            if (options.filter) |filter| {
                if (!filter.include(filter.context, tool.name())) continue;
            }
            if (self.get(tool.name()) != null) return error.DuplicateToolName;
            if (self.count == max_tools) return error.ToolCapacityReached;
            self.tools[self.count] = tool;
            self.count += 1;
        }
    }

    /// Returns the stable discovery order, excluding unused slots.
    pub fn items(self: *const Registry) []const Tool {
        return self.tools[0..self.count];
    }

    /// The exact, case-sensitive tool name is the sole dispatch key.
    pub fn get(self: *const Registry, name: []const u8) ?*const Tool {
        for (self.items()) |*tool| {
            if (std.mem.eql(u8, tool.name(), name)) return tool;
        }
        return null;
    }
};

fn write_name(
    output: *[max_name_bytes]u8,
    explicit: []const u8,
    path: []const u8,
) error{InvalidToolName}!u8 {
    if (explicit.len != 0) {
        if (explicit.len > output.len) return error.InvalidToolName;
        @memcpy(output[0..explicit.len], explicit);
        return @intCast(explicit.len);
    }
    var length: usize = 0;
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        const value = switch (segment[0]) {
            ':', '*' => segment[1..],
            else => segment,
        };
        if (length != 0) {
            if (length == output.len) return error.InvalidToolName;
            output[length] = '_';
            length += 1;
        }
        if (value.len > output.len - length) return error.InvalidToolName;
        for (value) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and
                byte != '-' and byte != '_' and byte != '.') return error.InvalidToolName;
        }
        @memcpy(output[length..][0..value.len], value);
        length += value.len;
    }
    if (length == 0) {
        @memcpy(output[0..4], "root");
        return 4;
    }
    return @intCast(length);
}

fn read_only(method: radix.HttpMethod) bool {
    return switch (method) {
        .get, .head, .query => true,
        else => false,
    };
}

fn write_annotations(
    writer: *std.Io.Writer,
    method: radix.HttpMethod,
    hints: openapi.Annotations,
) std.Io.Writer.Error!void {
    const safe = hints.read_only_hint orelse read_only(method);
    const destructive = hints.destructive_hint orelse !safe;
    const idempotent = hints.idempotent_hint orelse (method == .put or method == .delete);
    try writer.print(",\"annotations\":{{\"readOnlyHint\":{}", .{safe});
    try writer.print(",\"destructiveHint\":{}", .{destructive});
    try writer.print(",\"idempotentHint\":{}", .{idempotent});
    if (hints.open_world_hint) |open| try writer.print(",\"openWorldHint\":{}", .{open});
    try writer.writeByte('}');
}

fn write_icons(writer: *std.Io.Writer, icons: []const openapi.Icon) std.Io.Writer.Error!void {
    try writer.writeAll(",\"icons\":[");
    for (icons, 0..) |icon, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print("{{\"src\":{f},\"mimeType\":{f}}}", .{
            std.json.fmt(icon.src, .{}),
            std.json.fmt(icon.mime_type, .{}),
        });
    }
    try writer.writeByte(']');
}

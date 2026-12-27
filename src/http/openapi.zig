const std = @import("std");
const release = @import("../version.zig");
const mcp_enabled = @import("module_options").mcp;
const schema = @import("../mcp/schema.zig");
const rpc = @import("../rpc/json_rpc.zig");

pub const max_name_bytes = 128;
pub const max_title_bytes = 128;
pub const max_description_bytes = 1024;
pub const max_tags = 8;
pub const max_tag_bytes = 64;
pub const max_icons = 4;
pub const max_icon_bytes = 512;

/// An advertised asset reference. The server never fetches icons.
pub const Icon = struct {
    src: []const u8,
    mime_type: []const u8,
};

/// Optional discovery hints have no authority over application policy.
pub const Annotations = struct {
    read_only_hint: ?bool = null,
    destructive_hint: ?bool = null,
    idempotent_hint: ?bool = null,
    open_world_hint: ?bool = null,
};

/// Startup filter. The derived name is borrowed for the duration of the call.
pub const ToolFilter = *const fn (context: *const anyopaque, name: []const u8) bool;

/// The application owns the filter context for the lifetime of the metadata.
pub const Filter = struct {
    context: *const anyopaque,
    include: ToolFilter,
};

/// Explicit opt-in for one HTTP route or a single pinned JSON-RPC procedure.
pub const Mcp = struct {
    name: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
    procedure: ?[]const u8 = null,
    icons: []const Icon = &.{},
    annotations: Annotations = .{},
    filter: ?Filter = null,
    enabled: bool = true,
};

/// Declarations and all referenced storage must stay immutable and outlive
/// the worker. The application is responsible for supplying public data.
pub const Metadata = struct {
    operation_id: []const u8 = "",
    summary: []const u8 = "",
    description: []const u8 = "",
    tags: []const []const u8 = &.{},
    deprecated: bool = false,
    internal: bool = false,
    input_schema: ?schema.Schema = null,
    output_schema: ?schema.Schema = null,
    mcp: ?Mcp = null,

    /// Returns the opt-in settings for candidates eligible for filtering.
    pub fn tool(self: *const Metadata) ?*const Mcp {
        if (self.deprecated or self.internal) return null;
        if (self.mcp) |*options| {
            if (options.enabled) return options;
        }
        return null;
    }

    /// Reject invalid declarations before a caller can publish a partial route.
    pub fn validate(self: *const Metadata) !void {
        try check_text(self.operation_id, max_name_bytes);
        try check_text(self.summary, max_title_bytes);
        try check_text(self.description, max_description_bytes);
        if (self.tags.len > max_tags) return error.MetadataTooLarge;
        for (self.tags) |tag| {
            if (tag.len == 0) return error.InvalidMetadata;
            try check_text(tag, max_tag_bytes);
        }
        if (self.input_schema) |input| try schema.validate(input);
        if (self.output_schema) |output| {
            try schema.validate(output);
            if (self.tool() != null and output != .object) return error.InvalidSchema;
        }
        const options = self.mcp orelse return;
        const name = if (options.name.len > 0) options.name else self.operation_id;
        if (name.len > max_name_bytes or !valid_identifier(name)) return error.InvalidToolName;
        try check_text(options.title, max_title_bytes);
        try check_text(options.description, max_description_bytes);
        if (options.procedure) |procedure| {
            if (procedure.len == 0 or procedure.len > rpc.max_method_length) {
                return error.InvalidToolProcedure;
            }
            if (std.mem.startsWith(u8, procedure, "rpc.") or !valid_identifier(procedure)) {
                return error.InvalidToolProcedure;
            }
        }
        if (options.icons.len > max_icons) return error.MetadataTooLarge;
        for (options.icons) |icon| try check_icon(icon);
    }
};

fn check_text(text: []const u8, limit: usize) !void {
    if (text.len > limit) return error.MetadataTooLarge;
    if (!schema.public_text(text)) return error.InvalidMetadata;
}

fn valid_identifier(name: []const u8) bool {
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (byte != '-' and byte != '_' and byte != '.') return false;
    }
    return true;
}

fn check_icon(icon: Icon) !void {
    if (icon.src.len > max_icon_bytes) return error.InvalidToolIcon;
    if (!std.mem.eql(u8, icon.mime_type, "image/png") and
        !std.mem.eql(u8, icon.mime_type, "image/jpeg") and
        !std.mem.eql(u8, icon.mime_type, "image/webp")) return error.InvalidToolIcon;
    const prefix = "https://";
    if (!std.mem.startsWith(u8, icon.src, prefix)) return error.InvalidToolIcon;
    const address = icon.src[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, address, '/') orelse return error.InvalidToolIcon;
    const host = address[0..slash];
    std.Io.net.HostName.validate(host) catch return error.InvalidToolIcon;
    const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return error.InvalidToolIcon;
    const suffix = host[dot + 1 ..];
    if (suffix.len < 2 or !std.ascii.isAlphabetic(suffix[0])) return error.InvalidToolIcon;
    for ([_][]const u8{ "local", "localhost", "internal", "lan" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(suffix, reserved)) return error.InvalidToolIcon;
    }
    // Restrict paths to public static assets without credentials or query tokens.
    const path = address[slash + 1 ..];
    if (path.len == 0) return error.InvalidToolIcon;
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "/-_.~", byte) == null) return error.InvalidToolIcon;
    }
}

pub const Route = struct {
    method: []const u8,
    path: []const u8,
    websocket: bool = false,
    metadata: if (mcp_enabled) ?*const Metadata else void = if (mcp_enabled) null else {},
};

pub const Options = struct {
    title: []const u8 = "uWebZockets API",
    version: []const u8 = release.string,
};

/// Generates a bounded OpenAPI 3.1 document from registered route metadata.
pub fn generate(
    buffer: []u8,
    routes: []const Route,
    options: Options,
) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try writer.writeAll("{\"openapi\":\"3.1.0\",\"info\":{\"title\":");
    try write_json_string(&writer, options.title);
    try writer.writeAll(",\"version\":");
    try write_json_string(&writer, options.version);
    try writer.writeAll("},\"paths\":{");

    var emitted_path = false;
    for (routes, 0..) |route, index| {
        if (is_internal(route)) continue;
        if (seen_path(routes[0..index], route.path)) continue;
        if (emitted_path) try writer.writeByte(',');
        emitted_path = true;
        try write_openapi_path(&writer, route.path);
        try writer.writeAll(":{");

        var emitted_method = false;
        for (routes, 0..) |candidate, candidate_index| {
            if (is_internal(candidate)) continue;
            if (!std.mem.eql(u8, candidate.path, route.path)) continue;
            if (seen_method_for_path(routes[0..candidate_index], candidate)) continue;
            if (emitted_method) try writer.writeByte(',');
            emitted_method = true;
            try write_operation(&writer, routes[candidate_index..], candidate);
        }
        try writer.writeByte('}');
    }
    try writer.writeAll("}}");
    return writer.buffered();
}

fn is_internal(route: Route) bool {
    if (!mcp_enabled) return false;
    const metadata = route.metadata orelse return false;
    return metadata.internal;
}

fn seen_path(previous: []const Route, path: []const u8) bool {
    for (previous) |route| {
        if (is_internal(route)) continue;
        if (std.mem.eql(u8, route.path, path)) return true;
    }
    return false;
}

fn seen_method_for_path(previous: []const Route, candidate: Route) bool {
    for (previous) |route| {
        if (is_internal(route)) continue;
        if (!std.mem.eql(u8, route.path, candidate.path)) continue;
        if (std.mem.eql(u8, route.method, candidate.method)) return true;
    }
    return false;
}

fn write_operation(writer: *std.Io.Writer, routes: []const Route, candidate: Route) !void {
    // A WebSocket and HTTP GET share one operation regardless of registration order.
    var websocket = false;
    var metadata: ?*const Metadata = null;
    for (routes) |route| {
        if (is_internal(route)) continue;
        if (!std.mem.eql(u8, route.path, candidate.path)) continue;
        if (!std.mem.eql(u8, route.method, candidate.method)) continue;
        if (route.websocket) websocket = true;
        if (mcp_enabled and route.metadata != null) metadata = route.metadata;
    }
    try write_json_string(writer, candidate.method);
    try writer.writeAll(":{\"responses\":{\"200\":{\"description\":\"Success\"");
    var rpc_envelope = false;
    if (mcp_enabled and metadata != null) {
        const details = metadata.?;
        try details.validate();
        // A procedure's schemas describe params and result inside the HTTP envelopes.
        rpc_envelope = details.mcp != null and details.mcp.?.procedure != null;
        if (!rpc_envelope and !std.mem.eql(u8, candidate.method, "head")) {
            if (details.output_schema) |output| try write_content(writer, output);
        }
    }
    try writer.writeAll("}}");
    if (websocket) try writer.writeAll(",\"x-websocket\":true");
    if (mcp_enabled and metadata != null) {
        const details = metadata.?;
        try write_parameters(writer, candidate.path, details.input_schema);
        try write_metadata(writer, details);
        if (!rpc_envelope and has_json_body(candidate.method)) {
            if (details.input_schema) |input| try write_body(writer, input);
        }
    }
    try writer.writeByte('}');
}

fn write_parameters(writer: *std.Io.Writer, path: []const u8, input: ?schema.Schema) !void {
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    var first = true;
    while (segments.next()) |segment| {
        if (segment[0] != ':' and segment[0] != '*') continue;
        const name = segment[1..];
        try writer.writeAll(if (first) ",\"parameters\":[" else ",");
        first = false;
        try writer.writeAll("{\"name\":");
        try write_json_string(writer, name);
        try writer.writeAll(",\"in\":\"path\",\"required\":true,\"schema\":");
        const field = schema.path_field(input, name);
        try schema.write(writer, if (field) |capture| capture.schema else .{ .string = .{} });
        try writer.writeByte('}');
    }
    if (!first) try writer.writeByte(']');
}

fn write_metadata(writer: *std.Io.Writer, metadata: *const Metadata) !void {
    if (metadata.operation_id.len != 0) {
        try writer.writeAll(",\"operationId\":");
        try write_json_string(writer, metadata.operation_id);
    }
    if (metadata.summary.len != 0) {
        try writer.writeAll(",\"summary\":");
        try write_json_string(writer, metadata.summary);
    }
    if (metadata.description.len != 0) {
        try writer.writeAll(",\"description\":");
        try write_json_string(writer, metadata.description);
    }
    if (metadata.tags.len != 0) {
        try writer.print(",\"tags\":{f}", .{std.json.fmt(metadata.tags, .{})});
    }
    if (metadata.deprecated) try writer.writeAll(",\"deprecated\":true");
}

fn has_json_body(method: []const u8) bool {
    for ([_][]const u8{ "post", "put", "patch", "query" }) |name| {
        if (std.mem.eql(u8, method, name)) return true;
    }
    return false;
}

fn write_body(writer: *std.Io.Writer, input: schema.Schema) !void {
    try writer.writeAll(",\"requestBody\":{\"required\":true");
    try write_content(writer, input);
    try writer.writeByte('}');
}

fn write_content(writer: *std.Io.Writer, declaration: schema.Schema) !void {
    try writer.writeAll(",\"content\":{\"application/json\":{\"schema\":");
    try schema.write(writer, declaration);
    try writer.writeAll("}}");
}

fn write_openapi_path(writer: *std.Io.Writer, path: []const u8) !void {
    try writer.writeByte('"');
    var index: usize = 0;
    while (index < path.len) {
        const byte = path[index];
        // Only a segment-leading ':' or '*' is a parameter, matching the
        // router's pattern analysis; literal separators stay literal.
        const dynamic = (byte == ':' or byte == '*') and
            (index == 0 or path[index - 1] == '/');
        if (!dynamic) {
            try write_json_byte(writer, byte);
            index += 1;
            continue;
        }

        try writer.writeByte('{');
        index += 1;
        while (index < path.len and path[index] != '/') : (index += 1) {
            try write_json_byte(writer, path[index]);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte('"');
}

fn write_json_string(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |byte| try write_json_byte(writer, byte);
    try writer.writeByte('"');
}

fn write_json_byte(writer: *std.Io.Writer, byte: u8) !void {
    switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11...12, 14...0x1f => try writer.print("\\u00{x:0>2}", .{byte}),
        else => try writer.writeByte(byte),
    }
}

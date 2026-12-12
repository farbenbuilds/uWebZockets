const std = @import("std");
const tachyon = @import("tachyon");

/// Reasons an RFC 6455 upgrade request is rejected.
pub const ValidationError = error{
    InvalidMethod,
    MissingConnectionUpgrade,
    MissingUpgradeWebSocket,
    MissingVersion,
    UnsupportedVersion,
    MissingKey,
    InvalidKey,
};

/// Negotiated RFC 7692 window constraints for no-context-takeover operation.
pub const PerMessageDeflate = struct {
    /// Server compression window, or the 15-bit default when absent.
    server_max_window_bits: ?u4 = null,
    /// Maximum accepted client compression window, or the default when absent.
    client_max_window_bits: ?u4 = null,
};

/// Reports whether a comma-delimited field contains `expected`.
pub const has_token = tachyon.has_token;

/// Validates required RFC 6455 request fields and returns the borrowed key.
pub fn validate_request(
    method: []const u8,
    connection: ?[]const u8,
    upgrade: ?[]const u8,
    version: ?[]const u8,
    key: ?[]const u8,
) ValidationError![]const u8 {
    if (!std.mem.eql(u8, method, "GET")) return error.InvalidMethod;

    const connection_value = connection orelse return error.MissingConnectionUpgrade;
    if (!has_token(connection_value, "upgrade")) return error.MissingConnectionUpgrade;

    const upgrade_value = upgrade orelse return error.MissingUpgradeWebSocket;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade_value, " \t"), "websocket")) {
        return error.MissingUpgradeWebSocket;
    }

    const version_value = version orelse return error.MissingVersion;
    if (!std.mem.eql(u8, std.mem.trim(u8, version_value, " \t"), "13")) {
        return error.UnsupportedVersion;
    }

    const client_key = key orelse return error.MissingKey;
    if (!valid_client_key(client_key)) return error.InvalidKey;
    return client_key;
}

/// Reports whether a key is canonical-length base64 encoding of 16 bytes.
pub const valid_client_key = tachyon.valid_client_key;

/// Reasons an RFC 8441 extended-CONNECT WebSocket request is rejected.
pub const ExtendedConnectError = error{
    MissingVersion,
    UnsupportedVersion,
};

/// Validates the RFC 8441 fields that replace the HTTP/1 upgrade handshake.
///
/// RFC 8441 Section 5 applies Sec-WebSocket-Version as defined in RFC 6455 but
/// supersedes Sec-WebSocket-Key processing with the `:protocol` pseudo-header,
/// so a key is neither required nor inspected. Pass the unique version field
/// value, or null when the field is absent or duplicated.
pub fn validate_extended_connect(version: ?[]const u8) ExtendedConnectError!void {
    const version_value = version orelse return error.MissingVersion;
    if (!std.mem.eql(u8, std.mem.trim(u8, version_value, " \t"), "13")) {
        return error.UnsupportedVersion;
    }
}

/// Fixed 28-byte buffer for the base64-encoded SHA-1 accept token.
pub const AcceptTokenBuffer = tachyon.AcceptTokenBuffer;
pub const compute_accept_token = tachyon.compute_accept_token;

/// Selects the first compatible no-context-takeover permessage-deflate offer.
///
/// Server policy permits 9 through 15 bits.
/// Bounded 8-bit client windows remain valid for decompression.
pub fn negotiate_permessage_deflate(value: []const u8) ?PerMessageDeflate {
    var offers = std.mem.splitScalar(u8, value, ',');
    while (offers.next()) |offer| {
        const extensions = tachyon.parse_extensions(offer) catch continue;
        const pmd = extensions.permessage_deflate orelse continue;
        if (pmd.server_max_window_bits == 8 or !valid_window_widths(offer)) continue;
        return .{
            .server_max_window_bits = if (pmd.server_max_window_bits == 0) null else pmd.server_max_window_bits,
            .client_max_window_bits = if (pmd.client_max_window_bits == 0) null else pmd.client_max_window_bits,
        };
    }
    return null;
}

// Tachyon accepts arbitrary leading zeroes. Keep our two-digit field bound.
fn valid_window_widths(offer: []const u8) bool {
    var fields = std.mem.splitScalar(u8, offer, ';');
    while (fields.next()) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        const value = std.mem.trim(u8, field[equals + 1 ..], " \t");
        const quoted = value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"';
        if (value.len > @as(usize, if (quoted) 4 else 2)) return false;
    }
    return true;
}

/// Formats negotiated extension response fields into caller storage.
pub fn format_permessage_deflate_response(
    negotiated: PerMessageDeflate,
    output: []u8,
) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    try tachyon.write_extensions(&writer, .{ .permessage_deflate = .{
        .server_no_context_takeover = true,
        .client_no_context_takeover = true,
        .server_max_window_bits = negotiated.server_max_window_bits orelse 0,
        .client_max_window_bits = negotiated.client_max_window_bits orelse 0,
    } });
    return writer.buffered();
}

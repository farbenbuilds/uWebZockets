const std = @import("std");

/// Borrow validated HTTP/1 fields through admission and copying. During drain,
/// replace persistence directives with one close option (RFC 9112 section 9.6).
pub const ResponseParts = struct {
    /// Framing initially, then the remainder of a part split across windows.
    current: []const u8 = "",
    pending: []const u8 = "",
    headers: []const u8,
    body: []const u8 = "",
    draining: bool,
    fields_ended: bool = false,

    pub fn measure(parts: ResponseParts, capacity: usize) error{WouldBlock}!usize {
        var cursor = parts;
        var length: usize = 0;
        while (cursor.next()) |part| {
            if (part.len > capacity - length) return error.WouldBlock;
            length += part.len;
        }
        return length;
    }

    /// Copy one already measured window, retaining a split field or body suffix.
    pub fn fill(parts: *ResponseParts, window: []u8) void {
        var offset: usize = 0;
        while (offset < window.len) {
            const part = parts.next().?;
            const count = @min(part.len, window.len - offset);
            @memcpy(window[offset..][0..count], part[0..count]);
            parts.current = part[count..];
            offset += count;
        }
    }

    fn next(parts: *ResponseParts) ?[]const u8 {
        if (parts.current.len != 0) return take(&parts.current);
        if (next_field(&parts.pending, parts.draining)) |field| return field;
        if (next_field(&parts.headers, parts.draining)) |field| return field;
        if (!parts.fields_ended) {
            parts.fields_ended = true;
            return if (parts.draining) "Connection: close\r\n\r\n" else "\r\n";
        }
        if (parts.body.len != 0) return take(&parts.body);
        return null;
    }

    fn next_field(block: *[]const u8, draining: bool) ?[]const u8 {
        if (block.len == 0) return null;
        if (!draining) return take(block);
        while (block.len != 0) {
            const end = std.mem.indexOf(u8, block.*, "\r\n").? + 2;
            const field = block.*[0..end];
            block.* = block.*[end..];
            const name = std.mem.sliceTo(field, ':');
            if (std.ascii.eqlIgnoreCase(name, "Connection")) continue;
            if (std.ascii.eqlIgnoreCase(name, "Keep-Alive")) continue;
            return field;
        }
        return null;
    }

    fn take(part: *[]const u8) []const u8 {
        defer part.* = "";
        return part.*;
    }
};

/// Parses a validated `NNN` or `NNN reason` status in the supported range.
pub fn status_code(status: []const u8) ?u16 {
    if (status.len < 3) return null;
    for (status[0..3]) |c| {
        if (c < '0' or c > '9') return null;
    }
    if (status.len > 3 and status[3] != ' ') return null;

    if (status.len > 4) {
        for (status[4..]) |c| {
            if ((c < 32 and c != '\t') or c == 127) return null;
        }
    }

    const code = std.fmt.parseInt(u16, status[0..3], 10) catch return null;
    if (code < 200 or code > 599) return null;
    return code;
}

/// Reports whether a final response status forbids payload bytes.
pub fn status_forbids_body(code: u16) bool {
    return code == 204 or code == 205 or code == 304;
}

/// Validates raw HTTP/1-style response fields without allocating.
pub fn valid_headers(headers: []const u8) bool {
    if (headers.len == 0) return true;
    if (!std.mem.endsWith(u8, headers, "\r\n")) return false;

    var lines = std.mem.splitSequence(u8, headers[0 .. headers.len - 2], "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) return false;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
        const name = line[0..colon];
        if (name.len == 0) return false;

        for (name) |c| {
            if (!is_tchar(c)) return false;
        }
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) return false;
        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return false;

        for (line[colon + 1 ..]) |c| {
            if ((c < 32 and c != '\t') or c == 127) return false;
        }
    }
    return true;
}

/// Recognizes one RFC 9110 field-name token byte.
pub fn is_tchar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

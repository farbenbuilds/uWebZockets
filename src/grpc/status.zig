const std = @import("std");

/// Canonical gRPC status codes carried in the terminal HEADERS.
pub const Status = enum(u5) {
    ok = 0,
    cancelled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    out_of_range = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    data_loss = 15,
    unauthenticated = 16,
};

pub const max_message_bytes = 256;

/// Terminal metadata retained until queued HEADERS no longer need a retry.
pub const Terminal = struct {
    bytes: [3 * max_message_bytes]u8 = undefined,
    len: u16 = 0,
    code: Status,

    pub fn init(code: Status, message: []const u8) Terminal {
        var result = Terminal{ .code = code };
        const text = if (message.len > max_message_bytes or !std.unicode.utf8ValidateSlice(message))
            "invalid status message"
        else
            message;
        for (text, 0..) |byte, index| {
            // HTTP/2 field values cannot start or end with whitespace.
            const boundary_space = byte == ' ' and (index == 0 or index + 1 == text.len);
            if (byte >= 0x20 and byte <= 0x7e and byte != '%' and !boundary_space) {
                result.bytes[result.len] = byte;
                result.len += 1;
                continue;
            }
            const hex = "0123456789ABCDEF";
            result.bytes[result.len..][0..3].* = .{ '%', hex[byte >> 4], hex[byte & 15] };
            result.len += 3;
        }
        return result;
    }
};

const values = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16" };

pub fn wire_value(code: Status) []const u8 {
    return values[@backingInt(code)];
}

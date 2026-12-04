const std = @import("std");

pub const header_size = 5;

/// Independent per-message size and per-stream count limits.
pub const Options = struct {
    max_message_bytes: u32,
    max_messages: u32,
    allow_compressed: bool = false,
};

pub const Error = error{
    InvalidCompressionFlag,
    CompressionDisabled,
    MessageTooLarge,
    TooManyMessages,
    TruncatedMessage,
};

/// Payload bytes borrow the caller's scratch storage until the next consume.
pub const Message = struct {
    bytes: []const u8,
    compressed: bool,
};

/// An input prefix consumed with at most one completed message.
pub const Progress = struct {
    consumed: usize,
    message: ?Message = null,
};

/// Incremental length prefix and payload offsets for one receive direction.
pub const Reader = struct {
    header: [header_size]u8 = undefined,
    header_len: u8 = 0,
    expected: u32 = 0,
    received: u32 = 0,
    messages: u32 = 0,

    /// Use the same scratch and options throughout the stream. An error is terminal.
    pub fn consume(reader: *Reader, input: []const u8, scratch: []u8, options: Options) Error!Progress {
        if (input.len == 0) return .{ .consumed = 0 };
        if (reader.header_len == 0) {
            if (reader.messages >= options.max_messages) return error.TooManyMessages;
            if (input[0] > 1) return error.InvalidCompressionFlag;
            if (input[0] == 1 and !options.allow_compressed) return error.CompressionDisabled;
        }

        var consumed: usize = 0;
        if (reader.header_len < header_size) {
            consumed = @min(input.len, header_size - reader.header_len);
            @memcpy(reader.header[reader.header_len..][0..consumed], input[0..consumed]);
            reader.header_len += @intCast(consumed);
            if (reader.header_len < header_size) return .{ .consumed = consumed };
            reader.expected = std.mem.readInt(u32, reader.header[1..][0..4], .big);
        }

        if (reader.expected > @min(scratch.len, options.max_message_bytes)) return error.MessageTooLarge;
        const count = @min(input.len - consumed, reader.expected - reader.received);
        @memcpy(scratch[reader.received..][0..count], input[consumed..][0..count]);
        reader.received += @intCast(count);
        consumed += count;
        if (reader.received != reader.expected) return .{ .consumed = consumed };

        const message = Message{ .bytes = scratch[0..reader.expected], .compressed = reader.header[0] == 1 };
        reader.header_len = 0;
        reader.received = 0;
        reader.messages += 1;
        return .{ .consumed = consumed, .message = message };
    }

    pub fn finish(reader: *const Reader) Error!void {
        if (reader.header_len != 0) return error.TruncatedMessage;
    }
};

/// Encode the compression flag and network-order message length.
pub fn write_header(output: *[header_size]u8, compressed: bool, size: u32) void {
    output[0] = @intFromBool(compressed);
    std.mem.writeInt(u32, output[1..][0..4], size, .big);
}

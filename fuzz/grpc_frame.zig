const std = @import("std");
const frame = @import("fuzz_support").grpc_frame;

pub fn fuzz_one(input: []const u8) void {
    if (input.len > 4096) return;
    var reader: frame.Reader = .{};
    var scratch: [1024]u8 = undefined;
    const options: frame.Options = .{ .max_message_bytes = scratch.len, .max_messages = 32, .allow_compressed = true };
    var remaining = input;
    while (remaining.len != 0) {
        const chunk = remaining[0..@min(remaining.len, 7)];
        const progress = reader.consume(chunk, &scratch, options) catch return;
        std.debug.assert(progress.consumed != 0 and progress.consumed <= chunk.len);
        if (progress.message) |message| std.debug.assert(message.bytes.len <= scratch.len);
        remaining = remaining[progress.consumed..];
    }
    reader.finish() catch return;
}

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    fuzz_one(data[0..size]);
    return 0;
}

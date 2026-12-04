const std = @import("std");
const proto = @import("fuzz_support").proto;

const limits: proto.Limits = .{ .max_message_bytes = 4096, .max_field_bytes = 1024, .max_fields = 256 };

pub fn fuzz_one(input: []const u8) void {
    var decoder = proto.Decoder.init(input, limits) catch return;
    var count: usize = 0;
    while (decoder.next() catch return) |field| {
        count += 1;
        std.debug.assert(count <= limits.max_fields and field.number != 0);
        if (field.value != .bytes) continue;
        const bytes = field.value.bytes;
        const input_start = @intFromPtr(input.ptr);
        const bytes_start = @intFromPtr(bytes.ptr);
        std.debug.assert(bytes_start >= input_start);
        const offset = bytes_start - input_start;
        std.debug.assert(offset <= input.len and bytes.len <= input.len - offset);
    }
}

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    fuzz_one(data[0..size]);
    return 0;
}

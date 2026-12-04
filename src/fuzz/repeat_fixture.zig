/// Generates the same fixture bytes at compile time without runtime storage.
pub fn repeat_fixture(comptime pattern: []const u8, comptime count: usize) *const [pattern.len * count:0]u8 {
    const bytes = comptime build: {
        @setEvalBranchQuota(count * 3 + 1000);
        var buffer: [pattern.len * count:0]u8 = undefined;
        for (0..count) |index| @memcpy(buffer[index * pattern.len ..][0..pattern.len], pattern);
        buffer[buffer.len] = 0;
        break :build buffer;
    };
    return &bytes;
}

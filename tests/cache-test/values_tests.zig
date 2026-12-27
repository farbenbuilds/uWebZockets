const std = @import("std");
const supported = @import("test_support").cache_values.supported;

const Record = struct { id: u64, roles: [3]u16, metadata: ?u32 };
const Nested = struct { group: [2]?*const Record };
const Callback = *const fn (u32) void;
const Handler = struct { callback: Callback };
const Valid = union(enum) { current: Record, invalid };
const Invalid = union(enum) { current: Record, next: []const Record };

test "memory cache: only owned records and top-level copied bytes are storable" {
    try std.testing.expect(supported(u64));
    try std.testing.expect(supported([16]u8));
    try std.testing.expect(supported(Record));
    try std.testing.expect(supported(Valid));
    try std.testing.expect(supported([]const u8));
    try std.testing.expect(!supported([]u8));
    try std.testing.expect(!supported(void));
    try std.testing.expect(!supported([0]u8));
    try std.testing.expect(!supported(?[]const u8));
    try std.testing.expect(!supported(Nested));
    try std.testing.expect(!supported(Handler));
    try std.testing.expect(!supported(Invalid));
    try std.testing.expect(!supported(anyerror!*Record));
}

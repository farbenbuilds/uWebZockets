//! A borrowed pointer must be rejected even inside a nested optional field.
const uz = @import("uWebZockets");

const Metadata = struct { owner: ?*const u8 };
const Record = struct { metadata: Metadata };

pub fn main() void {
    _ = @sizeOf(uz.memory_cache.cache(Record, .{ .capacity = 2 }));
}

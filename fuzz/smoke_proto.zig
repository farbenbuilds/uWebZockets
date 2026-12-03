const target = @import("proto_wire.zig");

pub fn main() void {
    target.fuzz_one("");
    target.fuzz_one("\x08\x96\x01\x12\x03abc");
    target.fuzz_one("\x1a\x04\x08\x01");
    target.fuzz_one("\x08\x80");
}

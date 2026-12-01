const target = @import("grpc_frame.zig");

pub fn main() void {
    target.fuzz_one("");
    target.fuzz_one("\x00\x00\x00\x00\x04\x08\x01\x10\x02");
    target.fuzz_one("\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00");
    target.fuzz_one("\x01\x00\x00\x00\x02x");
}

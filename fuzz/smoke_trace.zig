const target = @import("trace_context.zig");

pub fn main() void {
    target.fuzz_one("");
    target.fuzz_one("00-11111111111111111111111111111111-2222222222222222-01");
    target.fuzz_one("01-11111111111111111111111111111111-2222222222222222-00-vendor");
    target.fuzz_one("00-00000000000000000000000000000000-2222222222222222-01");
    target.fuzz_one("tenant@vendor=one, second=two");
    target.fuzz_one("a=one,a=two");
    target.fuzz_one("a=x\r\n");
    const oversized: [513]u8 = @splat('a');
    target.fuzz_one(&oversized);
}

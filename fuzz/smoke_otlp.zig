const target = @import("otlp_trace.zig");

pub fn main() void {
    target.fuzz_one("");
    target.fuzz_one("\x0a\x05\x08\x02\x12\x01x");
    target.fuzz_one("\x0a\x02\x08\x11");
    target.fuzz_one("\x0a\x80");
    target.fuzz_one("http.route=/items/:id");
    target.fuzz_one("http.request.header.authorization=redacted");
    target.fuzz_one("key=\xff");
    const key: [64]u8 = @splat('k');
    const value: [256]u8 = @splat('v');
    target.fuzz_one(&(key ++ "=".* ++ value));
    const oversized: [4097]u8 = @splat('x');
    target.fuzz_one(&oversized);
}

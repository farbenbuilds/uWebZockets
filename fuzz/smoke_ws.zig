const target = @import("ws_masking.zig");

pub fn main() void {
    const seeds = [_][]const u8{
        "",
        "key!positionpayload",
        "\x07\x11\x22\x33\xfd\xff\xff\xff\xff\xff\xff\xff0123456789abcdefg",
        "\x00\x01\x02\x03\x00\x00\x00\x00\x00\x00\x00\x00",
        "\xaa\xbb\xcc\xdd\x07\x00\x00\x00\x00\x00\x00\x00fragmented masking payload",
    };
    for (seeds) |seed| target.fuzz_one(seed);
}

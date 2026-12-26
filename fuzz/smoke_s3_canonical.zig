const s3 = @import("fuzz_support").fuzz_s3;

pub fn main() void {
    s3.check_target("");
    for (s3.canonical_seeds) |seed| s3.check_target(seed);
    const limit: [8193]u8 = @splat('a');
    s3.check_target(limit[0..8191]);
    s3.check_target(&limit);
    s3.check_target("/bucket?x=1&x=1&x=3&x=2");
}

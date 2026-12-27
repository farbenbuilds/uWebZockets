const mcp = @import("fuzz_support").fuzz_mcp;

pub fn main() void {
    mcp.fuzz_one("");
    for (mcp.seeds) |seed| mcp.fuzz_one(seed);
    for (0..256) |id| mcp.fuzz_one(&.{@intCast(id)});

    // Only the trailing whitespace distinguishes the two schema limits.
    const args = "{\"id\":42}";
    var padded: [mcp.max_input_bytes]u8 = @splat(' ');
    @memcpy(padded[0..args.len], args);
    mcp.fuzz_one(padded[0 .. padded.len - 1]);
    mcp.fuzz_one(&padded);
}

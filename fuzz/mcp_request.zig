const mcp = @import("fuzz_support").fuzz_mcp;

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    mcp.fuzz_one(data[0..size]);
    return 0;
}

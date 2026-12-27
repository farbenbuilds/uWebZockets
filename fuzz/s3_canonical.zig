const s3 = @import("fuzz_support").fuzz_s3;

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    s3.check_target(data[0..size]);
    return 0;
}

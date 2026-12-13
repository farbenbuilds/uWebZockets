const std = @import("std");
const builtin = @import("builtin");
const tachyon = @import("tachyon");

const vector_bytes = switch (builtin.cpu.arch) {
    .x86, .x86_64 => if (std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) 32 else 16,
    else => 16,
};
const MaskVector = @Vector(vector_bytes / 4, u32);
const use_simd = switch (builtin.cpu.arch) {
    .x86, .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .sse2),
    .aarch64, .aarch64_be => std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon),
    else => false,
};

/// Apply the negotiated mask from a byte position within the frame.
pub const apply = if (use_simd) apply_simd else tachyon.unmask_at;

/// Full vectors consume whole key periods, leaving the tail at the same phase.
pub fn apply_simd(buffer: []u8, masking_key: tachyon.MaskingKey, position: u64) void {
    if (buffer.len < vector_bytes) return tachyon.unmask_at(buffer, masking_key, position);

    const shift: u5 = @intCast((position % 4) * 8);
    const word: u32 = @bitCast(masking_key);
    const rotated = if (builtin.cpu.arch.endian() == .little)
        std.math.rotr(u32, word, shift)
    else
        std.math.rotl(u32, word, shift);
    const key: MaskVector = @splat(rotated);
    var offset: usize = 0;
    while (buffer.len - offset >= vector_bytes) : (offset += vector_bytes) {
        const lane: *align(1) MaskVector = @ptrCast(buffer[offset..].ptr);
        lane.* ^= key;
    }
    tachyon.unmask_at(buffer[offset..], masking_key, position);
}

/// Applies a mask without vector instructions for portable fallback and tests.
pub fn apply_scalar(buffer: []u8, masking_key: tachyon.MaskingKey, position: u64) void {
    for (buffer, 0..) |*byte, offset| {
        const absolute = position +% @as(u64, @intCast(offset));
        byte.* ^= masking_key[absolute % masking_key.len];
    }
}

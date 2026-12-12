const tachyon = @import("tachyon");

/// Apply the negotiated mask from a byte position within the frame.
pub const apply = tachyon.unmask_at;
pub const apply_simd = tachyon.unmask_at;

/// Applies a mask without vector instructions for portable fallback and tests.
pub fn apply_scalar(buffer: []u8, masking_key: tachyon.MaskingKey, position: u64) void {
    for (buffer, 0..) |*byte, offset| {
        const absolute = position +% @as(u64, @intCast(offset));
        byte.* ^= masking_key[absolute % masking_key.len];
    }
}

const builtin = @import("builtin");
const std = @import("std");

/// Native escape scan width, or zero on targets using the scalar path.
pub const simd_lanes = switch (builtin.cpu.arch) {
    .x86, .x86_64 => if (std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) 32 else 0,
    .aarch64 => if (std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon)) 16 else 0,
    else => 0,
};
const EscapeMask = @Int(.unsigned, simd_lanes);

/// Writes HTML text with the five special ASCII bytes escaped. All other bytes
/// pass through unchanged. The input cannot overlap writer storage, and a
/// writer error can leave a partial result.
pub fn write_escaped(writer: *std.Io.Writer, input: []const u8) std.Io.Writer.Error!void {
    var run_start: usize = 0;
    var offset: usize = 0;

    if (comptime simd_lanes > 0) {
        while (input.len - offset >= simd_lanes) : (offset += simd_lanes) {
            const bytes = input[offset..][0..simd_lanes].*;
            var matches = escape_mask(bytes);
            while (matches != 0) : (matches &= matches - 1) {
                const index = offset + @ctz(matches);
                try write_match(writer, input[run_start..index], entity(input[index]));
                run_start = index + 1;
            }
        }
    }

    for (input[offset..], offset..) |byte, index| {
        const replacement = entity(byte);
        if (replacement.len == 0) continue;
        try write_match(writer, input[run_start..index], replacement);
        run_start = index + 1;
    }
    try writer.writeAll(input[run_start..]);
}

fn escape_mask(bytes: [simd_lanes]u8) EscapeMask {
    const ByteVector = @Vector(simd_lanes, u8);
    const values: ByteVector = @bitCast(bytes);
    const ampersands = values == @as(ByteVector, @splat('&'));
    const less_than = values == @as(ByteVector, @splat('<'));
    const greater_than = values == @as(ByteVector, @splat('>'));
    const quotes = values == @as(ByteVector, @splat('"'));
    const apostrophes = values == @as(ByteVector, @splat('\''));
    // Both SIMD targets are little-endian, with the first lane in the low bit.
    return @bitCast(ampersands | less_than | greater_than | quotes | apostrophes);
}

fn entity(byte: u8) []const u8 {
    return switch (byte) {
        '&' => "&amp;",
        '<' => "&lt;",
        '>' => "&gt;",
        '"' => "&quot;",
        '\'' => "&#39;",
        else => "",
    };
}

fn write_match(writer: *std.Io.Writer, prefix: []const u8, replacement: []const u8) std.Io.Writer.Error!void {
    if (prefix.len != 0) try writer.writeAll(prefix);
    try writer.writeAll(replacement);
}

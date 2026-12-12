const std = @import("std");
const tachyon = @import("tachyon");

extern fn uwz_version() callconv(.c) [*:0]const u8;

// Importing the public Zig root would define uwz_version locally and let
// the linker skip the archive member that also uses Tachyon.
pub fn main() !void {
    if (!tachyon.is_valid_utf8(std.mem.span(uwz_version()))) return error.InvalidVersion;
}

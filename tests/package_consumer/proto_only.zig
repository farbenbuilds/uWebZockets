const std = @import("std");
const proto = @import("uz.proto");

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    const input = args.next() orelse "standalone";
    var output: [256]u8 = undefined;
    var encoder = proto.Encoder.init(&output, .{});
    try encoder.write(1, .{ .bytes = input });

    var decoder = try proto.Decoder.init(encoder.written(), .{});
    const field = try decoder.next() orelse return error.MissingField;
    if (field.number != 1 or field.value != .bytes) return error.UnexpectedField;
    if (!std.mem.eql(u8, input, field.value.bytes)) return error.UnexpectedValue;
    if (try decoder.next() != null) return error.UnexpectedField;
}

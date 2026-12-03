const std = @import("std");
const escape = @import("test_support").template_escape;

test "template escape: entities are emitted and other bytes stay intact" {
    var output: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    try escape.write_escaped(&writer, "");
    try escape.write_escaped(&writer, "雪\x00\xff<&>\"' &amp;");
    try std.testing.expectEqualStrings("雪\x00\xff&lt;&amp;&gt;&quot;&#39; &amp;amp;", writer.buffered());
}

test "template escape: unaligned vectors and tails match a byte oracle" {
    var input: [256]u8 = undefined;
    for (&input, 0..) |*byte, index| byte.* = @truncate(index);

    var expected: [256 * 6]u8 = undefined;
    var actual: [256 * 6]u8 = undefined;
    for (0..33) |offset| {
        for (0..97) |length| {
            const bytes = input[offset..][0..length];
            var expected_writer: std.Io.Writer = .fixed(&expected);
            for (bytes) |byte| try write_reference_byte(&expected_writer, byte);

            var actual_writer: std.Io.Writer = .fixed(&actual);
            try escape.write_escaped(&actual_writer, bytes);
            try std.testing.expectEqualSlices(u8, expected_writer.buffered(), actual_writer.buffered());
        }
    }

    var expected_writer: std.Io.Writer = .fixed(&expected);
    for (&input) |byte| try write_reference_byte(&expected_writer, byte);
    var actual_writer: std.Io.Writer = .fixed(&actual);
    try escape.write_escaped(&actual_writer, &input);
    try std.testing.expectEqualSlices(u8, expected_writer.buffered(), actual_writer.buffered());
}

test "template escape: adjacent matches across vector boundaries retain byte order" {
    var input = @as([81]u8, @splat('&'));
    input[15..18].* = "<'\"".*;
    input[31..34].* = ">&<".*;
    input[63..66].* = "'>\"".*;

    var expected: [input.len * 6]u8 = undefined;
    var expected_writer: std.Io.Writer = .fixed(&expected);
    for (&input) |byte| try write_reference_byte(&expected_writer, byte);
    var actual: [input.len * 6]u8 = undefined;
    var actual_writer: std.Io.Writer = .fixed(&actual);
    try escape.write_escaped(&actual_writer, &input);
    try std.testing.expectEqualSlices(u8, expected_writer.buffered(), actual_writer.buffered());
}

test "template escape: bounded writer reports overflow" {
    var output: [37]u8 = undefined;
    const input = @import("test_support").repeat_fixture("a", 32) ++ "&";

    var exact_writer: std.Io.Writer = .fixed(&output);
    try escape.write_escaped(&exact_writer, input);
    try std.testing.expectEqualStrings(@import("test_support").repeat_fixture("a", 32) ++ "&amp;", exact_writer.buffered());

    var short_writer: std.Io.Writer = .fixed(output[0 .. output.len - 1]);
    try std.testing.expectError(error.WriteFailed, escape.write_escaped(&short_writer, input));

    var short_entity_writer: std.Io.Writer = .fixed(output[0..4]);
    try std.testing.expectError(error.WriteFailed, escape.write_escaped(&short_entity_writer, "&" ++ @import("test_support").repeat_fixture("a", 32)));
}

fn write_reference_byte(writer: *std.Io.Writer, byte: u8) std.Io.Writer.Error!void {
    switch (byte) {
        '&' => try writer.writeAll("&amp;"),
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        '"' => try writer.writeAll("&quot;"),
        '\'' => try writer.writeAll("&#39;"),
        else => try writer.writeByte(byte),
    }
}

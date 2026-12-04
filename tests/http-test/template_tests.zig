const std = @import("std");
const template = @import("test_support").public_api.template;

const Item = struct {
    id: i32,
    message: []const u8,
    show: bool,
};

const Page = struct {
    items: []const Item,
    heading: Heading,
};

const Heading = struct {
    text: []const u8,
};

test "template: renders a document with typed paths, branches, loops, and escaping" {
    const source =
        \\<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Page</title></head><body>
        \\<!-- <static> --><h1>{{ heading.text }}</h1>
        \\<ul>{{ for item in items }}{{ if item.show }}<li>{{ item.id }}: {{ item.message }}</li>{{ end }}{{ end }}</ul>
        \\</body></html>
    ;
    const expected =
        \\<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Page</title></head><body>
        \\<!-- <static> --><h1>A &amp; B</h1>
        \\<ul><li>-2147483648: &lt;&gt;&quot;&#39;&amp; 東京</li><li>3: plain</li></ul>
        \\</body></html>
    ;
    const page: Page = .{
        .heading = .{ .text = "A & B" },
        .items = &.{
            .{ .id = std.math.minInt(i32), .message = "<>\"'& 東京", .show = true },
            .{ .id = 2, .message = "hidden", .show = false },
            .{ .id = 3, .message = "plain", .show = true },
        },
    };
    var bytes: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try template.render(&writer, source, page);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "template: resolves enclosing locals and root fields in nested loops" {
    const Group = struct {
        name: []const u8,
        values: [2]u8,
    };
    const groups = [_]Group{.{ .name = "A", .values = .{ 1, 2 } }};
    var bytes: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try template.render(
        &writer,
        "{{ for group in groups }}{{ for value in group.values }}{{ group.name }}{{ value }}{{ separator }}{{ end }}{{ end }}",
        .{ .groups = &groups, .separator = [_]u8{'&'} },
    );
    try std.testing.expectEqualStrings("A1&amp;A2&amp;", writer.buffered());
}

test "template: handles empty models and reports writer exhaustion" {
    var bytes: [3]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try template.render(&writer, "", .{});
    try template.render(&writer, "{{ for item in items }}{{ item }}{{ end }}", .{ .items = @as([]const u8, "") });
    try std.testing.expectEqualStrings("", writer.buffered());
    try std.testing.expectError(error.WriteFailed, template.render(&writer, "{{ text }}", .{ .text = "&" }));
}

test "template: accepts dense HTML at the source size limit" {
    const source = comptime @import("test_support").repeat_fixture("<p></p>", 9000) ++ @import("test_support").repeat_fixture("<hr>", 634);
    var bytes: [source.len]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try template.render(&writer, source, .{});
    try std.testing.expectEqualStrings(source, writer.buffered());
}

test "template: accepts the full instruction count with nested local scopes" {
    const source = comptime @import("test_support").repeat_fixture("{{ for item in items }}", 16) ++ @import("test_support").repeat_fixture("{{ text }}", 1008) ++ @import("test_support").repeat_fixture("{{ end }}", 16);
    var bytes: [1]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try template.render(&writer, source, .{ .items = [0]bool{}, .text = "x" });
    try std.testing.expectEqualStrings("", writer.buffered());
}

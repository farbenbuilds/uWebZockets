const std = @import("std");
const template = @import("template");
const options = @import("template_options");

const Item = struct { value: []const u8 };

export fn render_invalid() bool {
    var storage: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    // The build checks the compile diagnostic before this function can run.
    template.render(&writer, options.source, .{
        .items = [0]Item{},
        .text = "text",
        .visible = false,
    }) catch return false;
    return true;
}

//! Compile-time validation of the HTML text contexts supported by templates.
const std = @import("std");

/// Tracks explicit element nesting across successive literal spans.
pub const Elements = struct {
    names: [64][]const u8 = undefined,
    depth: usize = 0,
};

/// Every literal must end in HTML data state before a directive can run.
pub fn scan(literal: []const u8, floor: usize, elements: *Elements) void {
    var remaining = literal;
    while (std.mem.indexOfScalar(u8, remaining, '<')) |open| {
        const markup = remaining[open..];
        remaining = markup[markup_length(markup, floor, elements)..];
    }
}

fn markup_length(markup: []const u8, floor: usize, elements: *Elements) usize {
    const doctype = "<!doctype html>";
    if (markup.len >= doctype.len and std.ascii.eqlIgnoreCase(markup[0..doctype.len], doctype)) return doctype.len;
    if (std.mem.startsWith(u8, markup, "<!--")) return comment_length(markup[4..]) + 4;
    if (std.mem.startsWith(u8, markup, "</")) return close_element(markup, floor, elements);
    return open_element(markup, elements);
}

fn comment_length(input: []const u8) usize {
    if (std.mem.startsWith(u8, input, ">") or std.mem.startsWith(u8, input, "->")) {
        @compileError("template: invalid HTML comment");
    }
    const end = std.mem.indexOf(u8, input, "--") orelse @compileError("template: directive or end of source inside HTML comment");
    if (!std.mem.startsWith(u8, input[end..], "-->")) @compileError("template: invalid HTML comment");
    return end + 3;
}

fn close_element(markup: []const u8, floor: usize, elements: *Elements) usize {
    const name = tag_name(markup[2..]);
    const end = closing_tag_end(markup, name.len + 2);
    if (elements.depth <= floor or !std.ascii.eqlIgnoreCase(elements.names[elements.depth - 1], name)) {
        @compileError("template: mismatched HTML closing tag");
    }
    elements.depth -= 1;
    return end;
}

fn open_element(markup: []const u8, elements: *Elements) usize {
    const name = tag_name(markup[1..]);
    if (one_of(name, &.{ "script", "style", "noscript", "xmp", "textarea", "iframe", "noembed", "noframes", "plaintext", "svg", "math" })) {
        @compileError("template: unsupported raw-text or foreign HTML element");
    }
    const is_void = one_of(name, &.{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr" });
    const end = opening_tag_end(markup, name.len + 1, is_void);
    if (is_void) return end;
    if (std.ascii.eqlIgnoreCase(name, "title")) return end + static_title_length(markup[end..]);
    if (elements.depth == elements.names.len) @compileError("template: HTML nesting exceeds 64");
    elements.names[elements.depth] = name;
    elements.depth += 1;
    return end;
}

fn static_title_length(input: []const u8) usize {
    const end = std.mem.indexOfScalar(u8, input, '<') orelse @compileError("template: title must contain only static text");
    const closing = input[end..];
    const prefix = "</title";
    if (closing.len < prefix.len or !std.ascii.eqlIgnoreCase(closing[0..prefix.len], prefix)) {
        @compileError("template: title must contain only static text");
    }
    return end + closing_tag_end(closing, prefix.len);
}

fn tag_name(input: []const u8) []const u8 {
    if (input.len == 0 or !std.ascii.isAlphabetic(input[0])) {
        @compileError("template: expected complete HTML markup before directive or end of source");
    }
    var end: usize = 1;
    while (end < input.len and (std.ascii.isAlphanumeric(input[end]) or input[end] == '-')) end += 1;
    return input[0..end];
}

fn closing_tag_end(markup: []const u8, name_end: usize) usize {
    const end = skip_whitespace(markup, name_end);
    if (end == markup.len or markup[end] != '>') @compileError("template: invalid HTML closing tag");
    return end + 1;
}

fn opening_tag_end(markup: []const u8, name_end: usize, is_void: bool) usize {
    var end = name_end;
    while (true) {
        const start = skip_whitespace(markup, end);
        if (start == markup.len) @compileError("template: directive or end of source inside HTML tag");
        if (markup[start] == '>') return start + 1;
        if (is_void and std.mem.startsWith(u8, markup[start..], "/>")) return start + 2;
        if (start == end) @compileError("template: invalid HTML opening tag");
        end = attribute_end(markup, start);
    }
}

fn attribute_end(markup: []const u8, start: usize) usize {
    var name_end = start;
    while (name_end < markup.len and attribute_name_byte(markup[name_end])) name_end += 1;
    if (name_end == start) @compileError("template: invalid HTML attribute name");
    const equals = skip_whitespace(markup, name_end);
    if (equals == markup.len or markup[equals] != '=') return name_end;
    const quote = skip_whitespace(markup, equals + 1);
    if (quote == markup.len or (markup[quote] != '"' and markup[quote] != '\'')) {
        @compileError("template: HTML attribute values must be quoted literals");
    }
    const end = std.mem.indexOfScalarPos(u8, markup, quote + 1, markup[quote]) orelse
        @compileError("template: directive or end of source inside HTML attribute");
    return end + 1;
}

fn attribute_name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == ':' or byte == '.';
}

fn skip_whitespace(input: []const u8, offset: usize) usize {
    var end = offset;
    while (end < input.len) : (end += 1) {
        switch (input[end]) {
            '\t', '\n', '\x0c', '\r', ' ' => {},
            else => break,
        }
    }
    return end;
}

fn one_of(name: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.ascii.eqlIgnoreCase(name, choice)) return true;
    return false;
}

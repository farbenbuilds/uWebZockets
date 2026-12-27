//! Log fields, span attributes and exported vendor state share one key policy.
const std = @import("std");

const names = std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{"authorization"}, .{"cookie"},       .{"cookies"},     .{"query"},     .{"password"},
    .{"passwd"},        .{"token"},        .{"jwt"},         .{"secret"},    .{"credentials"},
    .{"credential"},    .{"referer"},      .{"location"},    .{"url"},       .{"apikey"},
    .{"target"},        .{"statement"},    .{"bearer"},      .{"sessionid"}, .{"accesstoken"},
    .{"refreshtoken"},  .{"clientsecret"}, .{"querystring"}, .{"uri"},       .{"path"},
    .{"tracestate"},
});

/// Inspect components so HTTP header names and namespaced attributes match
/// regardless of case and the choice of hyphens or underscores.
pub fn sensitive(key: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(key, "db.statement.name")) return false;
    var parts = std.mem.tokenizeAny(u8, key, ".-_ /:\t@*");
    var api = false;
    while (parts.next()) |part| {
        if (names.has(part)) return true;
        if (api and std.ascii.eqlIgnoreCase(part, "key")) return true;
        api = std.ascii.eqlIgnoreCase(part, "api");
    }
    return false;
}

/// Copy non-sensitive members of a validated tracestate in order. In-place
/// compaction is safe because the writer never overtakes an unread member.
pub fn copy_tracestate(state: []const u8, output: []u8) []const u8 {
    std.debug.assert(output.len >= state.len);
    var members = std.mem.splitScalar(u8, state, ',');
    var len: usize = 0;
    while (members.next()) |raw| {
        const member = std.mem.trim(u8, raw, " \t");
        if (member.len == 0) continue;
        const equals = std.mem.findScalar(u8, member, '=') orelse return "";
        if (sensitive(member[0..equals])) continue;
        if (len != 0) {
            output[len] = ',';
            len += 1;
        }
        @memmove(output[len..][0..member.len], member);
        len += member.len;
    }
    return output[0..len];
}

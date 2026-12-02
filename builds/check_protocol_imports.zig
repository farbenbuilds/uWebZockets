//! Check the direction of the optional protocol imports in the source tree.

const std = @import("std");
const log = std.log.scoped(.protocol_imports);

const Scope = enum { core, proto };

const list_arguments = [_][]const u8{ "rg", "--files", "--null", "--glob", "*.zig" };
const core_arguments = list_arguments ++ [_][]const u8{
    "--glob", "!src/proto/**",
    "--glob", "!src/grpc/**",
    "--glob", "!src/tests/**",
    "--glob", "!src/fuzz/**",
    "--glob", "!src/fuzz_support.zig",
    "--glob", "!src/trace/**",
    "src",
};
const proto_arguments = list_arguments ++ [_][]const u8{"src/proto"};

pub fn main(init: std.process.Init) !void {
    if (!try check_sources(init.io, init.gpa, .core, &core_arguments)) std.process.exit(1);
    log.info("core sources have no Protobuf or gRPC imports", .{});
    if (!try check_sources(init.io, init.gpa, .proto, &proto_arguments)) std.process.exit(1);
    log.info("Protobuf sources are standalone", .{});
}

fn check_sources(io: std.Io, allocator: std.mem.Allocator, scope: Scope, arguments: []const []const u8) !bool {
    // Keep ripgrep's source exclusions and ignore rules.
    const listing = try std.process.run(allocator, io, .{ .argv = arguments });
    defer allocator.free(listing.stdout);
    defer allocator.free(listing.stderr);
    if (listing.term != .exited or listing.term.exited > 1) {
        log.err("could not list source files: {s}", .{listing.stderr});
        return error.SourceListingFailed;
    }

    var valid = true;
    var files = std.mem.tokenizeScalar(u8, listing.stdout, 0);
    while (files.next()) |file| {
        const source = try std.Io.Dir.cwd().readFileAllocOptions(io, file, allocator, .unlimited, .of(u8), 0);
        defer allocator.free(source);
        if (!try check_file(allocator, scope, file, source)) valid = false;
    }
    return valid;
}

fn check_file(allocator: std.mem.Allocator, scope: Scope, file: []const u8, source: [:0]const u8) !bool {
    var tokenizer = std.zig.Tokenizer.init(source);
    var valid = true;
    while (true) {
        const builtin = tokenizer.next();
        if (builtin.tag == .eof) break;
        if (builtin.tag != .builtin or !std.mem.eql(u8, source[builtin.loc.start..builtin.loc.end], "@import")) continue;
        if (tokenizer.next().tag != .l_paren) continue;
        const operand = tokenizer.next();
        if (operand.tag != .string_literal) continue;
        const path = try std.zig.string_literal.parseAlloc(allocator, source[operand.loc.start..operand.loc.end]);
        defer allocator.free(path);
        if (allows_import(scope, path)) continue;

        const message = switch (scope) {
            .core => "core sources import an optional protocol module",
            .proto => "Protobuf sources import outside the standalone module",
        };
        const line = std.mem.count(u8, source[0..builtin.loc.start], "\n") + 1;
        log.err("{s}:{d}: {s}", .{ file, line, message });
        valid = false;
    }
    return valid;
}

fn allows_import(scope: Scope, path: []const u8) bool {
    switch (scope) {
        .core => {
            inline for (.{ "proto", "grpc" }) |name| {
                if (std.mem.eql(u8, path, "uz." ++ name)) return false;
                if (std.mem.startsWith(u8, path, name ++ "/")) return false;
                if (std.mem.find(u8, path, "/" ++ name ++ "/") != null) return false;
            }
            return true;
        },
        .proto => {
            if (std.mem.eql(u8, path, "std")) return true;
            if (!std.mem.endsWith(u8, path, ".zig")) return false;
            var segments = std.mem.splitScalar(u8, path[0 .. path.len - ".zig".len], '/');
            while (segments.next()) |segment| {
                if (segment.len == 0) return false;
                for (segment) |byte| {
                    if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return false;
                }
            }
            return true;
        },
    }
}

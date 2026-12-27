const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;

test "memory cache: optional storage preserves the HTTP ETag namespace" {
    try std.testing.expectEqual(options.cache, @hasDecl(uz.memory_cache, "Key"));
    try std.testing.expect(!@hasDecl(uz.cache, "Key"));
    var buffer: uz.cache.EtagBuffer = undefined;
    try std.testing.expectEqual(buffer.len, uz.cache.etag("worker", &buffer).len);
}

const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;

test "jobs: optional queue requires SQL and follows its own native flag" {
    try std.testing.expectEqual(options.jobs, @hasDecl(uz.jobs, "Enqueue"));
    try std.testing.expect(!options.jobs or options.sql);
}

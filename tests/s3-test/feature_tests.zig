const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;

test "s3: optional module follows the native feature flag" {
    try std.testing.expectEqual(options.s3, @hasDecl(uz.s3, "Config"));
}

const std = @import("std");
const options = @import("module_options");
const uz = @import("test_support").public_api;

test "observability: native module exports follow independent build flags" {
    try std.testing.expectEqual(options.metrics, @hasDecl(uz.metrics, "Registry"));
    try std.testing.expectEqual(options.trace, @hasDecl(uz.trace, "Worker"));
    try std.testing.expectEqual(options.trace, @hasDecl(uz.otlp, "Exporter"));
    try std.testing.expectEqual(options.metrics or options.trace, @hasDecl(uz.diagnostics, "begin"));
    try std.testing.expect(@hasDecl(uz.logging, "Ring"));
}

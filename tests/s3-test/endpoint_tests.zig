const std = @import("std");
const s3 = @import("test_support").public_api.s3;
const testing = std.testing;

const public: s3.Endpoint = .{ .peer = "52.216.1.2", .authority = "s3.us-east-1.amazonaws.com" };
const local: s3.Endpoint = .{ .peer = "127.0.0.1", .authority = "localhost", .port = 9000 };

test "s3: endpoints bind one numeric address, authority and port" {
    try s3.validate_endpoint(public, &.{});
    try s3.validate_endpoint(.{ .peer = "2600:1f18::1", .authority = public.authority }, &.{});
    try testing.expectError(error.EndpointDenied, s3.validate_endpoint(public, &.{local}));
    try testing.expectError(error.EndpointDenied, s3.validate_endpoint(local, &.{}));
    try s3.validate_endpoint(local, &.{ public, local });
    var different = local;
    different.port += 1;
    try testing.expectError(error.EndpointDenied, s3.validate_endpoint(different, &.{local}));
    different = local;
    different.authority = "local";
    try testing.expectError(error.EndpointDenied, s3.validate_endpoint(different, &.{local}));
    different = local;
    different.peer = "127.0.0.2";
    try testing.expectError(error.EndpointDenied, s3.validate_endpoint(different, &.{local}));
    for ([_][]const u8{ "10.0.0.7", "172.16.1.2", "192.168.0.3", "::1", "fd27::7" }) |peer| {
        const site: s3.Endpoint = .{ .peer = peer, .authority = "minio.local" };
        try testing.expectError(error.EndpointDenied, s3.validate_endpoint(site, &.{}));
        try s3.validate_endpoint(site, &.{site});
    }
}

test "s3: endpoints reject special networks even when listed" {
    for ([_][]const u8{
        "0.0.0.0",       "169.254.169.254",  "100.100.100.200",        "192.0.0.8",       "192.0.2.2",   "198.18.1.1",
        "198.51.100.9",  "203.0.113.4",      "224.0.0.1",              "255.255.255.255", "::",          "fe80::1",
        "fd00:ec2::254", "::ffff:127.0.0.1", "::ffff:169.254.169.254", "64:ff9b::1",      "2001:db8::1", "2002:7f00:1::",
        "ff02::1",
    }) |peer| {
        const endpoint: s3.Endpoint = .{ .peer = peer, .authority = local.authority };
        try testing.expectError(error.EndpointDenied, s3.validate_endpoint(endpoint, &.{endpoint}));
    }
}

test "s3: endpoints reject implicit DNS lookups and ambiguous authorities" {
    for ([_][]const u8{ "localhost", "https://host", "", "127.0.0.1:443", "[::1]", "fe80::1%2" }) |peer| {
        const endpoint: s3.Endpoint = .{ .peer = peer, .authority = local.authority };
        try testing.expectError(error.InvalidEndpoint, s3.validate_endpoint(endpoint, &.{endpoint}));
    }
    for ([_][]const u8{ "", "https://host", "user@name", "example.org:443", "a/b", "a\r\n", "127.0.0.1", "a..b", "S3.test" }) |authority| {
        const endpoint: s3.Endpoint = .{ .peer = public.peer, .authority = authority };
        try testing.expectError(error.InvalidEndpoint, s3.validate_endpoint(endpoint, &.{}));
    }
    var no_port = public;
    no_port.port = 0;
    try testing.expectError(error.InvalidEndpoint, s3.validate_endpoint(no_port, &.{}));
    try testing.expectError(error.InvalidEndpoint, s3.validate_endpoint(public, &(@as([33]s3.Endpoint, @splat(public)))));
}

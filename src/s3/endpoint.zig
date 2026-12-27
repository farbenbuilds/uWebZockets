const std = @import("std");
const request = @import("../client/request.zig");

/// Numeric TCP destination paired with the DNS name used for TLS and signing.
pub const Endpoint = struct {
    peer: []const u8,
    authority: []const u8,
    port: u16 = 443,
};

pub const Error = error{ InvalidEndpoint, EndpointDenied };

const Network = enum { public, private, blocked };

/// The caller supplies numeric addresses, so validation and connect never resolve
/// a name twice. A private network needs an exact deployment-owned allowlist pin.
pub fn validate_endpoint(endpoint: Endpoint, allowlist: []const Endpoint) Error!void {
    if (endpoint.port == 0 or endpoint.peer.len > 45 or allowlist.len > 32) return error.InvalidEndpoint;
    if (!request.valid_authority(endpoint.authority)) return error.InvalidEndpoint;
    var has_letter = false;
    for (endpoint.authority) |c| {
        if (std.ascii.isUpper(c)) return error.InvalidEndpoint;
        has_letter = has_letter or std.ascii.isLower(c);
    }
    if (!has_letter) return error.InvalidEndpoint;
    const peer = std.Io.net.IpAddress.parse(endpoint.peer, endpoint.port) catch return error.InvalidEndpoint;
    const network = switch (peer) {
        .ip4 => |v4| classify_v4(v4.bytes),
        .ip6 => |v6| classify_v6(v6.bytes),
    };
    if (network == .blocked) return error.EndpointDenied;
    if (network == .public and allowlist.len == 0) return;
    for (allowlist) |pin| {
        if (endpoint.port != pin.port or !std.mem.eql(u8, endpoint.authority, pin.authority)) continue;
        if (std.mem.eql(u8, endpoint.peer, pin.peer)) return;
    }
    return error.EndpointDenied;
}

fn classify_v4(ip: [4]u8) Network {
    const a, const b, const c, _ = ip;
    if (a == 10 or a == 127 or (a == 172 and b >= 16 and b <= 31) or (a == 192 and b == 168)) return .private;
    if (a == 0 or a >= 224 or (a == 169 and b == 254) or (a == 100 and b >= 64 and b <= 127)) return .blocked;
    if (a == 192 and ((b == 0 and (c == 0 or c == 2)) or (b == 88 and c == 99))) return .blocked;
    if (a == 198 and (b == 18 or b == 19 or (b == 51 and c == 100))) return .blocked;
    if (a == 203 and b == 0 and c == 113) return .blocked;
    return .public;
}

fn classify_v6(ip: [16]u8) Network {
    const value = std.mem.readInt(u128, &ip, .big);
    // The EC2 metadata address lies inside unique local space.
    if (value == 0xfd00_0ec2_0000_0000_0000_0000_0000_0254) return .blocked;
    if (value == 1 or ip[0] & 0xfe == 0xfc) return .private;
    // Restrict global unicast further to exclude transition and documentation nets.
    if (ip[0] & 0xe0 != 0x20) return .blocked;
    const prefix = std.mem.readInt(u32, ip[0..4], .big);
    if (prefix & 0xffff_fe00 == 0x2001_0000 or prefix == 0x2001_0db8) return .blocked;
    if (prefix & 0xffff_0000 == 0x2002_0000 or prefix & 0xffff_f000 == 0x3fff_0000) return .blocked;
    return .public;
}

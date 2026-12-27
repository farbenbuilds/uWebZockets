//! Admission policy for every MCP request, including initialization and SSE.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const cookie = @import("../http/cookie.zig");
const sessions = @import("sessions.zig");

pub const max_credential_bytes = 4096;
pub const max_origin_bytes = 512;
pub const max_csrf_bytes = 256;
pub const max_origins = 32;
pub const max_cookies = 32;

/// The development identity can only be issued by the guarded loopback mode.
pub const Scheme = enum { bearer, cookie, mtls, development };

/// Return a stable public audit ID valid for this dispatch, never a credential.
pub const Identity = struct {
    principal: []const u8,
    scheme: Scheme,
};

/// Authenticate using the application's trusted middleware or session service.
pub const Authenticate = *const fn (?*anyopaque, *const Request) ?Identity;

/// Verify X-CSRF-Token against the same authenticated cookie, e.g. Session.verify_csrf.
pub const VerifyCsrf = *const fn (?*anyopaque, *const Request, []const u8) bool;

/// Context and exact HTTP(S) origins must remain valid for the worker's lifetime.
pub const Policy = struct {
    allowed_origins: []const []const u8 = &.{},
    context: ?*anyopaque = null,
    authenticate: ?Authenticate = null,
    verify_csrf: ?VerifyCsrf = null,
    unauthenticated_loopback_development: bool = false,
};

/// Validate at startup, before registering the endpoint on a trusted listener.
pub fn valid_policy(policy: Policy) bool {
    if (policy.unauthenticated_loopback_development and policy.authenticate != null) return false;
    if (policy.authenticate == null and policy.verify_csrf != null) return false;
    if (policy.allowed_origins.len > max_origins) return false;
    for (policy.allowed_origins) |origin| {
        if (!valid_origin(origin)) return false;
    }
    return true;
}

/// Unlike a missing field, an ambiguous or malformed field must never select a default.
pub fn unique_header(
    request: *const Request,
    name: []const u8,
    limit: usize,
) error{InvalidHeader}!?[]const u8 {
    var found: ?[]const u8 = null;
    var headers = request.header_entries();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
        if (found != null) return error.InvalidHeader;
        const value = header.value;
        if (value.len > limit or std.mem.trimStart(u8, value, " ").len == 0) {
            return error.InvalidHeader;
        }
        for (value) |byte| {
            if (byte < ' ' or byte > '~') return error.InvalidHeader;
        }
        found = value;
    }
    return found;
}

/// Validate untrusted headers before invoking any credential callbacks.
pub fn authorize(
    policy: Policy,
    request: *const Request,
) error{ InvalidHeader, Unauthorized, Forbidden }!Identity {
    const requirement = try check_origin(policy.allowed_origins, request);
    const auth = try unique_header(request, "authorization", max_credential_bytes);
    const cookies = try unique_header(request, "cookie", max_credential_bytes);
    const csrf = try unique_header(request, "x-csrf-token", max_csrf_bytes);
    if (requirement == .explicit_bearer and (auth == null or cookies != null or policy.unauthenticated_loopback_development)) {
        return error.Forbidden;
    }
    if (auth) |value| {
        if (!std.ascii.startsWithIgnoreCase(value, "Bearer ")) return error.InvalidHeader;
        if (!valid_token(std.mem.trimStart(u8, value["Bearer ".len..], " "))) {
            return error.InvalidHeader;
        }
    }
    if (cookies) |value| {
        if (!valid_cookies(value)) return error.InvalidHeader;
    }
    if (csrf) |value| {
        if (!valid_token(value)) return error.InvalidHeader;
    }
    if (policy.unauthenticated_loopback_development) {
        if (policy.authenticate != null or policy.verify_csrf != null) return error.Unauthorized;
        return .{ .principal = "loopback", .scheme = .development };
    }
    const authenticate = policy.authenticate orelse return error.Unauthorized;
    const user = authenticate(policy.context, request) orelse return error.Unauthorized;
    if (requirement == .explicit_bearer and user.scheme != .bearer) return error.Forbidden;
    if (!sessions.valid_principal(user.principal)) return error.Unauthorized;
    switch (user.scheme) {
        .development => return error.Unauthorized,
        .mtls => {},
        .bearer => if (auth == null) return error.Unauthorized,
        .cookie => {
            if (cookies == null) return error.Unauthorized;
            const verify = policy.verify_csrf orelse return error.Forbidden;
            const token = csrf orelse return error.Forbidden;
            if (!verify(policy.context, request, token)) return error.Forbidden;
        },
    }
    return user;
}

/// Both bearer and CSRF tokens use the token68 alphabet with optional trailing padding.
fn valid_token(value: []const u8) bool {
    const bytes = std.mem.trimEnd(u8, value, "=");
    if (bytes.len == 0) return false;
    for (bytes) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~', '+', '/' => {},
            else => return false,
        }
    }
    return true;
}

fn valid_cookies(value: []const u8) bool {
    var names: [max_cookies][]const u8 = undefined;
    var count: usize = 0;
    var pairs = cookie.iterator(value);
    while (pairs.next()) |pair| {
        if (count == names.len) return false;
        for (names[0..count]) |name| {
            if (std.mem.eql(u8, name, pair.name)) return false;
        }
        names[count] = pair.name;
        count += 1;
    }
    // The HTTP iterator skips malformed pairs. No such ambiguity is allowed here.
    return count == std.mem.countScalar(u8, value, ';') + 1;
}

const Requirement = enum { normal, explicit_bearer };

fn check_origin(
    allowed: []const []const u8,
    request: *const Request,
) error{ InvalidHeader, Forbidden }!Requirement {
    if (allowed.len > max_origins) return error.Forbidden;
    const origin = try unique_header(request, "origin", max_origin_bytes) orelse {
        // Fetch metadata identifies browser traffic even when Origin was stripped.
        if (request.has_header("sec-fetch-site") or
            request.has_header("sec-fetch-dest") or request.has_header("sec-fetch-user"))
        {
            return error.Forbidden;
        }
        // Node fetch adds a lone CORS mode even to server-side SDK requests.
        const mode = try unique_header(request, "sec-fetch-mode", 32) orelse return .normal;
        if (!std.mem.eql(u8, mode, "cors")) return error.Forbidden;
        return .explicit_bearer;
    };
    if (std.mem.eql(u8, origin, "null")) return error.Forbidden;
    if (!valid_origin(origin)) return error.InvalidHeader;
    for (allowed) |candidate| {
        if (std.mem.eql(u8, candidate, origin)) return .normal;
    }
    return error.Forbidden;
}

fn valid_origin(value: []const u8) bool {
    if (value.len == 0 or value.len > max_origin_bytes) return false;
    const uri = std.Uri.parse(value) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) {
        return false;
    }
    if (uri.user != null or !uri.path.isEmpty()) return false;
    if (uri.query != null or uri.fragment != null) return false;
    const host = (uri.host orelse return false).percent_encoded;
    if (host[0] == '[') {
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return false;
    } else {
        std.Io.net.HostName.validate(host) catch return false;
    }
    const suffix = value[uri.scheme.len + "://".len + host.len ..];
    if (uri.port == null) return suffix.len == 0;
    if (suffix.len < 2 or suffix[0] != ':') return false;
    for (suffix[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

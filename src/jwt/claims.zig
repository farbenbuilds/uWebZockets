//! Registered JWT claim extraction and policy evaluation.
const std = @import("std");

/// Maximum number of entries in a registered audience array.
pub const max_audiences = 16;

/// RFC 7519 permits either one audience string or an array of strings.
pub const Audience = union(enum) {
    single: []const u8,
    multiple: []const []const u8,
};

/// Registered claims borrowed from the caller's verification storage.
pub const Claims = struct {
    iss: ?[]const u8 = null,
    aud: ?Audience = null,
    sub: ?[]const u8 = null,
    jti: ?[]const u8 = null,
    exp: ?i64 = null,
    nbf: ?i64 = null,
    iat: ?i64 = null,

    /// Copies registered claims for deferred use. Supply distinct storage for
    /// audience array entries and all string bytes. Neither buffer may overlap
    /// the input. Insufficient space leaves both buffers untouched.
    pub fn keep(self: Claims, audiences: [][]const u8, bytes: []u8) error{CapacityExceeded}!Claims {
        var needed: usize = 0;
        for ([_]?[]const u8{ self.iss, self.sub, self.jti }) |field| {
            if (field) |value| needed +|= value.len;
        }
        if (self.aud) |aud| switch (aud) {
            .single => |value| needed +|= value.len,
            .multiple => |values| {
                if (values.len > max_audiences or values.len > audiences.len) return error.CapacityExceeded;
                for (values) |value| needed +|= value.len;
            },
        };
        if (needed > bytes.len) return error.CapacityExceeded;

        var result = self;
        var free = bytes;
        if (self.iss) |value| result.iss = copy_string(&free, value);
        if (self.sub) |value| result.sub = copy_string(&free, value);
        if (self.jti) |value| result.jti = copy_string(&free, value);
        if (self.aud) |aud| switch (aud) {
            .single => |value| result.aud = .{ .single = copy_string(&free, value) },
            .multiple => |values| {
                const entries = audiences[0..values.len];
                for (values, entries) |value, *entry| entry.* = copy_string(&free, value);
                result.aud = .{ .multiple = entries };
            },
        };
        return result;
    }

    fn copy_string(free: *[]u8, value: []const u8) []const u8 {
        const written = free.*[0..value.len];
        @memcpy(written, value);
        free.* = free.*[value.len..];
        return written;
    }
};

/// Selects required claim presence independently from comparison rules.
pub const RequiredClaims = struct {
    exp: bool = true,
    nbf: bool = false,
    iat: bool = false,
    iss: bool = false,
    aud: bool = false,
    sub: bool = false,
    jti: bool = false,
};

/// Validation policy for one token type and issuer. NumericDate claims use
/// signed integer Unix seconds. Expected issuer, audience, and subject also
/// require their respective claims to be present.
pub const Policy = struct {
    now: i64,
    clock_skew_seconds: u32 = 0,
    required: RequiredClaims = .{},
    issuer: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    expected_type: ?[]const u8 = null,
};

/// Validation failures shared by typed and registered-claim decoding.
pub const ClaimError = error{
    AudienceMismatch,
    CapacityExceeded,
    Expired,
    IssuedInFuture,
    IssuerMismatch,
    MalformedClaims,
    MissingClaim,
    NotYetValid,
    SubjectMismatch,
};

pub fn validate(object: std.json.ObjectMap, policy: Policy, allocator: std.mem.Allocator) ClaimError!Claims {
    const claims: Claims = .{
        .iss = try string_claim(object, "iss"),
        .aud = if (object.get("aud")) |value| try audience_claim(value, allocator) else null,
        .sub = try string_claim(object, "sub"),
        .jti = try string_claim(object, "jti"),
        .exp = try time_claim(object, "exp"),
        .nbf = try time_claim(object, "nbf"),
        .iat = try time_claim(object, "iat"),
    };
    try require_claims(claims, policy.required);
    try check_time(claims, policy);
    try check_identity(claims, policy);
    return claims;
}

fn time_claim(object: std.json.ObjectMap, name: []const u8) ClaimError!?i64 {
    const value = object.get(name) orelse return null;
    if (value != .number_string) return error.MalformedClaims;
    return std.fmt.parseInt(i64, value.number_string, 10) catch return error.MalformedClaims;
}

fn string_claim(object: std.json.ObjectMap, name: []const u8) ClaimError!?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return error.MalformedClaims;
    return value.string;
}

fn audience_claim(value: std.json.Value, allocator: std.mem.Allocator) ClaimError!Audience {
    if (value == .string) return .{ .single = value.string };
    if (value != .array or value.array.items.len == 0) return error.MalformedClaims;
    if (value.array.items.len > max_audiences) return error.CapacityExceeded;
    const audiences = allocator.alloc([]const u8, value.array.items.len) catch return error.CapacityExceeded;
    for (value.array.items, audiences) |item, *dest| {
        if (item != .string) return error.MalformedClaims;
        dest.* = item.string;
    }
    return .{ .multiple = audiences };
}

fn require_claims(claims: Claims, required: RequiredClaims) ClaimError!void {
    if ((required.exp and claims.exp == null) or
        (required.nbf and claims.nbf == null) or
        (required.iat and claims.iat == null) or
        (required.iss and claims.iss == null) or
        (required.aud and claims.aud == null) or
        (required.sub and claims.sub == null) or
        (required.jti and claims.jti == null)) return error.MissingClaim;
}

fn check_time(claims: Claims, policy: Policy) ClaimError!void {
    // Widen before arithmetic so even extreme inputs preserve the boundary.
    const earliest = @as(i128, policy.now) - policy.clock_skew_seconds;
    const latest = @as(i128, policy.now) + policy.clock_skew_seconds;
    if (claims.exp) |exp| {
        if (earliest >= exp) return error.Expired;
    }
    if (claims.nbf) |nbf| {
        if (latest < nbf) return error.NotYetValid;
    }
    if (claims.iat) |iat| {
        if (latest < iat) return error.IssuedInFuture;
    }
}

fn check_identity(claims: Claims, policy: Policy) ClaimError!void {
    if (policy.issuer) |expected| {
        const issuer = claims.iss orelse return error.MissingClaim;
        if (!std.mem.eql(u8, issuer, expected)) return error.IssuerMismatch;
    }
    if (policy.audience) |expected| {
        const audience = claims.aud orelse return error.MissingClaim;
        if (!matches_audience(audience, expected)) return error.AudienceMismatch;
    }
    if (policy.subject) |expected| {
        const subject = claims.sub orelse return error.MissingClaim;
        if (!std.mem.eql(u8, subject, expected)) return error.SubjectMismatch;
    }
}

fn matches_audience(audience: Audience, expected: []const u8) bool {
    switch (audience) {
        .single => |item| return std.mem.eql(u8, item, expected),
        .multiple => |items| {
            for (items) |item| {
                if (std.mem.eql(u8, item, expected)) return true;
            }
            return false;
        },
    }
}

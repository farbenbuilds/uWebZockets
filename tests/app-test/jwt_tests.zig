const std = @import("std");
const jwt = @import("test_support").public_api.jwt;
const testing = std.testing;
const base64 = std.base64.url_safe_no_pad;
const vectors = @import("../support/jwt_vectors.zig");
const sign_hs256 = vectors.sign_hs256;

// RFC 7515 Appendix A.1 publishes this key as part of the test vector.
const vector_secret = "AyM1SysPpbyDfgZld3umj1qzKObwVMkoqQ-EstJQLr_T-1qS0gZH75" ++
    "aKtMN3Yj0iPS4hcgUuTwjAzZr1Z9CAow";
const vector_claims = "eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFt" ++
    "cGxlLmNvbS9pc19yb290Ijp0cnVlfQ";
const hs256_vector = "eyJ0eXAiOiJKV1QiLA0KICJhbGciOiJIUzI1NiJ9." ++ vector_claims ++
    ".dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
const rs256_vector = "eyJhbGciOiJSUzI1NiJ9." ++ vector_claims ++
    ".cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7" ++
    "AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4" ++
    "BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K" ++
    "0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqv" ++
    "hJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrB" ++
    "p0igcN_IoypGlUPQGe77Rw";
const es256_vector = "eyJhbGciOiJFUzI1NiJ9." ++ vector_claims ++
    ".DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSA" ++
    "pmWQxfKTUJqPP3-Kg6NU1Q";
const ed25519_vector = "eyJhbGciOiJFZERTQSJ9.RXhhbXBsZSBvZiBFZDI1NTE5IHNpZ25pbmc" ++
    ".hgyY0il_MGCjP0JzlnLWG1PPOt7-09PGcvMg3AIbQR6dWbhijcNR4ki4iylGjg5BhVsPt9g7sVvpAr_MuM0KAg";

test "JWT verifies the RFC 7515 HS256 vector and returns borrowed typed claims" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    const Model = struct { iss: []const u8, exp: i64, @"http://example.com/is_root": bool };
    var input = hs256_vector[0..hs256_vector.len].*;
    const claims = try jwt.verify(Model, &input, .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379, .expected_type = "JWT" },
    });
    @memset(&input, 0);
    try testing.expectEqualStrings("joe", claims.iss);
    try testing.expectEqual(@as(i64, 1_300_819_380), claims.exp);
    try testing.expect(claims.@"http://example.com/is_root");
}

test "JWT clears all verification scratch on early and late failures" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    const scratch = std.mem.asBytes(&storage);
    @memset(scratch, 0x5a);
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 1 },
    };
    const claims = try jwt.verify(jwt.Claims, hs256_vector, options);
    try testing.expectEqualStrings("joe", claims.iss.?);
    options.algorithms = &.{};
    try testing.expectError(error.InvalidConfiguration, jwt.verify(jwt.Claims, hs256_vector, options));
    try testing.expect(std.mem.allEqual(u8, scratch, 0));

    options.algorithms = &.{.hs256};
    var invalid = hs256_vector[0..hs256_vector.len].*;
    invalid[invalid.len - 2] = 'A';
    @memset(scratch, 0x5a);
    try testing.expectError(error.InvalidSignature, jwt.verify(jwt.Claims, &invalid, options));
    try testing.expect(std.mem.allEqual(u8, scratch, 0));

    options.policy.now = 1_300_819_380;
    try testing.expectError(error.Expired, jwt.verify(jwt.Claims, hs256_vector, options));
    try testing.expect(std.mem.allEqual(u8, scratch, 0));
}

test "JWT clears verification scratch when the JWKS service is unavailable" {
    var cache: jwt.jwks.Cache = .{ .config = .{
        .peer = "127.0.0.1",
        .authority = "localhost",
        .path = "/jwks",
        .ca_path = "ca.pem",
    } };
    var storage: jwt.Storage = undefined;
    @memset(std.mem.asBytes(&storage), 0x5a);
    try testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, rs256_vector, .{
        .algorithms = &.{.rs256},
        .storage = &storage,
        .policy = .{ .now = 1 },
    }));
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&storage), 0));
}

test "JWT verifies the RFC 7515 RS256 and ES256 vectors" {
    const modulus_text = "ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddx" ++
        "HmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMs" ++
        "D1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSH" ++
        "SXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdV" ++
        "MTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8" ++
        "NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ";
    var modulus: [256]u8 = undefined;
    try base64.Decoder.decode(&modulus, modulus_text);
    var sec1: [65]u8 = undefined;
    sec1[0] = 4;
    try base64.Decoder.decode(sec1[1..33], "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU");
    try base64.Decoder.decode(sec1[33..65], "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0");
    const keys = [_]jwt.Key{
        .{ .material = try jwt.rs256_key(&modulus, &.{ 1, 0, 1 }) },
        .{ .material = try jwt.es256_key(&sec1) },
    };
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{ .rs256, .es256 },
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379 },
    };
    for ([_][]const u8{ rs256_vector, es256_vector }) |token| {
        const claims = try jwt.verify(jwt.Claims, token, options);
        try testing.expectEqualStrings("joe", claims.iss.?);
        try testing.expectEqual(@as(?i64, 1_300_819_380), claims.exp);
    }
}

test "JWT requires an explicit allowlist for RS384, RS512 and ES384" {
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{ .rs256, .es256 },
        .keys = &.{},
        .storage = &storage,
        .policy = .{ .now = 100 },
    };
    for (vectors.tokens) |token| {
        try testing.expectError(error.AlgorithmNotAllowed, jwt.verify(jwt.Claims, token, options));
    }
}

test "JWT verifies independent RS384, RS512 and ES384 vectors only with matching keys" {
    var rs384_n: [256]u8 = undefined;
    var rs512_n: [256]u8 = undefined;
    const e = [_]u8{ 1, 0, 1 };
    try base64.Decoder.decode(&rs384_n, vectors.rs384_n);
    try base64.Decoder.decode(&rs512_n, vectors.rs512_n);
    var sec1: [97]u8 = undefined;
    sec1[0] = 4;
    try base64.Decoder.decode(sec1[1..49], vectors.es384_x);
    try base64.Decoder.decode(sec1[49..], vectors.es384_y);
    const keys = [_]jwt.Key{
        .{ .kid = "RS384", .material = try jwt.rs384_key(&rs384_n, &e) },
        .{ .kid = "RS512", .material = try jwt.rs512_key(&rs512_n, &e) },
        .{ .kid = "ES384", .material = try jwt.es384_key(&sec1) },
    };
    var storage: jwt.Storage = undefined;
    defer storage.clear();
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{ .rs384, .rs512, .es384 },
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 100 },
    };
    for (vectors.tokens) |token| {
        const claims = try jwt.verify(jwt.Claims, token, options);
        try testing.expectEqualStrings("fixture", claims.sub.?);
        try testing.expectEqual(200, claims.exp.?);
        var altered: [jwt.max_token_bytes]u8 = undefined;
        @memcpy(altered[0..token.len], token);
        const index = token.len - 4;
        altered[index] = if (token[index] == 'A') 'B' else 'A';
        try testing.expectError(error.InvalidSignature, jwt.verify(jwt.Claims, altered[0..token.len], options));
    }

    const different_hash = [_]jwt.Key{.{ .kid = "RS384", .material = try jwt.rs512_key(&rs384_n, &e) }};
    options.keys = &different_hash;
    try testing.expectError(error.KeyNotFound, jwt.verify(jwt.Claims, vectors.rs384_token, options));
    try testing.expectError(error.InvalidKey, jwt.es384_key(sec1[0..65]));
    try testing.expectError(error.InvalidKey, jwt.es256_key(&sec1));
    try testing.expectError(error.InvalidKey, jwt.rs384_key(rs384_n[1..], &e));
    try testing.expectError(error.InvalidKey, jwt.rs512_key(&rs512_n, &.{}));
}

test "JWT Ed25519 authenticates the RFC 8037 JWS before rejecting its text payload" {
    var public_key: [32]u8 = undefined;
    try base64.Decoder.decode(&public_key, "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo");
    const keys = [_]jwt.Key{.{ .material = try jwt.ed25519_key(public_key) }};
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{.eddsa},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0, .required = .{ .exp = false } },
    };
    try testing.expectError(error.MalformedClaims, jwt.verify(jwt.Claims, ed25519_vector, options));
    var wrong = ed25519_vector[0..ed25519_vector.len].*;
    wrong[wrong.len - 2] = 'B';
    try testing.expectError(error.InvalidSignature, jwt.verify(jwt.Claims, &wrong, options));
}

test "JWT Ed25519 authenticates a signed JSON claims set" {
    const Ed25519 = std.crypto.sign.Ed25519;
    var pair = Ed25519.KeyPair.generate(testing.io);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&pair));
    const keys = [_]jwt.Key{.{ .material = try jwt.ed25519_key(pair.public_key.toBytes()) }};
    const signing_input = "eyJhbGciOiJFZERTQSJ9.eyJleHAiOjEwfQ";
    const signature = try pair.sign(signing_input, null);
    var token: [signing_input.len + 1 + base64.Encoder.calcSize(Ed25519.Signature.encoded_length)]u8 = undefined;
    @memcpy(token[0..signing_input.len], signing_input);
    token[signing_input.len] = '.';
    _ = base64.Encoder.encode(token[signing_input.len + 1 ..], &signature.toBytes());
    var storage: jwt.Storage = undefined;
    const claims = try jwt.verify(jwt.Claims, &token, .{
        .algorithms = &.{.eddsa},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0 },
    });
    try testing.expectEqual(@as(?i64, 10), claims.exp);
}

test "JWT enforces issuer, audience, subject, clock skew and required claims" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .kid = "primary", .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    var buffer: [1024]u8 = undefined;
    const token = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\",\"kid\":\"primary\"}", "{\"exp\":110,\"nbf\":90,\"iat\":95,\"iss\":\"issuer\",\"aud\":[\"a\",\"b\"],\"sub\":\"user\",\"jti\":\"id\"}");
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{
            .now = 93,
            .clock_skew_seconds = 2,
            .issuer = "issuer",
            .audience = "b",
            .subject = "user",
            .required = .{ .nbf = true, .iat = true, .jti = true },
        },
    };
    const claims = try jwt.verify(jwt.Claims, token, options);
    try testing.expectEqualStrings("id", claims.jti.?);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), claims.aud.?.multiple);
    options.policy.now = 112;
    try testing.expectError(error.Expired, jwt.verify(jwt.Claims, token, options));
    options.policy.now = 111;
    _ = try jwt.verify(jwt.Claims, token, options);
    options.policy.now = 87;
    try testing.expectError(error.NotYetValid, jwt.verify(jwt.Claims, token, options));
    options.policy.now = 92;
    try testing.expectError(error.IssuedInFuture, jwt.verify(jwt.Claims, token, options));
    options.policy.now = 99;
    options.policy.issuer = "another";
    try testing.expectError(error.IssuerMismatch, jwt.verify(jwt.Claims, token, options));
    options.policy.issuer = "issuer";
    options.policy.audience = "another";
    try testing.expectError(error.AudienceMismatch, jwt.verify(jwt.Claims, token, options));
    options.policy.audience = "b";
    options.policy.subject = "another";
    try testing.expectError(error.SubjectMismatch, jwt.verify(jwt.Claims, token, options));
    options.policy.subject = "user";
    const without_jti = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\",\"kid\":\"primary\"}", "{\"exp\":110,\"nbf\":90,\"iat\":95,\"iss\":\"issuer\",\"aud\":\"b\",\"sub\":\"user\"}");
    try testing.expectError(error.MissingClaim, jwt.verify(jwt.Claims, without_jti, options));
    options.policy.required.jti = false;
    try testing.expectEqualStrings("b", (try jwt.verify(jwt.Claims, without_jti, options)).aud.?.single);
}

test "JWT keeps registered claims and audience entries after decode storage is released" {
    const secret: [32]u8 = @splat(0x42);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    var buffer: [512]u8 = undefined;
    const payload =
        \\{"iss":"a\u0062","aud":["one","tw\u006f","one"],"sub":"x","jti":"y","iat":1,"nbf":2,"exp":3}
    ;
    const token = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\"}", payload);
    const claims = try jwt.verify(jwt.Claims, token, .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 2, .audience = "two" },
    });
    var audiences: [3][]const u8 = @splat("untouched");
    var bytes: [13]u8 = @splat(0xa5);
    try testing.expectError(error.CapacityExceeded, claims.keep(audiences[0..2], &bytes));
    try testing.expectError(error.CapacityExceeded, claims.keep(&audiences, bytes[0..12]));
    try testing.expect(std.mem.allEqual(u8, &bytes, 0xa5));
    for (audiences) |entry| try testing.expectEqualStrings("untouched", entry);
    const kept = try claims.keep(&audiences, &bytes);
    storage.clear();
    @memset(&buffer, 0);
    try testing.expectEqualDeep(jwt.Claims{
        .iss = "ab",
        .aud = .{ .multiple = &.{ "one", "two", "one" } },
        .sub = "x",
        .jti = "y",
        .iat = 1,
        .nbf = 2,
        .exp = 3,
    }, kept);
}

test "JWT keep preserves single audiences, empty strings and absent claims without extra storage" {
    var input = "abc".*;
    const claims: jwt.Claims = .{ .aud = .{ .single = &input }, .sub = "", .exp = 12 };
    var bytes: [3]u8 = undefined;
    const kept = try claims.keep(&.{}, &bytes);
    @memset(&input, 0);
    try testing.expectEqualDeep(jwt.Claims{ .aud = .{ .single = "abc" }, .sub = "", .exp = 12 }, kept);
    const only_exp: jwt.Claims = .{ .exp = 100 };
    try testing.expectEqualDeep(only_exp, try only_exp.keep(&.{}, &.{}));
}

test "JWT rejects unsupported or misconfigured algorithms and ambiguous keys" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var key = jwt.Key{ .material = try jwt.hs256_key(&secret) };
    defer key.material.clear();
    var storage: jwt.Storage = undefined;
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.rs256},
        .keys = (&key)[0..1],
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379 },
    };
    try testing.expectError(error.AlgorithmNotAllowed, jwt.verify(jwt.Claims, hs256_vector, options));
    try testing.expectError(error.KeyNotFound, jwt.verify(jwt.Claims, rs256_vector, options));
    options.algorithms = &.{};
    try testing.expectError(error.InvalidConfiguration, jwt.verify(jwt.Claims, hs256_vector, options));
    options.algorithms = &.{.hs256};
    var ambiguous = [_]jwt.Key{ key, key };
    defer for (&ambiguous) |*copy| copy.material.clear();
    options.keys = &ambiguous;
    try testing.expectError(error.AmbiguousKey, jwt.verify(jwt.Claims, hs256_vector, options));
    options.keys = (&key)[0..1];
    var buffer: [1024]u8 = undefined;
    const none = sign_hs256(&buffer, &secret, "{\"alg\":\"none\"}", "{}");
    try testing.expectError(error.UnsupportedAlgorithm, jwt.verify(jwt.Claims, none, options));
    try testing.expectError(error.InvalidKey, jwt.hs256_key("short"));
    key.material.clear();
    try testing.expectEqualSlices(u8, &@as([@sizeOf(jwt.KeyMaterial)]u8, @splat(0)), std.mem.asBytes(&key.material));
}

test "JWT rejects noncanonical compact encoding and duplicate JSON names" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0 },
    };
    try testing.expectError(error.MalformedToken, jwt.verify(jwt.Claims, hs256_vector ++ "=", options));
    try testing.expectError(error.MalformedToken, jwt.verify(jwt.Claims, hs256_vector[0 .. hs256_vector.len - 1] ++ "l", options));
    try testing.expectError(error.MalformedToken, jwt.verify(jwt.Claims, "a.b.c.d", options));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, &@as([jwt.max_token_bytes + 1]u8, @splat('a')), options));
    var buffer: [1024]u8 = undefined;
    const repeated_header = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\",\"alg\":\"HS256\"}", "{\"exp\":10}");
    try testing.expectError(error.DuplicateField, jwt.verify(jwt.Claims, repeated_header, options));
    const repeated_claim = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\"}", "{\"exp\":10,\"e\\u0078p\":10}");
    try testing.expectError(error.DuplicateField, jwt.verify(jwt.Claims, repeated_claim, options));
    const repeated_nested = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\"}", "{\"exp\":10,\"custom\":{\"n\":1,\"n\":2}}");
    try testing.expectError(error.DuplicateField, jwt.verify(jwt.Claims, repeated_nested, options));
}

test "JWT rejects each compact section and JSON work above its bounds" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    var buffer: [jwt.max_token_bytes]u8 = undefined;
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0 },
    };
    const header = "{\"alg\":\"HS256\"}";
    const payload = "{\"exp\":10}";
    const large_header = @as([jwt.max_header_bytes + 1 - header.len]u8, @splat(' ')) ++ header;
    const large_payload = @as([jwt.max_payload_bytes + 1 - payload.len]u8, @splat(' ')) ++ payload;
    const long_claim = "{\"exp\":10,\"text\":\"" ++ @as([1025]u8, @splat('a')) ++ "\"}";
    const nested_claim = "{\"exp\":10,\"nested\":" ++ @as([12]u8, @splat('[')) ++ "0" ++ @as([12]u8, @splat(']')) ++ "}";
    const many_values = "{\"exp\":10,\"array\":[" ++ repeat("0,", 192) ++ "0]}";
    const many_audiences = "{\"exp\":10,\"aud\":[" ++ repeat("\"a\",", 16) ++ "\"b\"]}";
    const large_signature = "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjEwfQ." ++ @as([684]u8, @splat('A'));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, large_signature, options));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, sign_hs256(&buffer, &secret, large_header, payload), options));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, sign_hs256(&buffer, &secret, header, large_payload), options));
    for ([_][]const u8{ long_claim, nested_claim, many_values, many_audiences }) |malformed| {
        const token = sign_hs256(&buffer, &secret, header, malformed);
        try testing.expectError(error.CapacityExceeded, jwt.verify(jwt.Claims, token, options));
    }
    var excess_keys: [jwt.max_keys + 1]jwt.Key = undefined;
    options.keys = &excess_keys;
    try testing.expectError(error.InvalidConfiguration, jwt.verify(jwt.Claims, hs256_vector, options));
}

fn repeat(comptime part: []const u8, comptime count: usize) [part.len * count]u8 {
    var output: [part.len * count]u8 = undefined;
    for (0..count) |index| @memcpy(output[index * part.len ..][0..part.len], part);
    return output;
}

//! Compact JWS fixtures signed and verified independently with Python cryptography 46.0.5.
//! Each algorithm has its own public key. The test suite needs no private key or generator.

const std = @import("std");

/// Signs test-specific headers and claims into a sufficiently large fixture buffer.
pub fn sign_hs256(out: []u8, secret: []const u8, header: []const u8, payload: []const u8) []const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    const header_end = encoder.encode(out, header).len;
    out[header_end] = '.';
    const payload_end = header_end + 1 + encoder.encode(out[header_end + 1 ..], payload).len;
    var tag: [hmac.mac_length]u8 = undefined;
    hmac.create(&tag, out[0..payload_end], secret);
    out[payload_end] = '.';
    return out[0 .. payload_end + 1 + encoder.encode(out[payload_end + 1 ..], &tag).len];
}

pub const rs384_n = "t3ryOy6Nodoe9tr6CZb-wZj7LOYxcJMFvh-SxhzmadqXv1N35sjiRsxmcbbFJhaSxxH5MqsHXgXa" ++
    "JOppCBQ_vcZRenag2Xrus5U-NksVirNb3FTBeUWx1gbVHNwj7l7htq3r3h6bRJkIRv8uYKKEfnWQ" ++
    "aqjsfY7C0XxePbzDHsERtA-7qaUDnZdPR9bqdaSY2sBnJwWVsVKXT2MXelTNmyWIGkPa9ROwYbrA" ++
    "-Zxt_OVdpYabWCOTrzKDKmV8azeiAjK-lSv8-RvP_B53UObVSatEvGNNYUqSyrnM_uS5fpK4dhHe" ++
    "t946tiaWrT6YYLfUJMgsMenDC12Wnnoy1UDHyQ";

pub const rs384_token = "eyJhbGciOiJSUzM4NCIsImtpZCI6IlJTMzg0In0.eyJzdWIiOiJmaXh0dXJlIiwiZXhwIjoyMDB9" ++
    ".Bk1YFt7Y8w-Mlp1YuePhPlBcI1kOg0HvRV-hXKXpp7pGE9-mpf_fA_gAY78b-t9Fo9T2OQ9kYD3" ++
    "YEkoGgkpRpe5QYX9KautvrtXKoDu-7tRTnKZyj_kYBi7APUOyCrd5lWtlIgzE1TaCIvRCTWPC1br" ++
    "IBkmdvL2EEU9mBW5mkFdCR-J7Lk0wwPftc5vy0URbs7bGHBRlFekoFZcNX2989SLL0K-Pse_nhOo" ++
    "bfi7e1wobATz-rpI8uIOyz6Um9J1SdJyB9hbwP6Y3j94f3ImYuJLwkj_iumlT4O-rmvmyVa-mDAz" ++
    "9HGep3P0UqiUZaXZ3IOzhjrt_HNV1yigoF4slTg";

pub const rs512_n = "hI3yI-t3FrhD2gx6o50WQqMAzzsN-sVR9q94-j49-3bkqMNRtHB6AcV4EKPDr1BYkFjvdPeA0kSL" ++
    "-SKOkMiJXa00O9WVLhVcjYHAp9BNWPomGnKMHFvGMxbUsHTFFCXbgwM_zjXiSM6ccCJcClgR6QHo" ++
    "yy-j29QEoMUlJ1W_sDSVPI_f9lHGbWYRbiUsmp-k2zU8ZIkzbDlh-HMIT-LmxzvD50q4G1xkCr64" ++
    "rDgsfSIrHlhLKbXf0nhLRR356TN48h1ycyH28WHvs-POXkY30ADxNBCdR9rq9ZPhVr2Y3nPkA-Ko" ++
    "nGtb4S_Tmud420cqGrV4FrxxibRZKHftlXVa5Q";

pub const rs512_token = "eyJhbGciOiJSUzUxMiIsImtpZCI6IlJTNTEyIn0.eyJzdWIiOiJmaXh0dXJlIiwiZXhwIjoyMDB9" ++
    ".IgcMSTnIq_SvHU-5tkZ426AWBA6BTyxYaEeyA29245WRFgpnjcK0qDelSWm6hSQfykYWNldFIZo" ++
    "EsLfGU0P93J5RKdquTjFx9pDZAM-Zlg_KyzO2UjANZtBf9kZqImru5B0PQX5lrBQV82ICrPX-B1z" ++
    "tGFzvy9NDZ1p6gGTIH8lcijp-1uOVLRSUXoNOhv_K_GanmaqwF7lLi0Ei1sNNk7gsjMkwXNIKr66" ++
    "k4acVLq-jTgRLNZx7SgztBaHTQTl88-vYgIP8ld4BsLufvDPYKa7-Vu7cTEJLKRKSebpgR9igMz0" ++
    "RihZ3m-QRQ3YO5SQMBuSM8yQ31iLL56e9DKZQPA";

pub const es384_x = "G3YAMhqNZ2pJY6AMwXnXLgEcv4IYgLO46bhpzgEhAFRojMV8e65lQ0CMqYkSsqUB";

pub const es384_y = "utzewex88GPHTijY3064whprqjhXiH2-S1DxfdZYg7-b17UQ3Kvr6SWHYawMW8PA";

pub const es384_token = "eyJhbGciOiJFUzM4NCIsImtpZCI6IkVTMzg0In0.eyJzdWIiOiJmaXh0dXJlIiwiZXhwIjoyMDB9" ++
    ".sGkKZxmJ6K4RXcHbPpp2ZT-K6XskKgGRZwn2--tdw7fMebW35ca9sUYtz2dX7mJcn2IaoyDehme" ++
    "J2HjYT4Ppy_1LHlNu6rNJ9fsWcRUZTuxLEkEHE2hie_yrqjNguIBh";

pub const tokens = [_][]const u8{ rs384_token, rs512_token, es384_token };

pub const jwks_members = "{\"kty\":\"RSA\",\"alg\":\"RS384\",\"kid\":\"RS384\",\"e\":\"AQAB\",\"n\":\"" ++
    rs384_n ++ "\"}" ++
    ",{\"kty\":\"RSA\",\"alg\":\"RS512\",\"kid\":\"RS512\",\"e\":\"AQAB\",\"n\":\"" ++
    rs512_n ++ "\"}" ++
    ",{\"kty\":\"EC\",\"alg\":\"ES384\",\"kid\":\"ES384\",\"crv\":\"P-384\",\"x\":\"" ++
    es384_x ++ "\",\"y\":\"" ++ es384_y ++ "\"}";

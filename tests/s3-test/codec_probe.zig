//! Standalone object, never installed in the library or exported through its ABI.
//! Opaque inputs keep every operation reachable during the allocation check.
const support = @import("codecs");
const s3 = support.s3;

export fn probe_s3_prepare(
    storage: *s3.signing.Storage,
    config: *const s3.Config,
    input: *const s3.Request,
    unix_seconds: u64,
    wire: *support.client.Request,
) bool {
    s3.validate_config(config.*) catch return false;
    wire.* = support.s3_request.prepare(storage, config.*, input.*, unix_seconds) catch return false;
    return true;
}

export fn probe_s3_response(
    storage: *support.s3_response.Storage,
    config: *const s3.Config,
    input: *const s3.Request,
    view: *const support.client.ResponseView,
    result: *s3.Result,
) void {
    result.* = support.s3_response.parse(storage, config.*, input.*, view.*);
}

export fn probe_s3_presign(
    output: [*]u8,
    length: usize,
    config: *const s3.Config,
    input: *const s3.Presign,
) usize {
    const url = s3.presign(output[0..length], config.*, input.*) catch return 0;
    return url.len;
}

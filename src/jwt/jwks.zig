//! Worker-local verification keys from one configured HTTPS issuer.
const std = @import("std");
const xev = @import("xev");
const service = @import("../modules/service.zig");
const loop_module = @import("../core/loop.zig");
const timer_module = @import("../core/timer.zig");
const wheel = @import("../core/timer_wheel.zig");
const client = @import("../client/connection.zig");
const client_types = @import("../client/types.zig");
const request_writer = @import("../client/request.zig");
const tls = @import("../crypto/tls_client.zig");
const jwt = @import("jwt.zig");
const metrics_enabled = @import("module_options").metrics;
const counters = @import("../observability/metrics.zig");

/// Maximum number of prepared public verification keys per snapshot.
pub const max_keys = 16;
/// Maximum decoded HTTPS response body.
pub const max_body_bytes = 16 * 1024;
const max_kid_bytes = jwt.max_key_id_bytes;

/// Trusted deployment configuration borrowed until the owning worker stops.
pub const Config = struct {
    /// Approved numeric TCP peer. No token metadata or DNS resolution is used.
    peer: []const u8,
    authority: []const u8,
    path: []const u8,
    ca_path: [:0]const u8,
    port: u16 = 443,
    capacity: usize = max_keys,
    ttl_ms: u32 = 300_000,
    refresh_interval_ms: u32 = 5_000,
    timeout_ms: u32 = 5_000,
};

/// Rejects invalid or unbounded endpoint configuration before network work.
pub fn validate_config(config: Config) error{InvalidConfiguration}!void {
    if (config.port == 0 or config.capacity == 0 or config.capacity > max_keys or
        config.ca_path.len == 0 or config.ca_path.len > tls.max_ca_path_bytes or
        std.mem.indexOfScalar(u8, config.ca_path, 0) != null or
        config.refresh_interval_ms == 0 or config.timeout_ms == 0 or
        config.ttl_ms / 2 < config.refresh_interval_ms) return error.InvalidConfiguration;
    if (!request_writer.valid_authority(config.authority)) return error.InvalidConfiguration;
    if (config.path.len > 2048 or !request_writer.valid_path(config.path) or
        std.mem.startsWith(u8, config.path, "//") or
        std.mem.indexOfScalar(u8, config.path, '\\') != null) return error.InvalidConfiguration;
    _ = std.Io.net.IpAddress.parse(config.peer, config.port) catch return error.InvalidConfiguration;
}

/// Explicit JWT admission policy for remote public keys.
pub const VerifyOptions = struct {
    algorithms: []const jwt.Algorithm,
    storage: *jwt.Storage,
    policy: jwt.Policy,
};

const Snapshot = struct {
    keys: [max_keys]jwt.Key = undefined,
    kids: [max_keys][max_kid_bytes]u8 = undefined,
    count: usize = 0,
};

/// Owns a single fetch, a timer, and two fixed snapshots on one worker.
/// Place at a stable address before registration and retain through drain.
pub const Cache = struct {
    config: Config,
    /// Counts refresh attempts, independently of the HTTP transport result.
    metrics: if (metrics_enabled) ?*counters.Registry else void = if (metrics_enabled) null else {},
    connection: client.ClientConnection = .{},
    tls_context: ?tls.ClientContext = null,
    loop: *loop_module.Loop = undefined,
    io: std.Io = undefined,
    scheduler: ?*timer_module.Scheduler = null,
    timer: wheel.TimerNode = .{},
    snapshots: [2]Snapshot = @splat(.{}),
    active: u1 = 0,
    expires_at: u64 = 0,
    refresh_at: u64 = 0,
    fetch_after: u64 = 0,
    refresh_requested: bool = true,
    stopping: bool = false,

    /// Registers worker startup, background fetching, and shutdown ownership.
    pub fn hooks(self: *Cache) service.ServiceHooks {
        return .{ .name = "jwks", .context = self, .start = on_start, .stop = on_stop, .deinit = on_deinit };
    }

    /// Consults only a fresh snapshot. A miss records demand for the timer.
    /// Returned claims borrow only the caller's decode storage.
    pub fn verify(self: *Cache, comptime T: type, token: []const u8, options: VerifyOptions) jwt.VerifyError!T {
        const fresh = if (self.scheduler) |scheduler|
            !self.stopping and scheduler.current_time_ms() < self.expires_at
        else
            false;
        if (!fresh) {
            options.storage.clear();
            self.refresh_requested = true;
            return error.KeyNotFound;
        }
        const snapshot = &self.snapshots[self.active];
        return jwt.verify(T, token, .{
            .algorithms = options.algorithms,
            .keys = snapshot.keys[0..snapshot.count],
            .storage = options.storage,
            .policy = options.policy,
        }) catch |err| {
            if (err == error.KeyNotFound) self.refresh_requested = true;
            return err;
        };
    }

    fn on_start(context: *anyopaque, worker: *const service.WorkerContext) service.ServiceError!void {
        const self: *Cache = @ptrCast(@alignCast(context));
        try validate_config(self.config);
        const scheduler: *timer_module.Scheduler = @ptrCast(@alignCast(worker.scheduler orelse return error.InvalidConfiguration));
        var tls_context = tls.ClientContext.init(.{ .ca_path = self.config.ca_path }) catch return error.TlsFailed;
        errdefer tls_context.deinit();
        self.connection.timer = xev.Timer.init() catch return error.Unexpected;
        self.tls_context = tls_context;
        self.loop = @ptrCast(@alignCast(worker.loop));
        self.io = worker.io;
        self.scheduler = scheduler;
        scheduler.schedule_after(&self.timer, 1, on_timer, self);
    }

    fn on_stop(context: *anyopaque, _: *const service.WorkerContext) void {
        const self: *Cache = @ptrCast(@alignCast(context));
        self.stopping = true;
        if (self.scheduler) |scheduler| _ = scheduler.cancel(&self.timer);
        self.connection.cancel();
    }

    fn on_deinit(context: *anyopaque) void {
        const self: *Cache = @ptrCast(@alignCast(context));
        std.debug.assert(!self.connection.is_active());
        if (self.tls_context) |*tls_context| {
            self.connection.timer.deinit();
            tls_context.deinit();
        }
        self.scheduler = null;
        self.tls_context = null;
    }

    fn on_timer(context: *anyopaque) void {
        const self: *Cache = @ptrCast(@alignCast(context));
        if (self.stopping) return;
        const scheduler = self.scheduler.?;
        const now = scheduler.current_time_ms();
        scheduler.schedule(&self.timer, now +| self.config.refresh_interval_ms, on_timer, self);
        if (now < self.fetch_after or self.connection.is_active()) return;
        if (!self.refresh_requested and now < self.refresh_at) return;
        self.fetch_after = now +| self.config.refresh_interval_ms;
        const config = self.config;
        if (metrics_enabled) {
            if (self.metrics) |registry| counters.add(registry, .jwks_calls, 1);
        }
        self.connection.start(.{
            .loop = self.loop.get_xev_loop(),
            .io = self.io,
            .request = .{
                .host = config.peer,
                .authority = config.authority,
                .path = config.path,
                .metrics = self.metrics,
            },
            .options = .{
                .port = config.port,
                .tls = .{ .ca_path = config.ca_path },
                .connect_timeout_ms = config.timeout_ms,
                .read_timeout_ms = config.timeout_ms,
                .response_body_capacity = max_body_bytes,
            },
            .ssl_ctx = self.tls_context.?.ctx,
            .context = self,
            .callback = on_fetch,
            .release_callback = on_released,
            .release_context = self,
            .slot_index = 0,
        }) catch {
            // Keep refresh pending for the next rate-limited attempt.
            count_refresh_error(self);
            return;
        };
        self.refresh_requested = false;
    }

    fn on_fetch(context: *anyopaque, outcome: client_types.FetchOutcome) void {
        const self: *Cache = @ptrCast(@alignCast(context));
        if (self.stopping) return;
        self.refresh_requested = true;
        defer if (self.refresh_requested) count_refresh_error(self);
        const response = switch (outcome) {
            .response => |response| response,
            .failure => return,
        };
        if (response.status != 200) return;
        const candidate = self.active ^ 1;
        parse_snapshot(&self.snapshots[candidate], response.body, self.config.capacity) catch return;
        const now = self.scheduler.?.current_time_ms();
        self.active = candidate;
        self.expires_at = now +| self.config.ttl_ms;
        self.refresh_at = now +| (self.config.ttl_ms / 2);
        self.refresh_requested = false;
    }

    fn on_released(_: *anyopaque, _: *client.ClientConnection) void {
        // The cache owns this slot for its entire worker lifetime.
    }
};

fn count_refresh_error(cache: *Cache) void {
    if (!metrics_enabled) return;
    if (cache.metrics) |registry| counters.add(registry, .jwks_errors, 1);
}

const Jwk = struct {
    kty: []const u8,
    kid: ?[]const u8 = null,
    alg: ?[]const u8 = null,
    use: ?[]const u8 = null,
    key_ops: ?[]const []const u8 = null,
    crv: ?[]const u8 = null,
    n: ?[]const u8 = null,
    e: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
};
const JwkSet = struct { keys: []const Jwk };

fn parse_snapshot(snapshot: *Snapshot, body: []const u8, capacity: usize) !void {
    var scratch: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const set = try std.json.parseFromSliceLeaky(JwkSet, fixed.allocator(), body, .{
        .ignore_unknown_fields = true,
        .max_value_len = 1024,
    });
    if (set.keys.len > capacity) return error.KeyCapacityExceeded;
    snapshot.count = 0;
    for (set.keys) |key| {
        if (key.use) |use| if (!std.mem.eql(u8, use, "sig")) continue;
        if (key.key_ops) |ops| if (!allows_verify(ops)) continue;
        const material = (try prepare(key)) orelse continue;
        const kid = key.kid orelse return error.InvalidKey;
        if (!jwt.valid_key_id(kid)) return error.InvalidKey;
        for (snapshot.keys[0..snapshot.count]) |existing| {
            if (std.mem.eql(u8, kid, existing.kid.?)) return error.DuplicateKey;
        }
        const owned_kid = snapshot.kids[snapshot.count][0..kid.len];
        @memcpy(owned_kid, kid);
        snapshot.keys[snapshot.count] = .{ .kid = owned_kid, .material = material };
        snapshot.count += 1;
    }
    if (snapshot.count == 0) return error.NoKeys;
}

fn allows_verify(ops: []const []const u8) bool {
    for (ops) |op| {
        if (std.mem.eql(u8, op, "verify")) return true;
    }
    return false;
}

/// Binds one issuer-selected hash to the decoded RSA public parameters.
const PrepareRsa = *const fn ([]const u8, []const u8) error{InvalidKey}!jwt.KeyMaterial;

fn prepare(key: Jwk) !?jwt.KeyMaterial {
    if (std.mem.eql(u8, key.kty, "RSA")) {
        // An untagged RSA key retains its original RS256-only policy.
        const alg = if (key.alg) |name| jwt.parse_algorithm(name) orelse return null else jwt.Algorithm.rs256;
        const bind: PrepareRsa = switch (alg) {
            .rs256 => jwt.rs256_key,
            .rs384 => jwt.rs384_key,
            .rs512 => jwt.rs512_key,
            else => return null,
        };
        var n: [512]u8 = undefined;
        var e: [8]u8 = undefined;
        return try bind(try decode(key.n, &n), try decode(key.e, &e));
    }
    if (std.mem.eql(u8, key.kty, "EC")) {
        if (matches(key.alg, "ES256") and matches_required(key.crv, "P-256"))
            return try jwt.es256_key(&try ec_point(32, key));
        if (matches(key.alg, "ES384") and matches_required(key.crv, "P-384"))
            return try jwt.es384_key(&try ec_point(48, key));
        return null;
    }
    if (std.mem.eql(u8, key.kty, "OKP") and matches(key.alg, "EdDSA") and matches_required(key.crv, "Ed25519")) {
        var bytes: [32]u8 = undefined;
        if ((try decode(key.x, &bytes)).len != bytes.len) return error.InvalidKey;
        return try jwt.ed25519_key(bytes);
    }
    return null;
}

fn ec_point(comptime width: usize, key: Jwk) ![1 + 2 * width]u8 {
    var sec1: [1 + 2 * width]u8 = undefined;
    sec1[0] = 4;
    if ((try decode(key.x, sec1[1..][0..width])).len != width or
        (try decode(key.y, sec1[1 + width ..])).len != width) return error.InvalidKey;
    return sec1;
}

fn matches(field: ?[]const u8, expected: []const u8) bool {
    return field == null or matches_required(field, expected);
}

fn matches_required(field: ?[]const u8, expected: []const u8) bool {
    return std.mem.eql(u8, field orelse return false, expected);
}

fn decode(field: ?[]const u8, out: []u8) ![]const u8 {
    const text = field orelse return error.InvalidKey;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return error.InvalidKey;
    if (size == 0 or size > out.len) return error.InvalidKey;
    decoder.decode(out[0..size], text) catch return error.InvalidKey;
    return out[0..size];
}

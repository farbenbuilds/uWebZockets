//! Cache display preferences by authenticated identity. Always reopen the cookie.
const std = @import("std");
const uz = @import("uWebZockets");
const sessions = uz.sessions;

const Preferences = struct { compact: bool, page_size: u16 };
const Store = uz.memory_cache.cache(Preferences, .{ .capacity = 64 });

fn preferences(handle: sessions.Handle, store: *Store, now_ms: u64) !Preferences {
    var storage: sessions.OpenStorage = .{};
    defer storage.clear();
    const session = try handle.open(&storage);
    const key = uz.memory_cache.Key{ .bytes = &session.identity.id };
    if (try store.get(key, now_ms)) |hit| return hit;

    // A real application loads these preferences from the account store.
    const result = Preferences{ .compact = true, .page_size = 25 };
    try store.put(key, result, .default, now_ms);
    return result;
}

/// This single-worker example creates a fresh key on every run. Persistent keys
/// require a durable nonce source shared by all issuers of the key.
const Demo = struct {
    unix_seconds: i64 = 1_800_000_000,
    reserved: bool = false,

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const demo: *Demo = @ptrCast(@alignCast(context));
        if (demo.reserved) return error.NonceUnavailable;
        demo.reserved = true;
        return 1;
    }

    fn now(context: *anyopaque) i64 {
        const demo: *const Demo = @ptrCast(@alignCast(context));
        return demo.unix_seconds;
    }
};

pub fn main(init: std.process.Init) !void {
    var key = sessions.Key{ .material = undefined, .id = 1 };
    defer std.crypto.secureZero(u8, &key.material);
    try init.io.randomSecure(&key.material);
    var demo: Demo = .{};
    var worker: sessions.Worker = .{};
    try worker.start(.{
        .active_key = &key,
        .nonce_source = .{ .context = &demo, .reserve = Demo.reserve },
        .clock = .{ .context = &demo, .now = Demo.now },
        .audience = "cache-sessions-example",
        .idle_timeout = 1,
    }, 0);
    defer worker.deinit();
    var request = uz.Request{ .session_worker = &worker };
    const handle = request.session() orelse return error.MissingSessionWorker;
    var cookie: sessions.CookieBuffer = undefined;
    defer std.crypto.secureZero(u8, &cookie);
    const issued = try handle.login("account-7", &cookie);
    const end = std.mem.indexOfScalar(u8, issued.set_cookie, ';') orelse return error.MissingCookie;
    try request.add_header("Cookie", issued.set_cookie[0..end]);

    var store: Store = undefined;
    try store.init(.{ .default_ttl_ms = 60_000 });
    defer store.deinit();
    _ = try preferences(handle, &store, 0);
    const cached = try preferences(handle, &store, 250);
    if (cached.page_size != 25 or store.stats(250).hits != 1) return error.MissingPreferences;

    // The cache entry is still live when the cookie expires.
    demo.unix_seconds += 2;
    if (preferences(handle, &store, 2_000)) |_| {
        return error.AcceptedExpiredSession;
    } else |err| {
        if (err != error.Expired) return err;
    }
    const stats = store.stats(2_000);
    if (stats.entries != 1 or stats.hits != 1) return error.UnexpectedLookup;
    std.log.info("Reused display preferences and rejected an expired session", .{});
}

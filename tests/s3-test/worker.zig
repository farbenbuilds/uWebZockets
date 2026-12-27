const std = @import("std");
const support = @import("test_support");
const uz = support.public_api;
const s3 = uz.s3;

/// A worker with the same loop, timer and module registry as an App.
pub const Worker = struct {
    loop: support.loop.Loop = undefined,
    scheduler: support.timer.Scheduler = undefined,
    modules: uz.modules.Registry = .{},
    settings: uz.ServerConfig = .{},
    context: uz.modules.WorkerContext = undefined,
    service: s3.S3 = undefined,
};

pub fn start(worker: *Worker, config: s3.Config) !void {
    worker.loop = try support.loop.init();
    errdefer support.loop.deinit(&worker.loop);
    worker.scheduler = try support.timer.Scheduler.init(std.testing.io);
    errdefer worker.scheduler.deinit();
    worker.scheduler.start(&worker.loop);
    worker.context = .{
        .io = std.testing.io,
        .worker_index = 0,
        .config = &worker.settings,
        .loop = &worker.loop,
        .scheduler = &worker.scheduler,
    };
    worker.service = .{ .config = config };
    try worker.modules.provide(s3.hooks(&worker.service));
    errdefer worker.modules.deinit();
    try worker.modules.start(&worker.context);
}

pub fn stop(worker: *Worker) void {
    worker.modules.stop(&worker.context);
    worker.scheduler.stop(&worker.loop);
    worker.loop.xev_loop.run(.until_done) catch @panic("S3 worker did not drain");
    worker.modules.deinit();
    worker.scheduler.deinit();
    support.loop.deinit(&worker.loop);
}

/// Hold callback-only slices beyond the next request.
pub const Capture = struct {
    result: s3.Result = undefined,
    calls: usize = 0,
    request_id: [128]u8 = undefined,
    upload_id: [s3.xml.max_upload_id_bytes]u8 = undefined,
    etag: [s3.xml.max_etag_bytes]u8 = undefined,
    media_type: [256]u8 = undefined,
};

fn retain(buffer: []u8, value: []const u8) []const u8 {
    @memcpy(buffer[0..value.len], value);
    return buffer[0..value.len];
}

pub fn capture(context: *anyopaque, result: s3.Result) void {
    const target: *Capture = @ptrCast(@alignCast(context));
    target.calls += 1;
    target.result = result;
    target.result.request_id = retain(&target.request_id, result.request_id);
    switch (target.result.outcome) {
        .object => |*meta| {
            meta.etag = retain(&target.etag, meta.etag);
            meta.content_type = retain(&target.media_type, meta.content_type);
        },
        .upload_id => |*id| id.* = retain(&target.upload_id, id.*),
        else => {},
    }
}

pub fn drive(worker: *Worker, output: *Capture) !void {
    while (output.calls == 0) try worker.loop.xev_loop.run(.once);
    try std.testing.expectEqual(1, output.calls);
}

pub fn run(worker: *Worker, request: s3.Request, output: *Capture) !s3.Result {
    output.calls = 0;
    try s3.submit(&worker.service, request, .{ .context = output, .callback = capture });
    try drive(worker, output);
    return output.result;
}

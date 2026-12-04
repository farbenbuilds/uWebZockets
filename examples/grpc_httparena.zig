//! Run the HttpArena RPCs on an h2c or TLS listener.
//! Usage: grpc_httparena <bind> <port> [<cert.pem> <key.pem>]

const std = @import("std");
const uz = @import("uWebZockets");
const grpc = @import("uz.grpc");
const proto = @import("uz.proto");
const benchmark = @import("grpc_benchmark_proto.zig");

const max_messages = 128;
const clients_per_worker = 256;

/// The handler's state lives in the startup-owned HTTP/2 stream storage.
const SumState = struct {
    result: i32 = 0,
    remaining: u8 = 0,
};

const service: grpc.Service = .{
    .methods = &.{
        .{ .path = "/benchmark.BenchmarkService/GetSum", .mode = .unary, .handle = accumulate },
        .{ .path = "/benchmark.BenchmarkService/CollectSum", .mode = .client_streaming, .handle = accumulate },
        .{ .path = "/benchmark.BenchmarkService/StreamSum", .mode = .server_streaming, .handle = stream_sum },
        .{ .path = "/benchmark.BenchmarkService/EchoSum", .mode = .bidirectional, .handle = echo_sum },
    },
    .max_message_bytes = benchmark.message_bytes,
    .max_messages_per_stream = max_messages,
    .context_bytes = @sizeOf(SumState),
};

const profile: uz.http2_profile.Profile = service.profile() catch |err| @compileError(@errorName(err));

fn reply(call: *grpc.Call, result: i32) bool {
    const message: benchmark.SumReply = .{ .result = result };
    call.send_proto(benchmark.SumReply, &message, benchmark.limits) catch {
        // The previous frame drains before the next message or writable event.
        call.finish(.internal, "response could not be staged");
        return false;
    };
    return true;
}

fn sum(call: *grpc.Call, bytes: []const u8) ?i32 {
    const input = proto.decode(benchmark.SumRequest, bytes, benchmark.limits) catch {
        call.finish(.invalid_argument, "invalid SumRequest");
        return null;
    };
    return input.a +% input.b;
}

fn accumulate(call: *grpc.Call, event: grpc.Event) void {
    const state: *SumState = @ptrCast(call.state.ptr);
    switch (event) {
        .message => |bytes| state.result +%= sum(call, bytes) orelse return,
        .half_close => if (reply(call, state.result)) call.finish(.ok, ""),
        .open, .writable, .cancelled, .completed => {},
    }
}

fn set_stream_sum(call: *grpc.Call, state: *SumState, bytes: []const u8) void {
    const input = proto.decode(benchmark.StreamRequest, bytes, benchmark.limits) catch {
        call.finish(.invalid_argument, "invalid StreamRequest");
        return;
    };
    if (input.count < 0 or input.count > max_messages) {
        call.finish(.invalid_argument, "invalid count: expected 0..128");
        return;
    }
    state.* = .{ .result = input.a +% input.b, .remaining = @intCast(input.count) };
}

fn stream_reply(call: *grpc.Call, state: *SumState) void {
    if (state.remaining != 0) {
        if (!reply(call, state.result)) return;
        state.remaining -= 1;
    }
    if (state.remaining == 0) call.finish(.ok, "");
}

fn stream_sum(call: *grpc.Call, event: grpc.Event) void {
    const state: *SumState = @ptrCast(call.state.ptr);
    switch (event) {
        .message => |bytes| set_stream_sum(call, state, bytes),
        .half_close, .writable => stream_reply(call, state),
        .open, .cancelled, .completed => {},
    }
}

fn echo_sum(call: *grpc.Call, event: grpc.Event) void {
    switch (event) {
        .message => |bytes| _ = reply(call, sum(call, bytes) orelse return),
        .half_close => call.finish(.ok, ""),
        .open, .writable, .cancelled, .completed => {},
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 and args.len != 5) return error.ExpectedBindPortAndOptionalTlsFiles;
    const port = try std.fmt.parseInt(u16, args[2], 10);

    const worker_capacity = uz.cluster.default_worker_capacity;
    const workers = if (init.environ_map.get(uz.cluster.workers_environment_variable)) |raw|
        try uz.cluster.parse_worker_count(raw, worker_capacity)
    else
        1;
    const builder = uz.Server.builder(init.io)
        .with_max_clients(clients_per_worker)
        .with_max_header_size(2048)
        .with_max_body_size(1024)
        .with_max_h2_header_block_size(4096)
        .with_max_h2_body_size(1024)
        .with_max_h2_response_header_size(1024)
        .with_max_h2_response_header_count(8)
        .with_max_h2_profile_state_size(profile.state_size);
    const worker_slab_bytes = try builder.slab_bytes();
    var group = try builder
        .build_cluster_with_worker_count(init.gpa, worker_capacity, workers, .{ .cpu_affinity = false });
    defer group.deinit();

    for (0..workers) |index| {
        const worker = group.worker(index) orelse return error.MissingWorker;
        try worker.set_http2_profile(profile);
    }
    if (args.len == 5) try group.enable_https(args[3], args[4]);
    try group.catch_shutdown_signals();
    try group.listen(args[1], port);
    std.log.info("grpc benchmark listener {s}:{d} workers={d} slab_bytes_per_worker={d} tls={}", .{
        args[1], port, workers, worker_slab_bytes, args.len == 5,
    });
    try group.run();
}

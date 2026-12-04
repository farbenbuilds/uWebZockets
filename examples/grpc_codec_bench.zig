//! Time the GetSum protobuf decode and encode without HTTP/2 or gRPC framing.
//! Usage: grpc_codec_bench [iterations]

const std = @import("std");
const proto = @import("uz.proto");
const benchmark = @import("grpc_benchmark_proto.zig");

fn measure(iterations: usize) !void {
    var request_wire = [4]u8{ 0x08, 0x01, 0x10, 0x02 };
    var storage: [16]u8 = undefined;
    for (0..iterations) |_| {
        std.mem.doNotOptimizeAway(&request_wire);
        const request = try proto.decode(benchmark.SumRequest, &request_wire, benchmark.limits);
        const reply: benchmark.SumReply = .{ .result = request.a +% request.b };
        const bytes = try proto.encode(benchmark.SumReply, &reply, &storage, benchmark.limits);
        if (!std.mem.eql(u8, bytes, "\x08\x03")) return error.UnexpectedReply;
        std.mem.doNotOptimizeAway(bytes.ptr);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) return error.ExpectedIterationsOnly;
    const iterations = if (args.len == 2) try std.fmt.parseInt(usize, args[1], 10) else 10_000_000;
    if (iterations == 0) return error.InvalidIterations;
    const warmup = @min(iterations, 100_000);
    try measure(warmup);

    const start = std.Io.Clock.now(.awake, init.io).nanoseconds;
    try measure(iterations);
    const elapsed = std.Io.Clock.now(.awake, init.io).nanoseconds - start;
    if (elapsed <= 0) return error.InvalidSampleTime;
    const ns_per_rpc = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(iterations));

    var buffer: [256]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    try output.interface.print("iterations={d} warmup={d} elapsed_ns={d} ns_per_rpc={d:.3}\n", .{
        iterations, warmup, elapsed, ns_per_rpc,
    });
    try output.interface.flush();
}

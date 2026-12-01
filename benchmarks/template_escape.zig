//! Compares SIMD and scalar HTML text escaping into identical fixed writers.
const std = @import("std");
const escape = @import("html_escape");
const repeat_fixture = @import("repeat_fixture").repeat_fixture;

const samples = 11;
const iterations = 65_536;
const warmup = iterations / 4;

const Input = struct {
    name: []const u8,
    text: []const u8,
};

const inputs = [_]Input{
    .{ .name = "plain", .text = "The best time to plant a tree was twenty years ago. The second best time is now. 春の雪が解ける。" },
    .{ .name = "mixed", .text = "Measure & verify the result before saying \"done\". There's always a lesson in the details. 春の雪が解ける。" },
    .{ .name = "dense", .text = repeat_fixture("<&>\"'", 16) },
};

const EscapeFn = *const fn (*std.Io.Writer, []const u8) std.Io.Writer.Error!void;

pub fn main(init: std.process.Init) !void {
    if (escape.simd_lanes == 0) return error.SimdUnavailable;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const report = &stdout.interface;
    try report.print("simd_lanes\t{d}\nsamples\t{d}\niterations\t{d}\nwarmup_iterations\t{d}\n", .{
        escape.simd_lanes, samples, iterations, warmup,
    });
    try report.writeAll("sample_columns\tworkload\timplementation\tsample\telapsed_ns\tcpu_ns\n");
    for (inputs) |input| try compare(init.io, report, input);
    try report.flush();
}

fn compare(io: std.Io, report: *std.Io.Writer, input: Input) !void {
    var input_buffer: [256]u8 = undefined;
    @memcpy(input_buffer[0..input.text.len], input.text);
    std.mem.doNotOptimizeAway(&input_buffer);
    const bytes = input_buffer[0..input.text.len];

    var scalar_buffer: [input_buffer.len * 6]u8 = undefined;
    var scalar_writer: std.Io.Writer = .fixed(&scalar_buffer);
    try write_scalar(&scalar_writer, bytes);
    var vector_buffer: [input_buffer.len * 6]u8 = undefined;
    var vector_writer: std.Io.Writer = .fixed(&vector_buffer);
    try escape.write_escaped(&vector_writer, bytes);
    if (!std.mem.eql(u8, scalar_writer.buffered(), vector_writer.buffered())) return error.OutputMismatch;
    try report.print("input_hex\t{s}\t{x}\noutput_hex\t{s}\t{x}\n", .{
        input.name, bytes, input.name, vector_writer.buffered(),
    });

    try run(write_scalar, bytes, warmup);
    try run(escape.write_escaped, bytes, warmup);
    for (0..samples) |i| {
        if (i % 2 == 0) {
            try measure(io, report, input.name, "scalar", i + 1, write_scalar, bytes);
            try measure(io, report, input.name, "vector", i + 1, escape.write_escaped, bytes);
        } else {
            try measure(io, report, input.name, "vector", i + 1, escape.write_escaped, bytes);
            try measure(io, report, input.name, "scalar", i + 1, write_scalar, bytes);
        }
    }
}

fn measure(io: std.Io, report: *std.Io.Writer, name: []const u8, variant: []const u8, sample: usize, write: EscapeFn, bytes: []const u8) !void {
    const cpu_start = std.Io.Clock.cpu_thread.now(io);
    const start = std.Io.Clock.awake.now(io);
    try run(write, bytes, iterations);
    const elapsed = start.untilNow(io, .awake).toNanoseconds();
    const cpu = cpu_start.untilNow(io, .cpu_thread).toNanoseconds();
    try report.print("sample\t{s}\t{s}\t{d}\t{d}\t{d}\n", .{ name, variant, sample, elapsed, cpu });
}

noinline fn run(write: EscapeFn, bytes: []const u8, count: usize) !void {
    var output: [256 * 6]u8 = undefined;
    for (0..count) |_| {
        var writer: std.Io.Writer = .fixed(&output);
        try write(&writer, bytes);
        std.mem.doNotOptimizeAway(writer.buffered());
    }
}

fn write_scalar(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (bytes, 0..) |byte, index| {
        const entity = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        if (start != index) try writer.writeAll(bytes[start..index]);
        try writer.writeAll(entity);
        start = index + 1;
    }
    try writer.writeAll(bytes[start..]);
}

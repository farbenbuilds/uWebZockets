//! Clock reads at the worker boundary. Span payloads use Unix time, elapsed
//! durations use the monotonic clock even when the wall clock moves.
const std = @import("std");

pub fn unix_ns(io: std.Io) u64 {
    return bounded(std.Io.Clock.now(.real, io).nanoseconds);
}

pub fn monotonic_ns(io: std.Io) u64 {
    return bounded(std.Io.Clock.now(.awake, io).nanoseconds);
}

fn bounded(value: i96) u64 {
    return @intCast(std.math.clamp(value, 0, std.math.maxInt(u64)));
}

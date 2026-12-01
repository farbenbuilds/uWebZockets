const Request = @import("../http/request.zig").Request;
const hpack = @import("hpack.zig");

/// Alignment of every admitted profile state slice.
pub const state_alignment = 16;
/// A validated HTTP/2 field is encoded as one HPACK name/value pair.
pub const Header = hpack.Header;

/// A blocked operation commits no bytes; a closed stream cannot be reused.
pub const WriteError = error{ WouldBlock, InvalidHeaders, StreamClosed };

/// Why the profile relinquishes a stream slot.
pub const CloseReason = enum { completed, reset, connection_closed };

/// The exact prefix of a borrowed DATA slice accepted by a callback.
pub const DataResult = struct {
    consumed: usize,
    /// Retry unconsumed DATA after the next writable callback.
    paused: bool = false,
};

/// One stream's output and borrowed per-slot state on its worker thread.
pub const Call = struct {
    context: *anyopaque,
    state: []align(state_alignment) u8,
    stream: Stream,
};

/// Classifies an admitted HTTP/2 request head before ordinary route dispatch.
pub const MatchFn = *const fn (*anyopaque, *const Request) bool;
/// Initializes state for a matched request. Request metadata is borrowed.
pub const OpenFn = *const fn (Call, *const Request) void;
/// Consumes inbound DATA. A separate empty event reports remote END_STREAM.
pub const DataFn = *const fn (Call, []const u8, bool) DataResult;
/// Retries blocked work after transport capacity or send credit changes.
pub const WritableFn = *const fn (Call) void;
/// Releases state when output has ended or the stream is canceled.
pub const CloseFn = *const fn (Call, CloseReason) void;

/// A worker-local HTTP/2 protocol profile registered before listening.
/// Matched streams bypass ordinary HTTP routing and middleware. The profile
/// owns their application-level validation. Call state must be initialized
/// in `open`; its bytes are recycled after the corresponding `close`.
pub const Profile = struct {
    context: *anyopaque,
    state_size: usize,
    matches: MatchFn,
    open: OpenFn,
    data: DataFn,
    writable: WritableFn,
    close: CloseFn,
};

/// Selects which outbound field section the write callback must commit.
pub const HeadKind = enum { initial, trailers, terminal };
/// Commits an entire field section or reports bounded backpressure.
pub const WriteHeadFn = *const fn (Stream, HeadKind, u16, []const Header) WriteError!void;
/// Commits a DATA prefix or reports bounded backpressure.
pub const WriteDataFn = *const fn (Stream, []const u8) WriteError!usize;
/// Aborts a profile stream through the bounded HTTP/2 reset queue.
pub const ResetFn = *const fn (Stream) WriteError!void;

/// A generation-checked output handle scoped to its worker and App lifetime.
/// Unlike the handle, borrowed state and DATA bytes cannot escape a callback.
pub const Stream = struct {
    context: *anyopaque,
    generation: u64,
    id: u32,
    index: u16,
    write_head_fn: WriteHeadFn,
    write_data_fn: WriteDataFn,
    reset_fn: ResetFn,

    /// Commits the initial HEADERS without ending the response stream.
    pub fn begin(self: Stream, status: u16, fields: []const Header) WriteError!void {
        return self.write_head_fn(self, .initial, status, fields);
    }

    /// Copies up to one frame; only the returned prefix has been committed.
    pub fn write(self: Stream, bytes: []const u8) WriteError!usize {
        return self.write_data_fn(self, bytes);
    }

    /// Commits the terminal trailer section following initial headers.
    pub fn finish(self: Stream, fields: []const Header) WriteError!void {
        return self.write_head_fn(self, .trailers, 0, fields);
    }

    /// Commits an initial HEADERS section that also ends the response.
    pub fn finish_only(self: Stream, status: u16, fields: []const Header) WriteError!void {
        return self.write_head_fn(self, .terminal, status, fields);
    }

    /// Terminates a stream when the profile cannot represent a response.
    pub fn reset(self: Stream) WriteError!void {
        return self.reset_fn(self);
    }
};

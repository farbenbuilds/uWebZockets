//! Worker-local shutdown policy. The loop supplies monotonic milliseconds
//! and counts accepts still racing cancellation as outstanding work.

pub const Action = enum { wait, finish, abort };

pub const Window = struct {
    deadline_ms: u64,

    /// Repeated stop requests must keep the original window.
    pub fn start(now_ms: u64, grace_ms: u64) Window {
        return .{ .deadline_ms = now_ms +| grace_ms };
    }

    /// Once quiet, only the normal completion and service teardown remains.
    pub fn step(self: Window, now_ms: u64, pending: bool) Action {
        if (!pending) return .finish;
        if (now_ms >= self.deadline_ms) return .abort;
        return .wait;
    }
};

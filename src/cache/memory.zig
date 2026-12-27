//! Fixed-capacity storage owned by one worker.

/// Integers and byte strings occupy distinct key spaces. Put copies the bytes.
pub const Key = union(enum) {
    integer: u64,
    bytes: []const u8,
};

/// Incremental UTF-8 validation across TCP reads and continuations.
pub const State = @import("tachyon").Utf8State;
pub const is_complete = State.is_complete;

/// Reject impossible prefixes immediately, before a peer sends the final byte.
pub fn validate_chunk(state: State, input: []const u8) ?State {
    const next = state.feed(input) catch return null;
    return if (valid_prefix(next)) next else null;
}

/// Tachyon defers range checks on incomplete code points until completion.
pub fn valid_prefix(next: State) bool {
    if (next.carry_len == 0) return true;
    if (next.carry[0] < 0xc2 or next.carry[0] > 0xf4) return false;
    if (next.carry_len == 1) return true;
    const second = next.carry[1];
    if (second & 0xc0 != 0x80) return false;
    switch (next.carry[0]) {
        0xe0 => if (second < 0xa0) return false,
        0xed => if (second >= 0xa0) return false,
        0xf0 => if (second < 0x90) return false,
        0xf4 => if (second >= 0x90) return false,
        else => {},
    }
    return true;
}

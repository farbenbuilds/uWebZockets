//! Per-worker byte storage. Free blocks and live values share one link table.
const std = @import("std");
const assert = std.debug.assert;

const none: u32 = std.math.maxInt(u32);

/// Read and release handles only in their owning arena and only until release.
pub const Chain = struct {
    len: usize = 0,
    head: u32 = none,
};

pub const StoreError = error{ ValueTooLarge, NoSpace };
pub const ReadError = error{BufferTooSmall};

/// Each nonempty value consumes a whole number of blocks, possibly nonadjacent.
pub fn arena(comptime block_count: usize, comptime block_bytes: usize) type {
    if (block_count == 0) @compileError("cache arena needs at least one block");
    if (block_count > none) @compileError("cache arena block indices must fit in u32");
    if (block_bytes == 0) @compileError("cache arena blocks must hold at least one byte");

    const capacity = @as(comptime_int, block_count) * @as(comptime_int, block_bytes);
    const metadata = (@as(comptime_int, block_count) + 2) * @sizeOf(u32);
    if (capacity + metadata > std.math.maxInt(usize) - (@alignOf(u32) - 1)) {
        @compileError("cache arena size exceeds address space");
    }

    return struct {
        storage: [capacity]u8,
        next: [block_count]u32,
        free_head: u32,
        free_count: u32,

        const Self = @This();

        pub fn init(self: *Self) void {
            @memset(&self.storage, 0);
            for (&self.next, 0..) |*link, index| link.* = @intCast(index + 1);
            self.next[block_count - 1] = none;
            self.free_head = 0;
            self.free_count = block_count;
        }

        pub fn available(self: *const Self) usize {
            assert(self.free_count <= block_count);
            return @as(usize, self.free_count) * block_bytes;
        }

        /// Copy from disjoint caller memory. Rejection leaves the arena intact.
        pub fn store(self: *Self, bytes: []const u8) StoreError!Chain {
            if (bytes.len > capacity) return error.ValueTooLarge;
            if (bytes.len > self.available()) return error.NoSpace;
            if (bytes.len == 0) return .{};

            // Detach the free list prefix only after the full value fits.
            const value = Chain{ .head = self.free_head, .len = bytes.len };
            var tail: u32 = none;
            var remaining = bytes;
            while (remaining.len != 0) {
                tail = self.free_head;
                const offset = block_offset(tail);
                const count = @min(remaining.len, block_bytes);
                @memcpy(self.storage[offset..][0..count], remaining[0..count]);
                remaining = remaining[count..];
                self.free_head = self.next[tail];
                self.free_count -= 1;
            }
            self.next[tail] = none;
            return value;
        }

        /// Copy into disjoint caller memory, leaving short buffers untouched.
        pub fn read(self: *const Self, chain: Chain, dest: []u8) ReadError![]const u8 {
            assert(chain.len <= capacity);
            if (dest.len < chain.len) return error.BufferTooSmall;
            var remaining: []u8 = dest[0..chain.len];
            var index = chain.head;
            while (remaining.len != 0) {
                const offset = block_offset(index);
                const count = @min(remaining.len, block_bytes);
                @memcpy(remaining[0..count], self.storage[offset..][0..count]);
                remaining = remaining[count..];
                index = self.next[index];
            }
            assert(index == none);
            return dest[0..chain.len];
        }

        /// Wipe each full block before making it available for reuse.
        pub fn release(self: *Self, chain: Chain) void {
            assert(chain.len <= capacity);
            var index = chain.head;
            for (0..@divCeil(chain.len, block_bytes)) |_| {
                const offset = block_offset(index);
                std.crypto.secureZero(u8, self.storage[offset..][0..block_bytes]);
                const next = self.next[index];
                self.next[index] = self.free_head;
                self.free_head = index;
                self.free_count += 1;
                index = next;
            }
            assert(index == none);
            assert(self.free_count <= block_count);
        }

        fn block_offset(index: u32) usize {
            assert(index < block_count);
            return @as(usize, index) * block_bytes;
        }
    };
}

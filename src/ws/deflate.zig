const std = @import("std");
const tachyon = @import("tachyon");
const c = @import("c");

/// Both the startup slab and lazy route registration use the codec's bound.
pub fn worst_case_scratch_bound(input_len: usize) error{SizeOverflow}!usize {
    return tachyon.max_compressed_len(input_len) catch return error.SizeOverflow;
}

const min_window = 9;
const full_window = 15;

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    return @intFromPtr(a.ptr) < @intFromPtr(b.ptr) + b.len and
        @intFromPtr(b.ptr) < @intFromPtr(a.ptr) + a.len;
}

/// Separate codec storage stays at a stable address when the app moves.
const Storage = struct {
    encoder: tachyon.DeflaterStorage,
    decoder: tachyon.InflaterStorage,
    narrow: [full_window - min_window]c.z_stream,

    fn init_narrow(self: *Storage) !void {
        var initialized: usize = 0;
        errdefer self.end_narrow(initialized);
        for (&self.narrow, min_window..) |*stream, bits| {
            stream.* = std.mem.zeroes(c.z_stream);
            const window: c_int = @intCast(bits);
            // Allocate zlib state once here. Reset between messages discards history.
            if (c.deflateInit2(stream, 6, c.Z_DEFLATED, -window, 8, c.Z_DEFAULT_STRATEGY) != c.Z_OK)
                return error.InitFailed;
            initialized += 1;
        }
    }

    fn end_narrow(self: *Storage, count: usize) void {
        for (self.narrow[0..count]) |*stream| _ = c.deflateEnd(stream);
    }
};

/// One worker processes one complete message at a time. No handle or history
/// survives a message, including after a malformed stream or a short output.
pub const Context = struct {
    storage: *Storage,
    final_decoder: *c.libdeflate_decompressor,

    pub fn init() !Context {
        const storage = try std.heap.c_allocator.create(Storage);
        errdefer std.heap.c_allocator.destroy(storage);
        try storage.init_narrow();
        errdefer storage.end_narrow(storage.narrow.len);
        return .{
            .storage = storage,
            .final_decoder = c.libdeflate_alloc_decompressor() orelse return error.InitFailed,
        };
    }

    pub fn deinit(self: *Context) void {
        c.libdeflate_free_decompressor(self.final_decoder);
        self.storage.end_narrow(self.storage.narrow.len);
        std.heap.c_allocator.destroy(self.storage);
        self.* = undefined;
    }

    pub fn compress_message_window(
        self: *Context,
        input: []const u8,
        scratch: []u8,
        window_bits: u4,
    ) ![]const u8 {
        if (window_bits < min_window) return error.InvalidCompressedData;
        // Tachyon 0.1.5 stores nonempty narrow messages verbatim, which can
        // overflow a frame or write ring even for highly compressible input.
        if (window_bits < full_window and input.len != 0)
            return self.compress_narrow(input, scratch, window_bits);

        var encoder = try tachyon.Deflater.init(&self.storage.encoder, .{
            .window_bits = window_bits,
            .no_context_takeover = true,
        });
        return encoder.compress(input, scratch) catch |err| switch (err) {
            error.OutputTooShort => error.BufferTooSmall,
            else => err,
        };
    }

    fn compress_narrow(
        self: *Context,
        input: []const u8,
        scratch: []u8,
        window_bits: u4,
    ) ![]const u8 {
        const storage = std.mem.asBytes(self.storage);
        if (overlaps(input, scratch) or overlaps(input, storage) or overlaps(scratch, storage))
            return error.AliasedBuffer;
        if (scratch.len < try worst_case_scratch_bound(input.len)) return error.BufferTooSmall;

        const stream = &self.storage.narrow[window_bits - min_window];
        if (c.deflateReset(stream) != c.Z_OK) return error.InitFailed;
        var remaining = input;
        var written: usize = 0;
        while (written < scratch.len) {
            const in_len: c_uint = @intCast(@min(remaining.len, std.math.maxInt(c_uint)));
            const out_len: c_uint = @intCast(@min(scratch.len - written, std.math.maxInt(c_uint)));
            stream.next_in = @constCast(remaining.ptr);
            stream.avail_in = in_len;
            stream.next_out = scratch[written..].ptr;
            stream.avail_out = out_len;
            const flush = remaining.len == in_len;
            const result = c.deflate(stream, if (flush) c.Z_SYNC_FLUSH else c.Z_NO_FLUSH);
            if (result != c.Z_OK) return error.InvalidCompressedData;
            remaining = remaining[in_len - stream.avail_in ..];
            written += out_len - stream.avail_out;
            if (!flush or stream.avail_out == 0) continue;
            if (remaining.len != 0 or !std.mem.endsWith(u8, scratch[0..written], &tachyon.sync_tail))
                return error.InvalidCompressedData;
            return scratch[0 .. written - tachyon.sync_tail.len];
        }
        return error.BufferTooSmall;
    }

    pub fn decompress_message_window(
        self: *Context,
        input: []const u8,
        output: []u8,
        window_bits: u4,
    ) ![]const u8 {
        var decoder = try tachyon.Inflater.init(&self.storage.decoder, .{
            .window_bits = window_bits,
            .no_context_takeover = true,
        });
        return decoder.decompress(input, output) catch |err| switch (err) {
            error.MessageTooLarge => error.OutputTooLarge,
            error.InvalidCompressedData => self.decode_final_block(input, output),
            else => err,
        };
    }

    // Tachyon 0.1.5 rejects BFINAL. RFC 7692 section 7.2.3.4 permits a
    // finished stream followed by the stripped empty stored block header.
    // Require exact consumption so trailing garbage cannot pass as padding.
    fn decode_final_block(self: *Context, input: []const u8, output: []u8) ![]const u8 {
        if (input.len < 2 or input[input.len - 1] != 0) return error.InvalidCompressedData;
        var consumed: usize = 0;
        var written: usize = 0;
        const result = c.libdeflate_deflate_decompress_ex(
            self.final_decoder,
            input.ptr,
            input.len - 1,
            output.ptr,
            output.len,
            &consumed,
            &written,
        );
        if (result == c.LIBDEFLATE_INSUFFICIENT_SPACE) return error.OutputTooLarge;
        if (result != c.LIBDEFLATE_SUCCESS or consumed != input.len - 1) return error.InvalidCompressedData;
        return output[0..written];
    }
};

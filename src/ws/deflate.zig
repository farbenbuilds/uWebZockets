const std = @import("std");
const tachyon = @import("tachyon");
const c = @import("c");

/// Both the startup slab and lazy route registration use the codec's bound.
pub fn worst_case_scratch_bound(input_len: usize) error{SizeOverflow}!usize {
    return tachyon.max_compressed_len(input_len) catch return error.SizeOverflow;
}

/// Separate codec storage stays at a stable address when the app moves.
const Storage = struct {
    encoder: tachyon.DeflaterStorage,
    decoder: tachyon.InflaterStorage,
};

/// One worker processes one complete message at a time. No handle or history
/// survives a message, including after a malformed stream or a short output.
pub const Context = struct {
    storage: *Storage,
    final_decoder: *c.libdeflate_decompressor,

    pub fn init() !Context {
        const storage = try std.heap.c_allocator.create(Storage);
        errdefer std.heap.c_allocator.destroy(storage);
        return .{
            .storage = storage,
            .final_decoder = c.libdeflate_alloc_decompressor() orelse return error.InitFailed,
        };
    }

    pub fn deinit(self: *Context) void {
        c.libdeflate_free_decompressor(self.final_decoder);
        std.heap.c_allocator.destroy(self.storage);
        self.* = undefined;
    }

    pub fn compress_message_window(
        self: *Context,
        input: []const u8,
        scratch: []u8,
        window_bits: u4,
    ) ![]const u8 {
        if (window_bits < 9) return error.InvalidCompressedData;
        var encoder = try tachyon.Deflater.init(&self.storage.encoder, .{
            .window_bits = window_bits,
            .no_context_takeover = true,
        });
        return encoder.compress(input, scratch) catch |err| switch (err) {
            error.OutputTooShort => error.BufferTooSmall,
            else => err,
        };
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

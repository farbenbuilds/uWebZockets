const std = @import("std");
const tcp_file = @import("../core/tcp_file.zig");
const TcpConnection = @import("../core/tcp.zig").TcpConnection;

/// Queues one HTTP/1.1 chunk without retaining `data`.
pub fn send_chunk(conn: *TcpConnection, data: []const u8) !void {
    return send_chunk_mode(conn, data, .standard);
}

/// Queues one complete chunk, choosing the TLS write policy for the record.
pub fn send_chunk_mode(conn: *TcpConnection, data: []const u8, mode: tcp_file.WriteMode) !void {
    if (data.len == 0) return;

    var hex_buf: [16]u8 = undefined;
    const hex_len = std.fmt.bufPrint(&hex_buf, "{x}\r\n", .{data.len}) catch return error.BufferOverflow;
    try tcp_file.write_data_parts_mode(conn, &.{ hex_len, data, "\r\n" }, mode);
    @import("../observability/http.zig").sent(&conn.req, data.len);
}

/// Queues each non-empty HTTP/1.1 chunk without retaining caller slices.
pub fn send_chunks(conn: *TcpConnection, chunks: []const []const u8) !void {
    for (chunks) |data| {
        try send_chunk(conn, data);
    }
}

/// Queues the terminal zero-size chunk.
pub fn end(conn: *TcpConnection) !void {
    try conn.write_data("0\r\n\r\n");
}

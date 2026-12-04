const proto = @import("uz.proto");

pub const message_bytes = 1024;
pub const limits: proto.Limits = .{
    .max_message_bytes = message_bytes,
    .max_field_bytes = message_bytes,
    .max_fields = 32,
};

/// Input to the HttpArena unary and streaming sum methods.
pub const SumRequest = struct {
    a: i32 = 0,
    b: i32 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "a", .kind = .int32 },
        .{ .number = 2, .field = "b", .kind = .int32 },
    };
};

/// Input to the server-streaming method with its reply count.
pub const StreamRequest = struct {
    a: i32 = 0,
    b: i32 = 0,
    count: i32 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "a", .kind = .int32 },
        .{ .number = 2, .field = "b", .kind = .int32 },
        .{ .number = 3, .field = "count", .kind = .int32 },
    };
};

/// A single signed protobuf int32 result.
pub const SumReply = struct {
    result: i32 = 0,

    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "result", .kind = .int32 },
    };
};

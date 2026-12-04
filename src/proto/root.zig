//! Optional, allocation-free protobuf wire and typed message codec.

const wire = @import("wire.zig");

pub const Limits = wire.Limits;
pub const Error = wire.Error;
pub const Value = wire.Value;
pub const Field = wire.Field;
pub const WireType = wire.WireType;
pub const Decoder = @import("decode.zig").Decoder;
pub const Encoder = @import("encode.zig").Encoder;
pub const FieldSpec = @import("schema.zig").FieldSpec;
pub const Kind = @import("schema.zig").Kind;
pub const Mode = @import("schema.zig").Mode;
pub const repeated = @import("schema.zig").repeated;
pub const decode = @import("decode.zig").decode;
pub const encode = @import("encode.zig").encode;

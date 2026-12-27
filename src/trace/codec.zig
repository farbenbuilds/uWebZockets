//! OTLP trace v1 wire mappings for a single resource and instrumentation scope.
const std = @import("std");
const proto = @import("uz.proto");
const trace = @import("../observability/trace.zig");
const redaction = @import("../observability/redaction.zig");

/// The same cap applies to an initial export and each of its retries.
pub const max_batch_size = 16;
/// Reserve tag, length, timestamp and scalar overhead around each inline field.
const max_span_bytes = 256 + trace.max_name + trace.max_tracestate +
    trace.max_attributes * (trace.max_key + trace.max_value + 16) +
    trace.max_events * (trace.max_name + 16);
/// One resource and scope plus a full batch of maximal spans.
pub const max_request_bytes = 1024 + max_batch_size * max_span_bytes;
/// Bound both HTTP body buffering and protobuf parsing.
pub const max_response_bytes = 4096;

/// Borrowed deployment metadata, independent of request or user input.
pub const Resource = struct {
    service_name: []const u8,
    service_version: []const u8 = "",
};

/// A single string or integer value, including explicitly empty strings and zero.
const AnyValue = struct {
    text: ?[]const u8 = null,
    integer: ?i64 = null,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "text", .kind = .string, .mode = .optional },
        .{ .number = 3, .field = "integer", .kind = .int64, .mode = .optional },
    };
};

/// Both resource and span attributes use common.v1.KeyValue.
const KeyValue = struct {
    key: []const u8 = "",
    value: ?AnyValue = null,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "key", .kind = .string },
        .{ .number = 2, .field = "value", .kind = .message, .mode = .optional },
    };
};

/// OTLP status reserves tag 1 and places the status code at tag 3.
const Status = struct {
    code: i32 = 0,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 3, .field = "code", .kind = .enum_value },
    };
};

/// Named span event with a wall-clock timestamp in nanoseconds.
const Event = struct {
    time_ns: u64 = 0,
    name: []const u8 = "",
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "time_ns", .kind = .fixed64 },
        .{ .number = 2, .field = "name", .kind = .string },
    };
};

/// Slices borrow the input span and filtered vendor state through the encode call.
const Span = struct {
    trace_id: []const u8 = "",
    span_id: []const u8 = "",
    trace_state: []const u8 = "",
    parent_span_id: []const u8 = "",
    name: []const u8 = "",
    kind: i32 = 0,
    start_ns: u64 = 0,
    end_ns: u64 = 0,
    attributes: proto.repeated(KeyValue, trace.max_attributes) = .{},
    dropped_attributes: u32 = 0,
    events: proto.repeated(Event, trace.max_events) = .{},
    dropped_events: u32 = 0,
    status: ?Status = null,
    flags: u32 = 0,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "trace_id", .kind = .bytes },
        .{ .number = 2, .field = "span_id", .kind = .bytes },
        .{ .number = 3, .field = "trace_state", .kind = .string },
        .{ .number = 4, .field = "parent_span_id", .kind = .bytes },
        .{ .number = 5, .field = "name", .kind = .string },
        .{ .number = 6, .field = "kind", .kind = .enum_value },
        .{ .number = 7, .field = "start_ns", .kind = .fixed64 },
        .{ .number = 8, .field = "end_ns", .kind = .fixed64 },
        .{ .number = 9, .field = "attributes", .kind = .message, .mode = .repeated },
        .{ .number = 10, .field = "dropped_attributes", .kind = .uint32 },
        .{ .number = 11, .field = "events", .kind = .message, .mode = .repeated },
        .{ .number = 12, .field = "dropped_events", .kind = .uint32 },
        .{ .number = 15, .field = "status", .kind = .message, .mode = .optional },
        .{ .number = 16, .field = "flags", .kind = .fixed32 },
    };
};

/// Identifies the source of the instrumentation.
const Scope = struct {
    name: []const u8 = "",
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "name", .kind = .string },
    };
};

/// A batch never mixes instrumentation scopes.
const ScopeSpans = struct {
    scope: ?Scope = null,
    spans: proto.repeated(Span, max_batch_size) = .{},
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "scope", .kind = .message, .mode = .optional },
        .{ .number = 2, .field = "spans", .kind = .message, .mode = .repeated },
    };
};

/// Resource attributes are independent of the queue's span attribute bound.
const Attributes = struct {
    entries: proto.repeated(KeyValue, 2) = .{},
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "entries", .kind = .message, .mode = .repeated },
    };
};

/// One entry in the resource_spans field of an ExportTraceServiceRequest.
const ResourceSpans = struct {
    resource: ?Attributes = null,
    scope: ?ScopeSpans = null,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "resource", .kind = .message, .mode = .optional },
        .{ .number = 2, .field = "scope", .kind = .message, .mode = .optional },
    };
};

/// This worker always supplies exactly one resource.
const Request = struct {
    resources: ?ResourceSpans = null,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "resources", .kind = .message, .mode = .optional },
    };
};

pub const EncodeError = proto.Error || error{ InvalidBatchSize, InvalidResource, InvalidSpan };

pub fn valid_resource(resource: Resource) bool {
    if (resource.service_name.len == 0 or resource.service_name.len > 256) return false;
    if (resource.service_version.len > 256) return false;
    if (!std.unicode.utf8ValidateSlice(resource.service_name)) return false;
    return std.unicode.utf8ValidateSlice(resource.service_version);
}

/// Writes a bounded request to storage disjoint from the spans and resource.
pub fn encode(
    spans: []const trace.Span,
    resource: Resource,
    output: []u8,
) EncodeError![]const u8 {
    if (spans.len == 0 or spans.len > max_batch_size) return error.InvalidBatchSize;
    if (!valid_resource(resource)) return error.InvalidResource;
    var request = Request{ .resources = .{
        .resource = .{ .entries = .{
            .items = .{
                .{ .key = "service.name", .value = .{ .text = resource.service_name } },
                .{ .key = "service.version", .value = .{ .text = resource.service_version } },
            },
            .len = if (resource.service_version.len == 0) 1 else 2,
        } },
        .scope = .{ .scope = .{ .name = "uWebZockets" } },
    } };
    const batch = &request.resources.?.scope.?.spans;
    batch.len = spans.len;
    // Direct callers can supply unfiltered spans. Keep each compacted list
    // separate until the whole batch has been encoded.
    var states: [max_batch_size][trace.max_tracestate]u8 = undefined;
    for (spans, batch.items[0..batch.len], states[0..batch.len]) |*span, *wire, *state| {
        try map_span(span, wire, state);
    }
    return proto.encode(Request, &request, output, .{});
}

fn map_span(span: *const trace.Span, wire: *Span, state: []u8) EncodeError!void {
    if (std.mem.allEqual(u8, &span.context.trace_id, 0)) return error.InvalidSpan;
    if (std.mem.allEqual(u8, &span.context.span_id, 0)) return error.InvalidSpan;
    if (span.parent_span_id) |*id| {
        if (std.mem.allEqual(u8, id, 0)) return error.InvalidSpan;
    }
    if (span.name_len == 0 or span.name_len > span.name.len) return error.InvalidSpan;
    if (span.tracestate_len > span.tracestate.len) return error.InvalidSpan;
    if (span.attribute_count > span.attributes.len) return error.InvalidSpan;
    if (span.event_count > span.events.len) return error.InvalidSpan;
    if (span.end_ns < span.start_ns) return error.InvalidSpan;
    const valid_state = trace.parse_tracestate(span.tracestate[0..span.tracestate_len]) catch
        return error.InvalidSpan;
    wire.* = .{
        .trace_id = &span.context.trace_id,
        .span_id = &span.context.span_id,
        .trace_state = redaction.copy_tracestate(valid_state, state),
        .parent_span_id = if (span.parent_span_id) |*id| id else "",
        .name = span.name[0..span.name_len],
        .kind = @backingInt(span.kind),
        .start_ns = span.start_ns,
        .end_ns = span.end_ns,
        .dropped_attributes = span.dropped_attributes,
        .dropped_events = span.dropped_events,
        .status = .{ .code = @backingInt(span.status) },
        .flags = span.context.flags,
    };
    for (span.attributes[0..span.attribute_count]) |*attribute| {
        if (attribute.key_len == 0 or attribute.key_len > attribute.key.len) {
            return error.InvalidSpan;
        }
        if (attribute.value_len > attribute.value.len) return error.InvalidSpan;
        const key = attribute.key[0..attribute.key_len];
        if (redaction.sensitive(key)) {
            wire.dropped_attributes +|= 1;
            continue;
        }
        wire.attributes.items[wire.attributes.len] = .{
            .key = key,
            .value = if (attribute.integer) |number|
                .{ .integer = number }
            else
                .{ .text = attribute.value[0..attribute.value_len] },
        };
        wire.attributes.len += 1;
    }
    wire.events.len = span.event_count;
    for (span.events[0..span.event_count], 0..) |*event, index| {
        if (event.name_len == 0 or event.name_len > event.name.len) return error.InvalidSpan;
        wire.events.items[index] = .{
            .time_ns = event.time_ns,
            .name = event.name[0..event.name_len],
        };
    }
}

/// Validate warnings without sending collector-supplied text to the application log.
const PartialSuccess = struct {
    rejected: i64 = 0,
    message: []const u8 = "",
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "rejected", .kind = .int64 },
        .{ .number = 2, .field = "message", .kind = .string },
    };
};

/// ExportTraceServiceResponse is empty on full success.
const Response = struct {
    partial_success: ?PartialSuccess = null,
    pub const proto_fields: []const proto.FieldSpec = &.{
        .{ .number = 1, .field = "partial_success", .kind = .message, .mode = .optional },
    };
};

pub const DecodeError = proto.Error || error{InvalidRejectionCount};

/// Returns the rejected count. A partial success must never be retried.
pub fn decode_response(body: []const u8, batch_count: usize) DecodeError!usize {
    const response = try proto.decode(Response, body, .{
        .max_message_bytes = max_response_bytes,
        .max_fields = 64,
        .max_depth = 1,
    });
    const partial = response.partial_success orelse return 0;
    if (partial.rejected < 0 or partial.rejected > batch_count) return error.InvalidRejectionCount;
    return @intCast(partial.rejected);
}

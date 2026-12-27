//! Check the actual value type. Only a top-level byte slice has a copying path.
pub fn supported(comptime Value: type) bool {
    if (Value == []const u8) return true;
    return comptime pointer_free(Value) and @sizeOf(Value) > 0;
}

// Each recursive step descends into a field by value. Pointers, including
// slices and any indirection capable of forming a cycle, end the walk.
fn pointer_free(comptime Value: type) bool {
    return switch (@typeInfo(Value)) {
        .void, .bool, .int, .float, .@"enum", .error_set => true,
        .array => |array| pointer_free(array.child),
        .vector => |vector| pointer_free(vector.child),
        .optional => |optional| pointer_free(optional.child),
        .error_union => |result| pointer_free(result.payload),
        inline .@"struct", .@"union" => |record| fields_owned(record.field_types),
        else => false,
    };
}

fn fields_owned(comptime fields: []const type) bool {
    for (fields) |field| {
        if (!pointer_free(field)) return false;
    }
    return true;
}

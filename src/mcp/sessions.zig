//! Caller-owned session state for one MCP worker. Time is monotonic in milliseconds.
const std = @import("std");

pub const capacity = 16;
pub const max_tools = @import("registry.zig").max_tools;
pub const id_length = 32;
pub const max_principal_bytes = 64;

/// A slot reference remains valid through expiry until the worker drains and removes it.
pub const Handle = struct {
    index: usize,
    generation: u64,
};

/// A public application identifier copied out of the request's authentication context.
const Principal = struct {
    bytes: [max_principal_bytes]u8 = @splat(0),
    len: u8 = 0,
};

/// A fixed window starts on the first admitted operation.
const Window = struct {
    start_ms: u64 = 0,
    count: u32 = 0,
};

/// The principal budget outlives every session opened under it.
const PrincipalBudget = struct {
    principal: Principal = .{},
    window: Window = .{},
};

/// The worker supplies the canonical static protocol version and marks initialization.
pub const Slot = struct {
    principal: Principal = .{},
    id: [id_length]u8 = @splat(0),
    version: []const u8 = "",
    window: Window = .{},
    generation: u64 = 0,
    expires_ms: u64 = 0,
    initialized: bool = false,
    active: bool = false,
    /// Remain reserved but invisible until all transport wakeups return.
    retiring: bool = false,
};

/// Session and rate state are local to the event loop running the service.
pub const Table = struct {
    slots: [capacity]Slot = @splat(.{}),
    principals: [capacity]PrincipalBudget = @splat(.{}),
    tools: [max_tools]Window = @splat(.{}),
};

/// Request budgets and worker-wide per-tool invocation budgets.
pub const RateLimits = struct {
    window_ms: u64 = 60_000,
    per_principal: u32 = 120,
    per_session: u32 = 60,
    per_tool: u32 = 30,
    per_destructive_tool: u32 = 5,
};

pub fn valid_rates(limits: RateLimits) bool {
    return limits.window_ms != 0 and limits.per_principal != 0 and limits.per_session != 0 and
        limits.per_tool != 0 and limits.per_destructive_tool != 0;
}

/// Only public, single-line audit labels can identify a principal.
pub fn valid_principal(value: []const u8) bool {
    if (value.len == 0 or value.len > max_principal_bytes) return false;
    for (value) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '_', ':', '@', '-' => {},
            else => return false,
        }
    }
    return true;
}

fn copy_principal(value: []const u8) Principal {
    std.debug.assert(value.len > 0);
    std.debug.assert(value.len <= max_principal_bytes);
    var result: Principal = .{ .len = @intCast(value.len) };
    @memcpy(result.bytes[0..value.len], value);
    return result;
}

/// Supply fresh CSPRNG output and a canonical static version from negotiation.
/// Expired slots stay occupied until their pending work and streams have drained.
pub fn create(
    table: *Table,
    entropy: [16]u8,
    principal: []const u8,
    version: []const u8,
    now_ms: u64,
    ttl_ms: u64,
) error{ InvalidPrincipal, InvalidTtl, DuplicateId, Full }!Handle {
    if (!valid_principal(principal)) return error.InvalidPrincipal;
    if (ttl_ms == 0) return error.InvalidTtl;
    const expires_ms = std.math.add(u64, now_ms, ttl_ms) catch return error.InvalidTtl;
    const id = std.fmt.bytesToHex(entropy, .lower);
    var free: ?usize = null;
    for (&table.slots, 0..) |*slot, i| {
        if (slot.active) {
            if (std.crypto.timing_safe.eql([id_length]u8, slot.id, id)) return error.DuplicateId;
            continue;
        }
        // Retire a slot permanently before its oldest handle can alias a new occupant.
        if (free == null and slot.generation < std.math.maxInt(u64)) free = i;
    }
    const index = free orelse return error.Full;
    const slot = &table.slots[index];
    std.debug.assert(!slot.active);
    slot.* = .{
        .principal = copy_principal(principal),
        .id = id,
        .version = version,
        .generation = slot.generation + 1,
        .expires_ms = expires_ms,
        .active = true,
    };
    return .{ .index = index, .generation = slot.generation };
}

/// Unknown, expired and differently owned IDs are indistinguishable to the caller.
pub fn lookup(
    table: *const Table,
    id: []const u8,
    principal: []const u8,
    now_ms: u64,
) ?Handle {
    if (id.len != id_length) return null;
    for (&table.slots, 0..) |*slot, i| {
        if (!slot.active or slot.retiring or now_ms >= slot.expires_ms) continue;
        if (!std.crypto.timing_safe.eql([id_length]u8, slot.id, id[0..id_length].*)) continue;
        const owner = &slot.principal;
        if (!std.mem.eql(u8, owner.bytes[0..owner.len], principal)) return null;
        return .{ .index = i, .generation = slot.generation };
    }
    return null;
}

/// The scheduler drains this handle before calling remove and polling for another.
pub fn expired(table: *const Table, now_ms: u64) ?Handle {
    for (&table.slots, 0..) |*slot, i| {
        if (!slot.active or slot.retiring or now_ms < slot.expires_ms) continue;
        return .{ .index = i, .generation = slot.generation };
    }
    return null;
}

/// Only the transport owner may use this generation check in place of authentication.
pub fn current(table: *const Table, handle: Handle) bool {
    if (handle.index >= capacity) return false;
    const slot = &table.slots[handle.index];
    return slot.active and slot.generation == handle.generation;
}

/// Release a drained slot exactly once. Preserve its generation across reuse.
pub fn remove(table: *Table, handle: Handle) bool {
    if (!current(table, handle)) return false;
    table.slots[handle.index] = .{ .generation = handle.generation };
    return true;
}

fn consume(window: *Window, limit: u32, window_ms: u64, now_ms: u64) bool {
    if (limit == 0 or window_ms == 0 or now_ms < window.start_ms) return false;
    if (window.count == 0 or now_ms - window.start_ms >= window_ms) {
        window.* = .{ .start_ms = now_ms };
    }
    if (window.count >= limit) return false;
    window.count += 1;
    return true;
}

/// Charge every authenticated request, including initialization and session termination.
/// A full table refuses new principals until a budget expires, never evicting live keys.
pub fn consume_principal(
    table: *Table,
    limits: RateLimits,
    principal: []const u8,
    now_ms: u64,
) bool {
    if (!valid_principal(principal)) return false;
    if (limits.window_ms == 0 or limits.per_principal == 0) return false;
    var free: ?*PrincipalBudget = null;
    for (&table.principals) |*budget| {
        const key = &budget.principal;
        if (std.mem.eql(u8, key.bytes[0..key.len], principal)) {
            return consume(&budget.window, limits.per_principal, limits.window_ms, now_ms);
        }
        const elapsed_ms = now_ms -| budget.window.start_ms;
        if (key.len == 0 or elapsed_ms >= limits.window_ms) free = budget;
    }
    const budget = free orelse return false;
    budget.* = .{
        .principal = copy_principal(principal),
        .window = .{ .start_ms = now_ms, .count = 1 },
    };
    return true;
}

/// Stale completions must never consume a replacement session's budget.
pub fn consume_session(table: *Table, limits: RateLimits, handle: Handle, now_ms: u64) bool {
    if (!current(table, handle)) return false;
    const slot = &table.slots[handle.index];
    if (slot.retiring or now_ms >= slot.expires_ms) return false;
    return consume(&slot.window, limits.per_session, limits.window_ms, now_ms);
}

/// Charge the immutable registry index across all principals and sessions on this worker.
pub fn consume_tool(
    table: *Table,
    limits: RateLimits,
    tool_index: usize,
    destructive: bool,
    now_ms: u64,
) bool {
    if (tool_index >= max_tools) return false;
    const limit = if (destructive)
        @min(limits.per_tool, limits.per_destructive_tool)
    else
        limits.per_tool;
    return consume(&table.tools[tool_index], limit, limits.window_ms, now_ms);
}

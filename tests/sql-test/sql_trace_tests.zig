//! Query identity must survive wait queues, cancellation and callback reuse.

const std = @import("std");
const options = @import("module_options");
const support = @import("test_support");
const trace = support.public_api.trace;
const sql = support.sql;
const metrics = support.metrics;
const testing = std.testing;
const fixture = @import("sql_test_support.zig");

fn entropy(context: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const next: *u8 = @ptrCast(context orelse return error.EntropyFailed);
    @memset(bytes, next.*);
    next.* += 1;
}

fn tracing(slots: []trace.Slot, storage: []trace.Span, next: *u8) trace.Worker {
    return .{
        .slots = slots,
        .queue = .{ .storage = storage },
        .entropy = .{ .context = next, .fill = entropy },
    };
}

/// The callback may immediately recycle its query storage.
const Capture = struct {
    queue: *trace.Queue,
    pending: usize = 0,
    calls: usize = 0,
    failure: ?sql.RuntimeError = null,
    reuse: ?*sql.Query = null,
};

fn complete(context: *anyopaque, outcome: sql.QueryOutcome) void {
    const result: *Capture = @ptrCast(@alignCast(context));
    result.calls += 1;
    result.pending = trace.pending(result.queue);
    if (outcome == .failure) result.failure = outcome.failure;
    if (result.reuse) |query| query.* = make_query(result, null);
}

fn make_query(result: *Capture, parent: ?trace.Handle) sql.Query {
    return .{
        .statement = .{ .name = "lookup", .sql = "SELECT $1::text /* private SQL */" },
        .params = &.{.{ .value = .{ .text = "secret parameter" } }},
        .context = result,
        .callback = complete,
        .trace_parent = parent,
    };
}

fn expect_statement(
    queue: *trace.Queue,
    parent: trace.Handle,
    status: trace.Status,
    label: []const u8,
) !void {
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(queue, &span));
    try testing.expectEqualStrings("sql.query", span.name[0..span.name_len]);
    try testing.expectEqual(trace.Kind.client, span.kind);
    try testing.expectEqualSlices(u8, &parent.context.trace_id, &span.context.trace_id);
    try testing.expectEqualSlices(u8, &parent.context.span_id, &span.parent_span_id.?);
    try testing.expect(!std.mem.eql(u8, &parent.context.span_id, &span.context.span_id));
    try testing.expectEqual(status, span.status);
    try testing.expect(span.start_ns > 0);
    try testing.expect(span.end_ns >= span.start_ns);
    try testing.expectEqual(1, span.attribute_count);
    const entry = &span.attributes[0];
    try testing.expectEqualStrings("db.statement.name", entry.key[0..entry.key_len]);
    try testing.expectEqualStrings(label, entry.value[0..entry.value_len]);
    try testing.expectEqual(0, span.event_count);
    try testing.expectEqual(0, span.tracestate_len);
    try testing.expectEqual(0, span.dropped_attributes);
    try testing.expect(std.mem.find(u8, &entry.value, "private SQL") == null);
    try testing.expect(std.mem.find(u8, &entry.value, "secret parameter") == null);
}

test "sqlite observation follows row generations on early release, reset and reuse" {
    if (!options.sqlite) return;
    const sqlite = sql.sqlite;
    var slots: [2]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var next: u8 = 3;
    var worker = tracing(&slots, &storage, &next);
    const parent = try trace.start(&worker, .{ .name = "GET", .start_ns = 1 });
    defer trace.end(parent, 2);
    const context: sqlite.TraceContext = .{ .parent = parent, .io = testing.io };
    var registry = metrics.Registry{};
    var statements: [2]sqlite.Prepared = @splat(.{});
    var lookaside: [8192]u8 align(8) = undefined;
    var db = try sqlite.Db.init(.{ .metrics = if (options.metrics) &registry else {} }, &statements, &lookaside);
    defer db.deinit();
    try db.prepare(1, "SELECT ?1 /* private SQL */");
    db.seal();
    const params = [_]sqlite.Param{.{ .value = .{ .text = "secret parameter" } }};
    var first = try db.query_traced(1, &params, context);
    try testing.expectError(error.ConnectionBusy, db.exec_traced(1, &params, context));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    var stale = first;
    try testing.expect((try first.next()) != null);
    first.deinit();
    try expect_statement(&worker.queue, parent, .ok, "sqlite.slot.1");
    var second = try db.query_traced(1, &params, context);
    try testing.expectError(error.StaleRow, stale.next());
    stale.deinit();
    try testing.expectEqual(0, trace.pending(&worker.queue));
    db.reset();
    second.deinit();
    try expect_statement(&worker.queue, parent, .ok, "sqlite.slot.1");
    try db.exec_traced(1, &params, context);
    try expect_statement(&worker.queue, parent, .ok, "sqlite.slot.1");
    try db.exec(1, &params);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
    if (options.metrics) {
        try testing.expectEqual(4, metrics.get(&registry, .sql_queries));
        try testing.expectEqual(0, metrics.get(&registry, .sql_query_errors));
    }
}

test "sqlite observation reports a deferred constraint at early RETURNING reset" {
    if (!options.sqlite) return;
    const sqlite = sql.sqlite;
    var slots: [2]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var next: u8 = 7;
    var worker = tracing(&slots, &storage, &next);
    const parent = try trace.start(&worker, .{ .name = "POST", .start_ns = 1 });
    defer trace.end(parent, 2);
    var registry = metrics.Registry{};
    var statements: [3]sqlite.Prepared = @splat(.{});
    var lookaside: [8192]u8 align(8) = undefined;
    var db = try sqlite.Db.init(.{ .metrics = if (options.metrics) &registry else {} }, &statements, &lookaside);
    defer db.deinit();
    try db.prepare(0, "CREATE TABLE parent(id INTEGER PRIMARY KEY)");
    try db.exec(0, &.{});
    try db.prepare(1, "CREATE TABLE child(id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)");
    try db.exec(1, &.{});
    try db.prepare(2, "INSERT INTO child VALUES(1) RETURNING id");
    db.seal();
    var rows = try db.query_traced(2, &.{}, .{ .parent = parent, .io = testing.io });
    try testing.expect((try rows.next()) != null);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    rows.deinit();
    rows.deinit();
    try expect_statement(&worker.queue, parent, .failed, "sqlite.slot.2");
    try testing.expectEqual(0, trace.dropped(&worker));
    if (options.metrics) {
        try testing.expectEqual(3, metrics.get(&registry, .sql_queries));
        try testing.expectEqual(1, metrics.get(&registry, .sql_query_errors));
    }
}

test "sqlite observation terminates bind, constraint, VM and result-limit failures exactly once" {
    if (!options.sqlite) return;
    const sqlite = sql.sqlite;
    var slots: [2]trace.Slot = @splat(.{});
    var storage: [1]trace.Span = undefined;
    var next: u8 = 5;
    var worker = tracing(&slots, &storage, &next);
    const parent = try trace.start(&worker, .{ .name = "GET", .start_ns = 1 });
    defer trace.end(parent, 2);
    const context: sqlite.TraceContext = .{ .parent = parent, .io = testing.io };
    var registry = metrics.Registry{};
    var statements: [5]sqlite.Prepared = @splat(.{});
    var lookaside: [8192]u8 align(8) = undefined;
    var db = try sqlite.Db.init(.{
        .metrics = if (options.metrics) &registry else {},
        .max_vm_steps = 1000,
        .limits = .{ .max_rows = 1 },
    }, &statements, &lookaside);
    defer db.deinit();
    try db.prepare(0, "CREATE TABLE t(id INTEGER NOT NULL)");
    try db.exec(0, &.{});
    try db.prepare(1, "INSERT INTO t VALUES(?1)");
    try db.prepare(2, "WITH RECURSIVE n(v) AS (VALUES(0) UNION ALL SELECT v+1 FROM n WHERE v<1000000) SELECT sum(v) FROM n");
    try db.prepare(3, "SELECT 1 UNION ALL SELECT 2");
    try db.prepare(4, "SELECT 1");
    db.seal();
    try testing.expectError(error.TooManyParameters, db.exec_traced(1, &.{}, context));
    try expect_statement(&worker.queue, parent, .failed, "sqlite.slot.1");
    try testing.expectError(error.SqliteConstraint, db.exec_traced(1, &.{.{ .value = .null }}, context));
    try expect_statement(&worker.queue, parent, .failed, "sqlite.slot.1");
    try testing.expectError(error.QueryTimeout, db.exec_traced(2, &.{}, context));
    try expect_statement(&worker.queue, parent, .failed, "sqlite.slot.2");
    try testing.expectError(error.TooManyRows, db.exec_traced(3, &.{}, context));
    try expect_statement(&worker.queue, parent, .failed, "sqlite.slot.3");
    try testing.expectEqual(0, trace.dropped(&worker));
    try db.exec_traced(4, &.{}, context);
    try db.exec_traced(4, &.{}, context);
    try testing.expectEqual(1, trace.dropped(&worker));
    try expect_statement(&worker.queue, parent, .ok, "sqlite.slot.4");
    worker.entropy.context = null;
    try db.exec_traced(4, &.{}, context);
    try testing.expectEqual(2, trace.dropped(&worker));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    if (options.metrics) {
        try testing.expectEqual(8, metrics.get(&registry, .sql_queries));
        try testing.expectEqual(4, metrics.get(&registry, .sql_query_errors));
    }
}

/// No sockets are needed to exercise the pool's real asynchronous waiting path.
fn waiting_db(scheduler: *support.timer.Scheduler, registry: *metrics.Registry) !sql.Db {
    var db = try sql.Db.init(testing.allocator, .{
        .user = "test",
        .database = "test",
        .allow_plaintext = true,
        .wait_capacity = 2,
    });
    db.started = true;
    db.scheduler = scheduler;
    db.io = testing.io;
    db.diagnostics.metrics = registry;
    return db;
}

test "sql trace: queue cancellation and acquisition timeout finish before callback reuse" {
    var slots: [4]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var next: u8 = 11;
    var worker = tracing(&slots, &storage, &next);
    const first_parent = try trace.start(&worker, .{ .name = "first", .start_ns = 10 });
    const second_parent = try trace.start(&worker, .{ .name = "second", .start_ns = 20 });
    var registry = metrics.Registry{};
    var scheduler = try support.timer.Scheduler.init(testing.io);
    defer scheduler.deinit();
    var db = try waiting_db(&scheduler, &registry);
    defer db.deinit();
    var a = Capture{ .queue = &worker.queue };
    var b = Capture{ .queue = &worker.queue };
    var first = make_query(&a, first_parent);
    var second = make_query(&b, second_parent);
    b.reuse = &second;
    defer db.stop();
    const allocator = db.allocator;
    db.allocator = testing.failing_allocator;
    defer db.allocator = allocator;

    try db.query(&first);
    try db.query(&second);
    try testing.expectError(error.QueryAlreadyActive, db.query(&first));
    if (options.metrics) try testing.expectEqual(2, registry.get(.sql_waiting));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try db.cancel(&second);
    if (options.metrics) try testing.expectEqual(1, registry.get(.sql_waiting));
    try testing.expectEqual(error.Canceled, b.failure.?);
    try testing.expectEqual(1, b.pending);
    try testing.expectEqual(1, b.calls);
    try testing.expect(second.trace_parent == null);
    db.pool.dispatch(first.deadline_ms);
    try testing.expectEqual(error.AcquireTimeout, a.failure.?);
    try testing.expectEqual(2, a.pending);
    try testing.expectEqual(1, a.calls);
    try expect_statement(&worker.queue, second_parent, .failed, "lookup");
    try expect_statement(&worker.queue, first_parent, .failed, "lookup");
    try testing.expectEqual(0, trace.dropped(&worker));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    if (options.metrics) {
        try testing.expectEqual(2, metrics.get(&registry, .sql_queries));
        try testing.expectEqual(2, metrics.get(&registry, .sql_query_errors));
        const pool = metrics.diagnostics(&registry, .sql);
        try testing.expectEqual(8, pool.capacity);
        try testing.expectEqual(0, pool.active);
    }
    trace.end(first_parent, 40);
    trace.end(second_parent, 40);
}

test "sql trace: synchronous rejection closes the span and leaves the query reusable" {
    var slots: [2]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var next: u8 = 51;
    var worker = tracing(&slots, &storage, &next);
    const parent = try trace.start(&worker, .{ .name = "request", .start_ns = 10 });
    var registry = metrics.Registry{};
    var scheduler = try support.timer.Scheduler.init(testing.io);
    defer scheduler.deinit();
    var db = try waiting_db(&scheduler, &registry);
    defer db.deinit();
    var result = Capture{ .queue = &worker.queue };
    var query = make_query(&result, parent);
    defer db.stop();
    query.deadline_ms = scheduler.current_time_ms();
    try testing.expectError(error.QueryTimeout, db.query(&query));
    try expect_statement(&worker.queue, parent, .failed, "lookup");
    query.deadline_ms = 0;
    try db.pool.mark_ready(0);
    // A ready pool slot paired with a dormant transport rejects at assignment.
    try testing.expectError(error.ConnectionBusy, db.query(&query));
    try expect_statement(&worker.queue, parent, .failed, "lookup");
    try testing.expectEqual(0, result.calls);
    try testing.expectEqual(0, trace.dropped(&worker));
    trace.end(parent, 20);
}

test "sql trace: entropy failure does not change SQL admission or cancellation" {
    var slots: [2]trace.Slot = @splat(.{});
    var storage: [2]trace.Span = undefined;
    var next: u8 = 51;
    var worker = tracing(&slots, &storage, &next);
    const parent = try trace.start(&worker, .{ .name = "request", .start_ns = 10 });
    var registry = metrics.Registry{};
    var scheduler = try support.timer.Scheduler.init(testing.io);
    defer scheduler.deinit();
    var db = try waiting_db(&scheduler, &registry);
    defer db.deinit();
    var result = Capture{ .queue = &worker.queue };
    var query = make_query(&result, parent);
    defer db.stop();
    worker.entropy.context = null;
    try db.query(&query);
    try db.cancel(&query);
    try testing.expectEqual(error.Canceled, result.failure.?);
    try testing.expectEqual(1, result.calls);
    try testing.expectEqual(1, trace.dropped(&worker));
    try testing.expectEqual(0, trace.pending(&worker.queue));
    trace.end(parent, 20);
}

/// Old diagnostics continue to describe executed statements, excluding waits.
const Legacy = struct {
    begins: usize = 0,
    ends: usize = 0,
    errors: usize = 0,
};

fn observe(context: *anyopaque, event: sql.TraceEvent) void {
    const legacy: *Legacy = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, event.statement_name, "lookup")) return;
    switch (event.phase) {
        .begin => legacy.begins += 1,
        .end => legacy.ends += 1,
    }
    if (event.failure != null) legacy.errors += 1;
}

test "sql trace: PostgreSQL concurrent prepared queries end in reverse order" {
    var slots: [4]trace.Slot = @splat(.{});
    var storage: [4]trace.Span = undefined;
    var next: u8 = 1;
    var worker = tracing(&slots, &storage, &next);
    const first_parent = try trace.start(&worker, .{ .name = "first", .start_ns = 1 });
    const second_parent = try trace.start(&worker, .{ .name = "second", .start_ns = 2 });
    var registry = metrics.Registry{};
    var legacy = Legacy{};
    var lock_result = fixture.QueryCapture{};
    var lock = fixture.request(
        "SELECT 1 FROM pg_advisory_lock(pg_backend_pid(), 42)",
        &lock_result,
    );
    var first_result = fixture.QueryCapture{};
    var second_result = fixture.QueryCapture{};
    const operation =
        "SELECT 7 / $2::int4 FROM pg_advisory_xact_lock($1::int4, 42) /* private SQL */";
    var first = fixture.request(operation, &first_result);
    var second = fixture.request(operation, &second_result);
    var first_params: [2]sql.Param = undefined;
    var second_params: [2]sql.Param = undefined;

    // Session close also releases the barrier on every error path. Keep all
    // inputs and callback storage alive through the final drain.
    var live = try fixture.LiveDb.init();
    defer live.deinit();
    live.db.diagnostics = .{
        .trace = observe,
        .trace_context = &legacy,
        .metrics = &registry,
    };
    try live.start();
    const control = try live.db.acquire();
    const pid: i32 = @intCast(live.db.connections[control.index].backend_pid);
    lock.deadline_ms = live.scheduler.current_time_ms() + 5000;
    try live.db.query_on(control, &lock);
    try live.wait(&lock_result);
    if (lock_result.failure) |failure| return failure;
    first_params[0] = .{ .value = .{ .int4 = pid } };
    first_params[1] = .{ .value = .{ .int4 = 1 } };
    second_params[0] = .{ .value = .{ .int4 = -pid } };
    second_params[1] = .{ .value = .{ .int4 = 1 } };
    first.statement.name = "lookup";
    first.params = &first_params;
    first.trace_parent = first_parent;
    first.deadline_ms = live.scheduler.current_time_ms() + 5000;
    second.statement.name = "lookup";
    second.params = &second_params;
    second.trace_parent = second_parent;
    second.deadline_ms = first.deadline_ms;
    const allocator = live.db.allocator;
    live.db.allocator = testing.failing_allocator;
    defer live.db.allocator = allocator;
    try live.db.query(&first);
    try live.db.query(&second);
    if (options.metrics) {
        try testing.expectEqual(3, metrics.diagnostics(&registry, .sql).active);
    }
    try live.wait(&second_result);
    if (second_result.failure) |failure| return failure;
    try testing.expectEqual(0, first_result.calls);
    try expect_statement(&worker.queue, second_parent, .ok, "lookup");

    lock_result = .{};
    lock = fixture.request("SELECT 1 FROM pg_advisory_unlock_all()", &lock_result);
    lock.deadline_ms = live.scheduler.current_time_ms() + 5000;
    try live.db.query_on(control, &lock);
    try live.wait(&lock_result);
    if (lock_result.failure) |failure| return failure;
    try live.db.release(control);
    try live.wait(&first_result);
    if (first_result.failure) |failure| return failure;
    try expect_statement(&worker.queue, first_parent, .ok, "lookup");

    first_result = .{};
    first_params[1] = .{ .value = .{ .int4 = 0 } };
    first.deadline_ms = live.scheduler.current_time_ms() + 5000;
    try live.db.query(&first);
    try live.wait(&first_result);
    try testing.expectEqual(error.ServerError, first_result.failure.?);
    try expect_statement(&worker.queue, first_parent, .failed, "lookup");
    try testing.expectEqual(3, legacy.begins);
    try testing.expectEqual(3, legacy.ends);
    try testing.expectEqual(1, legacy.errors);
    try testing.expectEqual(0, trace.pending(&worker.queue));
    try testing.expectEqual(0, trace.dropped(&worker));
    if (options.metrics) {
        try testing.expectEqual(5, metrics.get(&registry, .sql_queries));
        try testing.expectEqual(1, metrics.get(&registry, .sql_query_errors));
        try testing.expectEqual(0, metrics.diagnostics(&registry, .sql).active);
    }
    trace.end(first_parent, 30);
    trace.end(second_parent, 30);
}

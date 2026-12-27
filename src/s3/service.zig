//! One service and one in-flight connection per worker. The transport owns
//! all socket completions until on_released, including on cancellation.
const std = @import("std");
const xev = @import("xev");
const modules = @import("../modules/service.zig");
const Loop = @import("../core/loop.zig").Loop;
const timers = @import("../core/timer.zig");
const TimerNode = @import("../core/timer_wheel.zig").TimerNode;
const tls = @import("../crypto/tls_client.zig");
const client = @import("../client/client.zig");
const retry_after_ms = @import("../client/retry_after.zig").retry_after_ms;
const clock = @import("../observability/clock.zig");
const diagnostics = @import("../observability/operations.zig");
const metrics = @import("../observability/metrics.zig");
const metrics_enabled = @import("module_options").metrics;
const configuration = @import("config.zig");
const request = @import("request.zig");
const response = @import("response.zig");
const policy = @import("policy.zig");
const signing = @import("signing.zig");

/// Called once on the owning worker after all HTTP completions have drained.
pub const Callback = *const fn (context: *anyopaque, result: response.Result) void;

/// Bind to the current request's parent span without transmitting trace headers.
pub const Completion = struct {
    context: *anyopaque,
    callback: Callback,
    diagnostics: diagnostics.Binding = .{},
};

pub const StartError = request.Error || error{ NotRunning, Busy, ConnectFailed, TlsFailed, DeadlineExceeded };

/// Request fields are immutable. Only progress and the current attempt change.
const Pending = struct {
    input: request.Request,
    completion: Completion,
    activity: diagnostics.Activity,
    start_ns: u64,
    deadline_ms: u64,
    attempts: u8 = 0,
    canceled: bool = false,
    consumed: bool = false,
    producer: ?client.BodySource = null,
    stream_error: ?policy.Failure = null,
    delivered: u64 = 0,
    sent: u64 = 0,
    received: u64 = 0,
    retry_ms: ?u64 = null,
    result: response.Result = undefined,
};

/// Keep at a stable address from registration until the worker has drained.
pub const S3 = struct {
    config: configuration.Config,
    connection: client.ClientConnection = .{},
    signed: signing.Storage = .{},
    output: response.Storage = .{},
    tls_context: ?tls.ClientContext = null,
    loop: *xev.Loop = undefined,
    io: std.Io = undefined,
    scheduler: *timers.Scheduler = undefined,
    timer: TimerNode = .{},
    retry_waiter: timers.FailureWaiter = .{},
    pending: ?Pending = null,
    stopping: bool = false,
};

/// Registers a single worker owner with the App lifecycle.
pub fn hooks(service: *S3) modules.ServiceHooks {
    return .{ .name = "s3", .context = service, .start = on_start, .stop = on_stop, .deinit = on_deinit };
}

fn on_start(context: *anyopaque, worker: *const modules.WorkerContext) modules.ServiceError!void {
    const service: *S3 = @ptrCast(@alignCast(context));
    if (service.tls_context != null) return error.ServiceAlreadyStarted;
    configuration.validate_config(service.config) catch return error.InvalidConfiguration;
    service.scheduler = @ptrCast(@alignCast(worker.scheduler orelse return error.InvalidConfiguration));
    const loop: *Loop = @ptrCast(@alignCast(worker.loop));
    var trust = tls.ClientContext.init(.{ .ca_path = service.config.ca_path, .verify = true }) catch return error.TlsFailed;
    errdefer trust.deinit();
    service.connection.timer = xev.Timer.init() catch return error.Unexpected;
    service.tls_context = trust;
    service.io = worker.io;
    service.loop = loop.get_xev_loop();
    service.stopping = false;
}

fn on_stop(context: *anyopaque, _: *const modules.WorkerContext) void {
    const service: *S3 = @ptrCast(@alignCast(context));
    service.stopping = true;
    _ = cancel(service);
}

fn on_deinit(context: *anyopaque) void {
    const service: *S3 = @ptrCast(@alignCast(context));
    std.debug.assert(service.pending == null and !service.connection.is_active());
    if (service.tls_context) |*trust| {
        service.connection.timer.deinit();
        trust.deinit();
    }
    service.tls_context = null;
    std.crypto.secureZero(u8, std.mem.asBytes(&service.output));
}

/// Errors returned here never invoke the callback. Once accepted, even an
/// operation canceled during shutdown delivers one terminal outcome.
pub fn submit(service: *S3, input: request.Request, completion: Completion) StartError!void {
    if (service.stopping or service.tls_context == null) return error.NotRunning;
    if (service.pending != null) return error.Busy;
    const start_ns = clock.monotonic_ns(service.io);
    const unix_ns = clock.unix_ns(service.io);
    const wire = try request.prepare(&service.signed, service.config, input, unix_ns / std.time.ns_per_s);
    service.pending = .{
        .input = input,
        .completion = completion,
        .start_ns = start_ns,
        .deadline_ms = start_ns / std.time.ns_per_ms +| service.config.retry.deadline_ms,
        .activity = diagnostics.begin(completion.diagnostics, operation_tag(input), unix_ns),
    };
    errdefer {
        close_activity(service, .failed, 0);
        service.pending = null;
    }
    if (metrics_enabled) {
        if (completion.diagnostics.metrics) |registry| metrics.set_pool(registry, .s3, 1, 1);
    }
    try start_attempt(service, wire);
}

/// A canceled retry has no outstanding I/O and completes synchronously.
pub fn cancel(service: *S3) bool {
    const pending = &(service.pending orelse return false);
    if (pending.canceled) return false;
    pending.canceled = true;
    if (service.connection.is_active()) {
        service.connection.cancel();
    } else {
        _ = service.scheduler.unwatch_failure(&service.retry_waiter);
        _ = service.scheduler.cancel(&service.timer);
        finish_after_response(service, error.Canceled);
    }
    return true;
}

fn remaining_ms(service: *const S3) u32 {
    const remaining = service.pending.?.deadline_ms -| service.scheduler.current_time_ms();
    return @intCast(@min(remaining, std.math.maxInt(u32)));
}

fn start_attempt(service: *S3, wire: client.Request) StartError!void {
    errdefer clear_signed(service);
    const pending = &service.pending.?;
    const config = service.config;
    const remaining = remaining_ms(service);
    if (remaining == 0) return error.DeadlineExceeded;
    pending.attempts += 1;
    pending.retry_ms = null;
    var outgoing = wire;
    if (metrics_enabled) outgoing.metrics = pending.activity.metrics;
    if (wire.source) |source| {
        pending.producer = source;
        outgoing.source = .{ .length = source.length, .context = service, .read = read_source };
    }
    const sink: ?client.BodySink = switch (pending.input) {
        .get_object => |get| .{ .context = service, .write = write_sink, .limit = switch (get.destination) {
            .buffer => |buffer| buffer.len,
            .sink => |sink| sink.limit,
        } },
        else => null,
    };
    service.connection.start(.{
        .loop = service.loop,
        .io = service.io,
        .request = outgoing,
        .options = .{
            .port = config.endpoint.port,
            .tls = .{ .ca_path = config.ca_path, .verify = true },
            .connect_timeout_ms = config.connect_timeout_ms,
            .read_timeout_ms = config.request_timeout_ms,
            .total_timeout_ms = remaining,
            .sink = sink,
        },
        .ssl_ctx = service.tls_context.?.ctx,
        .context = service,
        .callback = on_fetch,
        .release_callback = on_released,
        .release_context = service,
        .slot_index = 0,
    }) catch |err| switch (err) {
        error.HeadTooLarge => return error.BufferTooSmall,
        error.SslAllocationFailed, error.BioAllocationFailed, error.SniConfigurationFailed, error.AlpnConfigurationFailed, error.HostnameVerificationFailed, error.TlsUnavailable, error.AuthorityMismatch, error.ServerNameEmpty, error.ServerNameTooLong => return error.TlsFailed,
        else => return error.ConnectFailed,
    };
}

fn clear_signed(service: *S3) void {
    signing.clear(&service.signed);
    std.crypto.secureZero(u8, &service.connection.request_head);
}

fn read_source(context: *anyopaque, target: []u8) error{SourceFailed}!usize {
    const service: *S3 = @ptrCast(@alignCast(context));
    const pending = &service.pending.?;
    pending.consumed = true;
    const source = pending.producer.?;
    errdefer pending.stream_error = error.SourceFailed;
    const count = try source.read(source.context, target);
    if (count == 0 or count > target.len) return error.SourceFailed;
    return count;
}

fn write_sink(context: *anyopaque, bytes: []const u8) error{SinkFailed}!void {
    const service: *S3 = @ptrCast(@alignCast(context));
    const pending = &service.pending.?;
    pending.consumed = true;
    errdefer pending.stream_error = error.SinkFailed;
    switch (pending.input.get_object.destination) {
        .buffer => |buffer| {
            const offset: usize = @intCast(pending.delivered);
            if (bytes.len > buffer.len - offset) return error.SinkFailed;
            @memcpy(buffer[offset..][0..bytes.len], bytes);
        },
        .sink => |sink| try sink.write(sink.context, bytes),
    }
    pending.delivered += bytes.len;
}

fn transport_failure(kind: client.FailureKind) policy.Failure {
    return switch (kind) {
        .connect => error.ConnectFailed,
        .tls => error.TlsFailed,
        .timeout => error.Timeout,
        .closed => error.Closed,
        .capacity => error.BufferTooSmall,
        .protocol => error.InvalidResponse,
    };
}

fn on_fetch(context: *anyopaque, outcome: client.FetchOutcome) void {
    const service: *S3 = @ptrCast(@alignCast(context));
    const pending = &service.pending.?;
    const parser = &service.connection.parser;
    pending.sent +|= service.connection.body_sent;
    pending.received +|= parser.drained_length +| parser.body_length;
    const headers = parser.headers[0..parser.header_count];
    if (!pending.canceled and outcome == .response) {
        pending.result = response.parse(&service.output, service.config, pending.input, outcome.response);
    } else {
        const reason: policy.Failure = if (pending.canceled)
            error.Canceled
        else
            pending.stream_error orelse transport_failure(outcome.failure.kind);
        pending.result = if (parser.head_parsed())
            response.interrupted(&service.output, service.config, parser.status, headers, reason)
        else
            .{ .outcome = .{ .failure = reason } };
    }
    if (!pending.canceled and parser.head_parsed() and pending.result.outcome == .failure) {
        pending.retry_ms = retry_after_ms(headers, clock.unix_ns(service.io) / std.time.ns_per_ms);
    }
}

/// A failure between attempts retains the last response's support information.
fn finish_after_response(service: *S3, reason: policy.Failure) void {
    const pending = &service.pending.?;
    pending.result.outcome = .{ .failure = reason };
    finish(service, pending.result);
}

fn on_released(context: *anyopaque, _: *client.ClientConnection) void {
    const service: *S3 = @ptrCast(@alignCast(context));
    const pending = &service.pending.?;
    clear_signed(service);
    if (pending.canceled or pending.result.outcome != .failure) return finish(service, pending.result);
    const remaining = remaining_ms(service);
    if (remaining == 0) return finish_after_response(service, error.DeadlineExceeded);
    if (!policy.may_retry(pending.input, pending.result.outcome.failure, pending.consumed)) return finish(service, pending.result);
    if (service.scheduler.stopping) return finish(service, pending.result);
    var random: u32 = undefined;
    service.io.random(std.mem.asBytes(&random));
    const delay = policy.retry_delay_ms(service.config.retry, pending.attempts, pending.retry_ms, random, remaining) orelse
        return finish(service, pending.result);
    if (!service.scheduler.watch_failure(&service.retry_waiter, on_driver_failure, service)) {
        return finish(service, pending.result);
    }
    service.scheduler.schedule_after(&service.timer, delay, on_retry, service);
}

/// The driver detached its waiter. Remove the parked node before the callback
/// can submit another operation using the same storage.
fn on_driver_failure(context: *anyopaque) void {
    const service: *S3 = @ptrCast(@alignCast(context));
    _ = service.scheduler.cancel(&service.timer);
    if (remaining_ms(service) == 0) return finish_after_response(service, error.DeadlineExceeded);
    finish(service, service.pending.?.result);
}

/// Re-sign on every attempt, including waits that cross UTC midnight.
fn on_retry(context: *anyopaque) void {
    const service: *S3 = @ptrCast(@alignCast(context));
    _ = service.scheduler.unwatch_failure(&service.retry_waiter);
    const pending = &service.pending.?;
    if (remaining_ms(service) == 0) return finish_after_response(service, error.DeadlineExceeded);
    const wire = request.prepare(&service.signed, service.config, pending.input, clock.unix_ns(service.io) / std.time.ns_per_s) catch
        return finish_after_response(service, error.SigningFailed);
    start_attempt(service, wire) catch |err| {
        const reason: policy.Failure = switch (err) {
            error.TlsFailed => error.TlsFailed,
            error.ConnectFailed => error.ConnectFailed,
            error.DeadlineExceeded => error.DeadlineExceeded,
            else => error.SigningFailed,
        };
        finish_after_response(service, reason);
    };
}

fn operation_tag(operation: policy.Operation) diagnostics.Operation {
    return switch (operation) {
        .get_object => .s3_get_object,
        .put_object => .s3_put_object,
        .delete_object => .s3_delete_object,
        .head_object => .s3_head_object,
        .list_objects_v2 => .s3_list_objects,
        .copy_object => .s3_copy_object,
        .create_multipart_upload => .s3_create_multipart_upload,
        .upload_part => .s3_upload_part,
        .complete_multipart_upload => .s3_complete_multipart_upload,
        .abort_multipart_upload => .s3_abort_multipart_upload,
    };
}

fn close_activity(service: *S3, outcome: diagnostics.Outcome, status: u16) void {
    const pending = &service.pending.?;
    const elapsed_ns = clock.monotonic_ns(service.io) -| pending.start_ns;
    if (metrics_enabled) {
        if (pending.activity.metrics) |registry| metrics.set_pool(registry, .s3, 0, 1);
    }
    diagnostics.finish_s3(&pending.activity, outcome, .{
        .status = status,
        .bytes_sent = pending.sent,
        .bytes_received = pending.received,
        .retries = pending.attempts -| 1,
        .elapsed_ns = elapsed_ns,
    }, clock.unix_ns(service.io));
}

fn finish(service: *S3, outcome: response.Result) void {
    const pending = &service.pending.?;
    var result = outcome;
    result.attempts = pending.attempts;
    result.bytes_sent = pending.sent;
    result.bytes_received = pending.received;
    result.delivered_bytes = pending.delivered;
    close_activity(service, if (result.outcome == .failure) .failed else .ok, result.status);
    const completion = pending.completion;
    service.pending = null;
    completion.callback(completion.context, result);
}

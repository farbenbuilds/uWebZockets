//! A short-lived loopback worker for examples that need no HTTP client.
const std = @import("std");
const uz = @import("uWebZockets");
const xev = @import("xev");
const jobs = uz.jobs;

pub const App = uz.ConfiguredAppWithTimeout(1, 1024, 4096, 0);

/// Submit once on the owning loop after every registered service is ready.
const Submit = *const fn (context: *anyopaque, queue: *jobs.Jobs) SubmitError!void;
pub const SubmitError = jobs.Error || error{DuplicateJob};
const RunError = xev.Timer.RunError || SubmitError || error{DeadlineExceeded};

const Driver = struct {
    app: *App,
    queue: *jobs.Jobs,
    context: *anyopaque,
    submit: ?Submit,
    timer: xev.Timer,
    deadline_ns: i96,
    failure: ?RunError = null,

    fn tick(
        data: ?*Driver,
        loop: *xev.Loop,
        completion: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const self = data.?;
        if (self.app.shutting_down) return .disarm;
        result catch |err| return self.fail(err);
        if (std.Io.Clock.now(.awake, self.app.io).nanoseconds >= self.deadline_ns) {
            return self.fail(error.DeadlineExceeded);
        }
        if (self.submit) |submit| {
            if (self.app.service_readiness() == null) {
                self.submit = null;
                submit(self.context, self.queue) catch |err| return self.fail(err);
            }
        }
        self.timer.run(loop, completion, 10, Driver, self, tick);
        return .disarm;
    }

    fn fail(self: *Driver, err: RunError) xev.CallbackAction {
        self.failure = err;
        self.app.request_shutdown();
        return .disarm;
    }
};

/// The handler requests graceful shutdown. The timer also bounds a stalled demo.
pub fn run(app: *App, queue: *jobs.Jobs, context: *anyopaque, submit: ?Submit) !void {
    try app.provide(queue.hooks());
    try app.listen("127.0.0.1", 0);
    var driver = Driver{
        .app = app,
        .queue = queue,
        .context = context,
        .submit = submit,
        .timer = try xev.Timer.init(),
        .deadline_ns = std.Io.Clock.now(.awake, app.io).nanoseconds + 10 * std.time.ns_per_s,
    };
    defer driver.timer.deinit();
    var completion: xev.Completion = .{};
    driver.timer.run(app.loop.get_xev_loop(), &completion, 10, Driver, &driver, Driver.tick);
    app.run() catch |err| {
        // If startup rollback also hit an I/O error, drain before this stack frame expires.
        app.deinit();
        return err;
    };
    if (driver.failure) |err| return err;
    if (queue.last_error) |err| return err;
}

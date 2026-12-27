//! Durable, bounded worker queues on the application's SQL database.
const types = @import("types.zig");

pub const Enqueue = types.Enqueue;

pub const Error = types.Error;
pub const max_kind_bytes = types.max_kind_bytes;
pub const max_payload_bytes = types.max_payload_bytes;
pub const max_key_bytes = types.max_key_bytes;
pub const max_concurrency = types.max_concurrency;
pub const max_handlers = types.max_handlers;
pub const max_schedules = types.max_schedules;
pub const Lease = types.Lease;
pub const Job = types.Job;
pub const Fields = types.Fields;
pub const Schedule = types.Schedule;
pub const Overlap = types.Overlap;
pub const Missed = types.Missed;
pub const Tick = types.Tick;
pub const Reason = types.Reason;
pub const Disposition = types.Disposition;
pub const Claim = types.Claim;
pub const Renew = types.Renew;
pub const Finish = types.Finish;
pub const Action = types.Action;
pub const Stats = types.Stats;
pub const Recovery = types.Recovery;
pub const Cursor = types.Cursor;
pub const Scheduled = types.Scheduled;
pub const Outcome = types.Outcome;
pub const Callback = types.Callback;

pub const RetryPolicy = @import("policy.zig").RetryPolicy;
pub const due = @import("policy.zig").due;

const execution = @import("execution.zig");
pub const JobContext = execution.JobContext;
pub const JobHandler = execution.JobHandler;
pub const Handler = execution.Handler;
pub const HandlerError = execution.HandlerError;
pub const Completion = execution.Completion;
pub const Resolution = execution.Resolution;
pub const Pending = execution.Pending;
pub const CancelCallback = execution.CancelCallback;
pub const Result = execution.Result;

pub const Config = @import("config.zig").Config;

pub const postgres = @import("postgres.zig");
pub const sqlite = if (@import("module_options").sqlite) @import("sqlite.zig") else struct {};

const service = @import("service.zig");
pub const Jobs = service.Jobs;
pub const State = service.State;
pub const EnqueueOperation = service.EnqueueOperation;
pub const EnqueueCallback = service.EnqueueCallback;
pub const Backend = @import("backend.zig").Backend;
pub const Transaction = @import("backend.zig").Transaction;

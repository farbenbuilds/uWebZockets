# Durable jobs

`uz.jobs` delivers work **at least once** using the application's SQL database.
The delivery guarantee is bounded by the configured attempt limit. If a worker
applies an effect and loses its acknowledgement, another attempt can repeat
that effect. Make handlers idempotent. For example, insert a receipt under a
unique order ID or send that ID to a provider that deduplicates requests.

Enable `-Dsql=true -Djobs=true` on native builds. For SQLite also enable
`-Dsqlite=true`. Package consumers pass `.sql = true, .jobs = true` and
optionally `.sqlite = true` to `b.dependency`. The queue is Zig-only.
[ADR 0021](adr/0021-durable-jobs.md) records the ownership and delivery decisions.

## Try it

```sh
zig build jobs-examples -Dsql=true -Djobs=true -Dsqlite=true
zig build jobs_sqlite -Dsql=true -Djobs=true -Dsqlite=true
zig build jobs_scheduled -Dsql=true -Djobs=true -Dsqlite=true
sh scripts/test_sql.sh -Djobs=true -Dtrace=true -Dtest-filter=jobs --summary all
```

The [SQLite example](../examples/jobs_sqlite.zig) commits an order and its
receipt job together. The [interval example](../examples/jobs_scheduled.zig)
refreshes a summary twice. They use separate in-memory databases, listen
temporarily on loopback and stop by themselves. Choose a file path for
persistence across SQLite restarts.

The last command uses Docker and OpenSSL to start a disposable PostgreSQL
server and run two examples over verified TLS. The [detached worker](../examples/jobs_postgres.zig)
enqueues a catalog revision. The [order worker](../examples/jobs_postgres_transaction.zig)
inserts two orders, reads and updates one, and deletes the draft. It enqueues
a receipt on the same `Tx`. A duplicate key triggers rollback on the trial.
The next transaction commits a different order and receipt. A fresh connection
checks that only the committed order and completed receipt remain.

For direct runs, use `zig build jobs_postgres -Dsql=true -Djobs=true` or
`zig build jobs_postgres_transaction -Dsql=true -Djobs=true`. Supply
`PGDATABASE`, `PGUSER`, `PGPASSWORD`, `PGHOST`, `PGPORT`, `PGSSLROOTCERT`
and `PGSSLSERVERNAME` in the environment. Give each example its own empty
database with schema privileges. Each owns its migration history and can
claim any eligible row. Plaintext requires `UWZ_SQL_ALLOW_PLAINTEXT=1`
and is restricted to `127.0.0.1`.

## Register a worker

Use one stable `Jobs` value per worker and a positive `owner` ID. Give each
worker its own store, operation slots and handler contexts. Keep the store,
database, handler and schedule slices, and all referenced bytes alive through
App deinitialization. Start SQL before jobs. Register services before binding
a listener. The application must run the worker event loop.

For PostgreSQL, append `jobs.postgres.migration(id)` to the application's
ordered `uz.sql` migration list. Pick a new ID above the last applied ID.
Supply the **whole** list, including earlier migrations, to `MigrationService`.
For a fresh database, with `database` an initialized `uz.sql.Sql` and
`handlers` a stable array of `uz.jobs.Handler` values, registration looks like this.

```zig
const jobs = uz.jobs;
const schema = [_]uz.sql.migrate.Migration{jobs.postgres.migration(1)};
var migrations = try uz.sql.MigrationService.init(&database.db, &schema, .{});
var store = jobs.postgres.Store{ .db = &database.db };
var queue = try jobs.Jobs.init(.{ .postgres = &store }, .{
    .owner = 1,
    .handlers = &handlers,
    .migrations = &migrations,
    .concurrency = 2,
});
try app.provide(database.hooks());
try app.provide(migrations.hooks());
try app.provide(queue.hooks());
```

If migrations run separately, omit the migration hook and `.migrations`.
Startup waits for SQL and any registered migration barrier, then checks
the queue and schedule columns without scanning stored jobs. The startup
deadline includes the database reply.

Use a UTF-8 SQLite database with a zero busy timeout. The migration checks
text lengths in bytes, so `Store.prepare` rejects UTF-16 databases.
Run `uz.sql.migrate_sqlite.run` with `jobs.sqlite.migration(id)` in the
application history. Reserve `jobs.sqlite.statement_count` contiguous
empty slots, call `jobs.sqlite.Store.prepare(&db, first_slot)`, then `db.seal()`.
Pass `.{ .sqlite = &store }` to `Jobs.init`. Register the queue hooks and keep
the connection open until the App drains. Prepared operations execute inline.
SQLite uses `BEGIN IMMEDIATE` for claims. A competing writer yields a bounded
failure. Avoid holding a transaction or row cursor across event-loop turns.
File I/O and large queries can still stall a worker.

## Enqueue and commit

```zig
const job = uz.jobs.Enqueue{
    .kind = "receipt",
    .payload = "order-7",
    .idempotency_key = "order-7",
    .max_attempts = 3,
};
try queue.enqueue(&operation, .{ .postgres = &tx }, job, context, on_insert);
```

- Use a caller-owned `uz.jobs.EnqueueOperation = .{}` for each outstanding
  submission. The callback has type `fn (*anyopaque, uz.jobs.Error!bool) void`.
  An immediate submission error invokes no callback. Accepted work completes
  once on its worker, possibly inline. The operation and borrowed job bytes
  must stay valid until callback entry. The callback may reuse the operation.
- A `true` result means a row was inserted. For `enqueue` the caller still
  owns the transaction and must commit or roll back. On PostgreSQL, wait for
  the callback before using the pinned `Tx` again. On SQLite pass
  `.{ .sqlite = &db }` after starting a transaction on that connection.
  Both stores reject mismatched transactions.
- `queue.enqueue_detached(&operation, job, context, on_insert)` inserts
  independently. PostgreSQL uses the pool. SQLite rejects detached work
  during a transaction on its connection.
- A nonempty key is unique across the entire queue. A conflict returns
  `false` and leaves the original row unchanged, including after completion
  or failure. This prevents duplicate insertions. Execution can still repeat.
  Retain terminal rows for as long as their keys must prevent resubmission.
  A lost database reply can leave an insertion's outcome unknown.
- `run_at_ms` is an absolute Unix time in milliseconds. Zero means immediately.
  Payloads are binary. Names and keys are UTF-8 without NUL bytes.

## Execution and storage

Every worker sharing the tables must register the same job kinds. A missing
handler sends the job to `dead` with reason `unknown_kind`. Register a
`Handler` with `kind`, an explicit `context` pointer and a `run` function of
type `JobHandler`. It runs cooperatively on the worker loop.

`JobContext` exposes `io`, slot `index`, job `id`, `kind`, `payload`,
`idempotency_key`, `attempt`, `max_attempts`, the absolute `.awake` deadline
`deadline_ms`, a completion token and an optional execution span. Retain a
copy of `job.completion` for asynchronous work. The context pointer is
call-scoped. Job bytes remain borrowed until completion or cancellation.

| Handler result | Durable consequence |
| --- | --- |
| `.completed` | Acknowledge the current lease and mark the row completed. |
| `.retry` or `error.Failed` | Record `handler` and retry with backoff, or mark dead at the limit. |
| `.dead` | End the job immediately with reason `handler`. |
| `.{ .pending = .{ .context = ptr, .cancel = callback } }` | Keep the lease alive while the application finishes asynchronously. |

Call `completion.finish(.completed)`, `.finish(.retry)` or `.finish(.dead)`
on the owning loop. The first accepted completion wins. Repeated, expired or
recycled tokens return `error.StaleCompletion`. Check `completion.is_canceled()`
before starting more work. Keep `Pending.context` alive until `finish` succeeds
or the cancellation callback returns. A deadline can pass before the next wheel
tick, so a stale result or an observed cancellation may precede the callback.
Stop using borrowed bytes before that callback returns. Never use a token after
its service storage goes away.
Handlers must yield promptly so timers, renewals and shutdown can progress.

Claims select due rows by `run_at` and `id`. PostgreSQL uses
`FOR UPDATE SKIP LOCKED`. When the pool is saturated, a claim returns
`Busy` and the worker polls again without joining the connection wait queue.
Each free slot claims one row, increments `attempts`
and copies it before returning the SQL result. Renewals and settlements
require the row ID, owner, attempt, leased state and an unexpired lease.
Durable timestamps use database time. Local timeouts use a monotonic clock.
Expired leases return to the queue or become dead at the limit. A handler
timeout records `timeout`. Each claim consumes one attempt, including when
a crash or shutdown interrupts it.

| Limit or setting | Value |
| --- | --- |
| Kind and schedule name | 1–64 bytes each |
| Payload | 0–4,096 bytes |
| Optional idempotency key | 1–128 bytes |
| Concurrent slots | 1–8 per worker, default 1 |
| Registrations | 1–32 handlers and up to 32 schedules |
| Attempts per job | 1–255, default 3 |
| Retry delay | 1 s initially, doubled after each failure up to 60 s by default |
| Lease and heartbeat | 30 s and 10 s by default. Heartbeat must be at least 5 ms and at most half the lease. |
| Handler and startup deadlines | 60 s and 30 s by default |
| Claim and schedule polling | 100 ms by default |
| Recovery and metric sampling | Each defaults to 1 s. Recovery handles at most eight rows per pass. SQLite also caps the batch at one row per 1,000 VM steps of configured budget. |

The [PostgreSQL](../src/jobs/postgres.sql) and [SQLite](../src/jobs/sqlite.sql)
migrations create `uwz_jobs` and `uwz_job_schedules`. Inspect `state = 'dead'`
for exhausted jobs. The application owns retention and any manual replay.
A replay needs its own duplicate-effect policy. Only fixed reasons enter
`last_error`. Protect stored payloads and credentials independently.
SQLite can accept invalid UTF-8 from external imports. A claim that finds
malformed row data moves it to `dead` with `invalid_row` and returns
`.quarantined`. Storage failures still roll back the claim.

The default SQL limits support the worker. `Store.validate` checks PostgreSQL
wire limits before startup. SQLite preparation requires room for a 4,608-byte
record, 15 columns, six parameters and eight rows. Allow additional headroom
for the application's migration history. Job slots use fixed Zig storage.
The [SQL allocation boundaries](adr/0013-worker-local-sql.md) still apply
to SQLite's C heap and PostgreSQL TLS.

## Intervals

```zig
const refresh = uz.jobs.Schedule{
    .name = "hourly_summary",
    .job = .{ .kind = "refresh" },
    .first_run_at_ms = 0,
    .interval_ms = 3_600_000,
    .overlap = .skip,
    .missed = .coalesce,
};
```

Set `.schedules` to a stable slice and register each schedule's job kind.
Every producer for the same name must use identical settings. A schedule
owns its run time and unique `(schedule_name, scheduled_at)` pair, so leave
the job's `run_at_ms` at zero and its idempotency key null. The store advances
the saved next time and inserts or skips an occurrence atomically. A competing
scheduler that read an older cursor loses the update.

| Required policy | Behavior |
| --- | --- |
| Overlap `.skip` | Advance without inserting while an earlier occurrence is queued or leased. |
| Overlap `.queue` | Insert each occurrence. An earlier retry blocks later claims of that schedule. |
| Overlap `.replace` | Cancel older active rows and fence their leases. A running handler detects loss on renewal or settlement. Already applied effects remain. |
| Missed `.skip` | If a full interval or more was missed, drop the backlog and advance to the next future tick. |
| Missed `.coalesce` | Insert only the latest due occurrence. |
| Missed `.catch_up` | Replay one due interval per decision, starting from the saved cursor. Choose a realistic first time to avoid replaying from 1970. |

## Shutdown and diagnostics

A graceful shutdown stops new claims, schedules and enqueue admission.
Running handlers can finish until the release cutoff. The worker reserves
the lesser of `release_reserve_ms` (100 ms by default) and half the remaining
grace to cancel pending handlers and release leases before SQL stops.
A zero grace period, failed timer, unreachable database or expired deadline
can leave a lease for recovery. A terminal timer failure wakes the application
to stop services and drain the SQL pool. `Jobs.last_error` retains a bounded category.

[Metrics](metrics.md) count admissions, claims, completions, failures, retries,
dead letters and expired leases. Pool occupancy is local. Queue depth includes
delayed rows. Oldest age measures time since the oldest queued row was
created. SQLite maintains `uwz_job_depth` through triggers in the writer's
transaction. It also indexes the first active job of each schedule. Preserve
these triggers and indexes when maintaining the queue. Job IDs are immutable.
For manual imports use `INSERT`, `UPDATE` or `ON CONFLICT DO UPDATE` without
changing existing IDs or reusing deleted IDs. SQLite's `INSERT OR REPLACE`
can skip delete triggers and leave the depth or schedule index out of sync.
The scheduler's `.replace` policy uses explicit updates. PostgreSQL
counts visible queued rows on each sample, so tune `sample_ms` for the backlog.
[Tracing](tracing.md) records `job.enqueue` and `job.execute` without
including the kind, payload, key or SQL parameters. The enqueue metric counts
successful inserts even if a caller later rolls the transaction back.

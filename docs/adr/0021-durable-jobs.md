# 0021. Durable jobs on the worker's SQL database

Implemented in the 2.11.0 candidate on 2026-12-27.

## Context

An application that commits an order must be able to commit its follow-up
work in the same transaction. A crash can occur between making an external
change and recording completion. A shutdown may have to release several
active leases while the SQL owner is still serving requests.

## Decision

Enable [jobs](../jobs.md) on native builds with `-Djobs=true -Dsql=true`.
Use [the existing SQL pool, prepared SQLite statements and migration
history](0013-worker-local-sql.md). Keep the module outside the C ABI and
the core import graph. The application's worker owns its queue, handlers,
operation storage and one timer node. There is no broker or background thread.

Deliver at least once within the configured attempt budget. The database
atomically claims one due row for each available slot. PostgreSQL skips
locked candidates and SQLite serializes writers with `BEGIN IMMEDIATE`.
A lease has a row ID, positive owner and monotonically increasing attempt.
Require all three, leased state and a live expiry on every renewal or
settlement. The database clock governs leases. A local monotonic deadline
bounds handler execution. Generation-checked completion tokens prevent a
late callback from changing a recycled slot.

The unique enqueue key suppresses duplicate rows. Only the application
can make external effects idempotent. Persist terminal states and bounded
reason codes. Retention belongs to the application, since removing a row
also removes its duplicate-insertion protection.

Persist interval cursors separately from the queue. Compare and advance the
cursor in the same database operation that inserts, skips or supersedes an
occurrence. Require both policies explicitly. A serial queue must account
for an older delayed retry. A replacement can fence a previous lease but
cannot recall an external effect.

On SQLite, use a UTF-8 database so the schema can check text byte limits.
Triggers maintain queue depth and the first active job of each schedule in
the writer's transaction. Indexed lookups keep claims and depth samples
within the statement budget as the backlog and schedule history grow.
Recovery caps each batch according to the connection's VM step limit.

## Lifecycle and limits

Extend [service hooks](0012-worker-module-lifecycle.md) with optional
`quiesce` and `drained` callbacks. Reuse the [worker shutdown
deadline](0027-graceful-drain.md). Admission closes in reverse registration
order. The wheel and database stay available until drain finishes or the
deadline expires. Startup rollback remains immediate. If a release cannot
be confirmed, bounded lease expiry provides recovery.

Fixed slots bound the number of in-flight operations, copied job bytes and
live SQL results. The backlog lives in the database. The existing SQLite C
allocation exception and PostgreSQL TLS allocation limits remain unchanged.
Blocking application handlers or SQLite file operations can still delay the
worker. Handler cancellation requires cooperation from the application.

## Evidence

- [PostgreSQL tests](../../tests/jobs-test/postgres_tests.zig) exercise two
  claimants, locked rows, stale owners, recovery and schedule races.
- [The live App test](../../tests/jobs-test/postgres_worker_tests.zig)
  denies allocations on the supplied SQL allocator, commits a job with an
  order and checks lease release from a fresh connection.
- [SQLite tests](../../tests/jobs-test/sqlite_tests.zig) cover restart,
  transaction ownership, writer contention and failed cursor updates.
- [Worker tests](../../tests/jobs-test/service_tests.zig) cover cancellation,
  recovery, bounded concurrency and redacted instrumentation.
- [Consumer checks](../../scripts/check_jobs_feature_gates.sh) inspect
  disabled, unused and exercised builds.

# 0028. Native module composition and release checks

Accepted for the 2.13.0 implementation on 2026-12-27.

## Context

The [worker registry](0012-worker-module-lifecycle.md) already provides
startup, readiness and teardown. Each module can pass an isolated build
while a combined application fails to import a package, link a driver,
render metrics or release worker storage.

## Decision

Keep the existing feature switches and package names. The native
`module-examples` step depends on the same install artifacts as each
feature-specific step. It performs no runtime initialization. A checkout
without examples, including the filtered source package, needs none of
their inputs. No umbrella runtime or process-wide registry is added.

Applications own stable storage and register services in dependency order.
[Worker drain](0027-graceful-drain.md) gives dependents time to finish
before their providers stop. Modules coordinate across workers through
external stores. An in-memory cache may accelerate a lookup. Authentication,
idempotency and durable effects remain the responsibility of their owning
services.

Keep the [C ABI](../../include/uWebZockets.h) at 1.0. A separate decision,
synchronized declarations and C and C++ consumer tests are required to
expose module handles or lifecycle hooks.

## Verification and consequences

The [matrix](../modules.md) calls for two native library builds. Disable every
module, including default-on metrics, in one build. In the other, enable
the application modules and import gRPC with its implied Proto dependency.
Exercise the APIs together and repeat the compile using the filtered archive.
Require positive symbol matches in the enabled debug consumer before
accepting negative matches in the disabled consumer. Check a third consumer
with all modules enabled and the application probes turned off. Compare the libraries'
defined `uwz_` exports with each other and with the header.

Retain the individual disabled, unused and live-service checks. A combined
binary cannot prove that an isolated flag works. Link inspection cannot
establish allocation behavior, latency or security review. Existing
[SQL](0013-worker-local-sql.md) and [S3](0020-s3-worker-storage.md) limits
and pending TLS allocation decisions carry forward. This decision grants
no new exception.

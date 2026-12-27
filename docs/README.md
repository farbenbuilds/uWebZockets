# Repository documentation records

This directory keeps the durable records that repository gates and offline
checkouts need:

- `adr/` contains architecture decision records.
  The [Zig 0.17 toolchain migration](adr/0015-zig-0-17-toolchain.md) records the compiler and fork transition.
- `dependency_forks.md` is the normative maintained-fork policy referenced by
  `AGENTS.md`, `CONTRIBUTE.md`, `scripts/check_libxev_fork.sh`, and the
  build/vendor agents.
- [Protobuf](proto.md) records the standalone codec's schema and storage contracts.
- [gRPC](grpc.md) records the native HTTP/2 profile and supported call modes.
- [Metrics](metrics.md) specifies scrape formats, worker aggregation, warning
  thresholds and access log ownership.
- [Tracing](tracing.md) specifies context propagation, span bounds and OTLP
  delivery. [ADR 0026](adr/0026-observability.md) records the ownership choices.
- [ADR 0027](adr/0027-graceful-drain.md) defines worker drain deadlines,
  protocol shutdown and Linux listener ownership.
- The [module matrix](modules.md) lists feature dependencies, lifecycle
  obligations, runnable recipes and the core C ABI boundary.
  [ADR 0028](adr/0028-module-integration.md) defines the integration checks.
- The [MCP tools contract](mcp.md) defines route metadata, schemas, request limits and
  authorization. [ADR 0029](adr/0029-mcp-tools.md) records the tools-only
  profile and worker ownership.
- [S3](s3.md) defines endpoint trust, streaming, signatures, retries and
  callback ownership. [ADR 0020](adr/0020-s3-worker-storage.md) records
  connection storage and the proposed TLS allocation exception.
- [Durable jobs](jobs.md) defines delivery, lease, schedule and handler
  lifetimes for PostgreSQL and SQLite. [ADR 0021](adr/0021-durable-jobs.md)
  records the transaction and shutdown decisions.
- [Memory cache](cache.md) defines key and value ownership, expiry, storage
  limits and statistics. [ADR 0022](adr/0022-memory-cache.md) records the
  worker isolation and CLOCK eviction decisions.

Narrative guides, protocol descriptions, deployment instructions, and
operational runbooks live in the GitHub wiki:
https://github.com/farbenbuilds/uWebZockets/wiki

Benchmark result READMEs and manifests stay under `benchmarks/results/`. Raw
benchmark evidence archives are intentionally not committed.

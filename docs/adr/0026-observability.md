# 0026. Worker-local observability and bounded export

Accepted on 2026-12-27 for 2.8.0.

## Context

HTTP transport callbacks run on one worker. A concurrent scrape must read
live state safely. A slow log file or collector must never delay completion
of a request. Applications already use the fixed `uz.metrics.Registry`
and its original text renderer.

## Decision

Extend that registry in place. Use one writer per worker, atomic scalar
reads for aggregation, disjoint latency buckets and fixed label sets.
Render from a caller-owned snapshot and preserve the legacy slot API.
Expose overload as a gauge computed from each worker's occupancy.

Keep one observation on each active HTTP request. Consume it on completion
or abort, before reuse of borrowed buffers. Carry an explicit worker and
generation-checked handle into child operations. Send a serialized W3C
context across a worker boundary. A worker never mutates a peer's span.

Copy bounded access records and completed spans into separate caller-owned
rings. A full ring counts the lost record and preserves queued entries.
Register log and HTTPS consumers through the existing worker service
lifecycle. The trace exporter owns its client loop, TLS state, retry policy
and shutdown budget. Trace builds import the existing Protobuf codec
privately. Unreferenced exporters require no thread or sockets.

## Consequences

Snapshot fields can describe slightly different instants. The request and
connection layouts grow by fixed amounts. Applications select ring depths
and active span capacity at startup. Names and labels are bounded, logs
strip query strings, and spans use registered route templates. Applications
remain responsible for safe names, vendor state, custom values and access
to diagnostic endpoints.

The contracts and verification commands live in [metrics](../metrics.md),
[tracing](../tracing.md) and [CI](../../CI_CD_PIPELINE.md).

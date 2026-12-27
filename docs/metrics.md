# Worker metrics and access logs

The native package compiles `uz.metrics` by default. Applications opt in to
the registry and the scrape route together. The route stays absent when
`.observability` is false or the package is built with `-Dmetrics=false`.
Access logging and [tracing](tracing.md) have separate bindings.

## Scrape contract

```zig
var app = try uz.Server.builder(init.io)
    .with_observability(true)
    .with_metrics_path("/internal/metrics")
    .with_dev_log(false)
    .build(init.gpa);
defer app.deinit();
try app.listen("127.0.0.1", 3000);
try app.run();
```

The default is `GET /metrics`. The app registers the route before binding a
listener. An existing GET handler at that path causes a registration error.
Protect the endpoint with middleware or network policy. The response can
reveal worker capacity and activity. Hiding the route from a generated API
listing provides no access control.

| Request preference | Response |
| --- | --- |
| No `Accept`, wildcard, or tie | `text/plain; version=0.0.4; charset=utf-8` |
| Higher preference for OpenMetrics | `application/openmetrics-text; version=1.0.0; charset=utf-8` with `# EOF` |
| Neither representation acceptable | `406 Not Acceptable` |

Responses vary on `Accept`. Negotiation considers all `Accept` fields and
checks an explicit version and character set. The [example](../examples/observability.zig)
serves the default path. Run `zig build observability -Dtrace=true` and
issue these requests in another terminal.

```sh
curl -i http://127.0.0.1:3000/items/greeting
curl -i http://127.0.0.1:3000/items/missing
curl -i http://127.0.0.1:3000/ready
curl -i http://127.0.0.1:3000/metrics
curl -i -H 'Accept: application/openmetrics-text' http://127.0.0.1:3000/metrics
```

The example also serves [a worker dashboard](http://127.0.0.1:3000/dashboard).
It embeds six numeric counters into a fixed buffer. Each manual refresh
counts as a request. The sample item route records hits and misses through
`uz.diagnostics` without storing user data. `GET /ready` consults
`app.service_readiness()` and returns 200 or 503 without naming the owner.
Both example routes disable caching and bind only to loopback.

Each worker owns one cache-line-aligned registry in its startup slab.
`app.metrics()` borrows that registry for updates on its owning worker.
`app.metrics_snapshot()` returns a copy aggregated across the app's cluster.
Each scalar is read atomically. Concurrent requests may advance adjacent
samples between reads. Scrapes never wait for a worker or lock the cluster.
The current scrape counts as a request before its own response completes.

```zig
if (app.metrics()) |registry| {
    uz.metrics.set_pool(registry, .jobs, active_jobs, job_capacity);
}
if (app.metrics_snapshot()) |snapshot| {
    var bytes: [uz.metrics.render_capacity]u8 = undefined;
    const text = try uz.metrics.render(&snapshot, .openmetrics, null, &bytes);
    try writer.writeAll(text);
}
```

`render_capacity` is 12 KiB by default and 16 KiB when both `-Ds3=true`
and `-Dmetrics=true` are enabled. The writer returns a slice into caller storage.
Discard the entire buffer on `error.NoSpaceLeft`. The route reserves one
buffer per enabled worker. When the response exceeds a transport buffer
or the available window, the route sends the same snapshot in chunks as
the transport drains. Until the final chunk or cancellation, overlapping
scrapes on that worker receive `503 Service Unavailable`. Other workers
can continue serving their own scrapes. `Registry.write_prometheus` and
`App.log_metrics` retain their original slot set. Use `render` for the
complete registry.

## Series and bounds

Series have the `uwz_` prefix. Counters saturate at the largest `u64`.
Labels come from fixed response classes, histogram bounds, S3 operation
names and MCP event kinds. No route, address, SQL text, object key, tool
name or trace ID becomes a label.

| Series or group | Meaning |
| --- | --- |
| `http_requests_total`, `http_responses_total{class}` | Requests received and responses completed. Classes are `1xx` through `5xx` and `other`. |
| `http_latency_microseconds` | Sixteen finite upper bounds, `+Inf`, sum and count. The cumulative buckets and count come from the same reads. |
| `last_request_monotonic_us` | Newest observed completion on the local monotonic clock. This is unsuitable as a Unix timestamp. |
| `active_connections`, `slab_capacity` | Occupied and total TCP connection slots. |
| `bytes_received_total`, `bytes_sent_total` | Transport bytes, including protocol overhead. |
| `write_queue_depth`, `ring_occupancy`, `ring_capacity` | Queued write bytes and the corresponding worker storage bound. |
| `ws_messages_total`, `http2_streams_total`, `http2_streams_active` | WebSocket messages, received HTTP/2 requests and in-flight HTTP/2 exchanges. |
| `quic_connections_total`, `http3_requests_total` | QUIC connections and HTTP/3 requests. |
| `sql_queries_total`, `sql_query_errors_total`, `sql_active`, `sql_idle`, `sql_waiting` | PostgreSQL and SQLite query attempts and failures, plus PostgreSQL pool state. |
| `client_calls_total`, `jwks_calls_total` | Attempts and corresponding `*_errors_total` series. |
| `s3_calls_total`, `s3_errors_total` | Logical operations started and failed, counting each operation once across retries. |
| `jobs_enqueued_total`, `jobs_completed_total`, `jobs_failed_total` | Successful admissions, successful executions and failed operations. |
| `jobs_claimed_total`, `jobs_retried_total`, `jobs_dead_total`, `jobs_lease_expired_total` | Successful claims, scheduled retries, dead letters and expired rows recovered by this worker. |
| `jobs_queue_depth`, `jobs_oldest_age_ms` | Queued rows including delayed jobs, and age since the oldest queued row was created. |
| `cache_hits_total`, `cache_misses_total`, `cache_evictions_total` | Cache lookups and live entries evicted under pressure. |
| `mcp_events_total{event}` | With `-Dmcp=true`, count `session_opened`, `session_closed`, `call`, `failed`, `cancelled`, `dropped` and `rate_limited`. A cancellation or drop can also count as a failed call. |
| `trace_export_drops_total`, `access_log_drops_total` | Lost spans and access records. |

Set `sql.db.diagnostics.metrics`, `sql.sqlite.Options.metrics`,
`client.Request.metrics` or the JWKS cache's `metrics` field to the
worker's registry where applicable. SQLite counts once per admitted
statement, including bind and step failures. A busy connection rejects
another query before admission.
`uz.diagnostics.begin`, `finish` and `cache` instrument application-owned
object stores, job queues and caches. The registry accepts explicit
`set_pool` readings for `.sql`, `.s3` and `.jobs`. Set capacity to zero to
disable a module's pool series.

[`uz.memory_cache`](cache.md) reports each hit, miss and eviction when
`Config.diagnostics.metrics` points to the worker registry. A write can
evict multiple entries. Expirations and explicit removals are excluded
from evictions. Use `store.stats(now_ms)` for per-cache counts and size.

[`uz.jobs`](jobs.md) updates execution counters and pool occupancy through
`Config.diagnostics.metrics`. Duplicate insertions leave the enqueue counter
unchanged. A successful insert counts even if the caller later rolls back.
An attempt that fails and is retried increments both the failed and retry
counters. The four additional counters and two gauges compile only with
jobs and metrics enabled. Workers see the same database queue, so aggregation
takes the maximum of each sampled gauge independently. An empty queue
clears the local oldest age.

Each pool exports active usage, capacity, `*_saturation_percent` and
`*_warning`. Warn when the gauge is 1. The comparison uses the exact
fraction **above 85%** before rounding the displayed percentage down. A
single overloaded worker triggers the aggregate warning even when others
are idle. This keeps warning I/O off the worker loop.

When available, the Linux eBPF map at `/sys/fs/bpf/uwz_latency` contributes
one packet length histogram per scrape. The reader checks the possible CPU
count at startup and accepts only the layout of [the XDP producer](../src/observability/uwz_latency_bpf.c).
An inaccessible map, incompatible layout or more than 256 possible CPU
slots leaves the other metrics available. Finite buckets end at 1, 3, 7
and successive powers of two minus one through 32,767 bytes. The saturated
final bucket contributes only to `+Inf`. The map records bucket counts only.
The exporter omits the optional sum and count pair. See the
[Prometheus text format](https://prometheus.io/docs/instrumenting/exposition_formats/)
and [OpenMetrics specification](https://prometheus.io/docs/specs/om/open_metrics_spec/).

### S3 operation series

When both S3 and metrics are enabled, `uz.diagnostics.finish_s3` records
one completion per operation. The extra series use the same `uwz_` prefix.

| Series | Meaning |
| --- | --- |
| `s3_operations_total{operation}` | Completions for each of ten fixed names, including `get_object`, `list_objects_v2` and `upload_part`. |
| `s3_responses_total{class}` | Final HTTP status class. `other` includes failures without a response. |
| `s3_bytes_sent_total`, `s3_bytes_received_total` | Body bytes reported across attempts. |
| `s3_retries_total` | Extra attempts after the first. |
| `s3_latency_microseconds` | Elapsed time including backoff. The histogram has sixteen finite bounds from 100 microseconds to 120 seconds, plus `+Inf`, sum and count. |

Use `s3_errors_total` for the operation outcome. An HTTP `200` carrying an
S3 error increments both `s3_errors_total` and the `2xx` response class.
Operation labels and status classes stay in separate series. Bucket names,
object keys and request IDs never enter these series.

## Access log ownership

```zig
var lines: [32]uz.logging.Line = undefined;
var ring: uz.logging.Ring = undefined;
try uz.logging.init(&ring, &lines, .{ .secret_fields = &.{"x-private"} });
var service: uz.logging.Service = .{ .ring = &ring, .sink = .{ .file = .stdout() } };
try app.set_access_log(&ring);
try app.provide(uz.logging.service_hooks(&service));
```

Bind before listening. Keep the ring, slots, service and file alive through
`app.deinit()`. Give each worker a distinct ring and consumer. The worker
formats one bounded record in memory. Only the consumer writes the file.
`.format = .human` selects terminal-safe text. The default JSON record has
`timestamp` in Unix milliseconds, `client_ip` from the peer socket, `method`,
`path`, `status`, `bytes_sent`, `latency_us`, `trace_id` and `span_id`.
The byte count covers response body bytes accepted by the writer. IDs are
null when there is no trace. An abort before status commitment uses 499.

Query strings and fragments are stripped. The logger redacts custom fields
with credential, authorization, cookie, token, query, URI, path or
`tracestate` keys, plus up to 16 configured names. It accepts at most
16 extra fields per record with names of up to
64 bytes. Keep secrets out of path segments and any custom values.
An invalid record, a line longer than 2,048 bytes including its newline, a
busy producer, or a full or closed ring drops the new record. Ring depth
is 1 through 16,384. `app.metrics()` counts HTTP producer drops on its
worker. `logging.dropped` counts every loss on the ring, including direct
`logging.enqueue` calls and failed sink writes. `app.metrics_snapshot()`
and the scrape sum those ring totals once per worker.

Service stop closes admission. Deinitialization joins the consumer after
its current write finishes. A stalled file can delay that join. Inspect
`service.failure` afterward. The caller retains file ownership. Disable
the separate synchronous terminal logger for deployments requiring only
asynchronous access I/O.

[ADR 0026](adr/0026-observability.md) · [Operations](https://github.com/farbenbuilds/uWebZockets/wiki/operations)

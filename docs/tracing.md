# Worker traces and OTLP/HTTP

Build with `-Dtrace=true` to expose `uz.trace` and `uz.otlp`. The native
build enables metrics by default, and tracing also works with
`-Dmetrics=false`. The exporter uses the [shared Protobuf codec](proto.md)
internally. Applications using its public API also enable `-Dproto=true`.

## Try a request

Run the [observability example](../examples/observability.zig) with
`zig build observability -Dtrace=true`. Send a request from another shell.

```sh
curl -i \
  -H 'traceparent: 00-11111111111111111111111111111111-2222222222222222-01' \
  -H 'tracestate: demo=blue' \
  http://127.0.0.1:3000/items/greeting
```

Look for `11111111111111111111111111111111` in the JSON access line on
stdout and the `GET` and `cache.hit` spans on stderr. The server span
has parent `2222222222222222`. Each span gets its own ID. The example
uses `.development`, which writes IDs, name, status and duration to the
info log. Stop the example with Ctrl+C to drain the services.

Refresh [the worker dashboard](http://127.0.0.1:3000/dashboard) to compare
delivered, pending and dropped spans. Pending counts queued spans. A batch
in flight can leave the queue before it contributes to delivered totals.
The page renders no span names, attributes or trace IDs.

Build the example with `-Dtrace=true -Dmcp=true` and set `UWZ_MCP_TOKEN`
to enable [MCP tool calls](mcp.md#audit-and-verification). A successful
`item_lookup` completes the `cache.hit` span before `mcp.tools.call` and
then the parent HTTP span. The tool span uses its registered name as
`mcp.tool.name` and omits arguments, results, principal and session ID.
The server records `mcp.session.open`, `mcp.session.close`, `mcp.rate_limit`
and `mcp.drop` without attributes. The last two have failed status.

## Worker and request lifetime

Give each worker stable storage for its active spans and completed queue.
Initialize the active slots with `@splat(.{})`. The example seeds an
independent `std.Random.DefaultCsprng` with `std.Io.randomSecure` at
startup. The caller's `entropy` callback must fill every byte without
allocating or blocking. Keep the generator alive through `app.deinit()`.

```zig
var slots: [16]uz.trace.Slot = @splat(.{});
var completed: [32]uz.trace.Span = undefined;
var tracer: uz.trace.Worker = .{
    .slots = &slots,
    .queue = .{ .storage = &completed },
    .entropy = .{ .context = &source, .fill = entropy },
    .ratio_ppm = 100_000,
};
try app.set_tracer(&tracer);
```

Bind before listening. Only the owning worker may start, edit and end
its spans. A single consumer owns `trace.pop` for a queue. With an OTLP
service registered, the exporter is that consumer. Budget storage using
`@sizeOf(uz.trace.Slot)` per simultaneous span and `@sizeOf(uz.trace.Span)`
per queued span. Include child spans, deferred requests and open streams.

The server starts a span for a parsed request. It records the method,
protocol version, matched route template or `unmatched`, status, response
body bytes and elapsed microseconds. A reset or early close ends the
span once and adds a `cancelled` event. A response with status 500 or
above, or an aborted request, marks it failed. Access records use the
same IDs. See [metrics and access logs](metrics.md) for status and byte
semantics.

`request.trace_span()` borrows the server handle while the exchange is
active. Leave its completion to the transport. For a child span, supply
Unix nanoseconds to `start`, `event` and `end`. The following fragment uses
the example's `unix_ns` helper and a worker-local `io`.

```zig
const server = request.trace_span() orelse return;
const child = uz.trace.start(server.worker, .{
    .name = "catalog.lookup",
    .parent = uz.trace.parent(server),
    .start_ns = unix_ns(io),
}) catch return;
defer uz.trace.end(child, unix_ns(io));
_ = uz.trace.attribute(child, "catalog.source", "local");
_ = uz.trace.attribute_int(child, "catalog.matches", 1);
_ = uz.trace.event(child, "lookup.complete", unix_ns(io));
uz.trace.set_status(child, .ok);
```

Call `end` once per successful `start`, including sampled-out spans.
The generation check prevents an expired handle from modifying a reused
slot. `parent(handle)` borrows state until `end`. For asynchronous work,
retain the child's handle in the operation slot and end it on every
terminal path. To continue on a different worker, copy the formatted
headers into the job envelope and extract them on the receiving worker.

## Propagation and limits

| Item | Contract |
| --- | --- |
| `traceparent` | Emit 55 bytes in version 00 with lowercase hex, a nonzero 16-byte trace ID and an 8-byte span ID. Input is capped at 512 bytes. |
| `tracestate` | At most 512 bytes and 32 list members. Combine repeated fields in wire order. Omit invalid state. |
| Sampling | Inherit the parent's sampled flag. New roots use `ratio_ppm` from 0 through 1,000,000, default 1,000,000. The example above samples 10% of roots. |
| Names and events | Up to 128 UTF-8 bytes per name and four timestamped events per span. |
| Attributes | Eight keys per span, 64 bytes per key and 256 UTF-8 bytes per value. Integer values range from zero through the maximum `i64`. Server spans reserve six keys. |
| Overflow | Attribute and event calls return false on rejection. A full queue drops the newest span. A full active pool preserves IDs and flags but loses recording and vendor state. |

`trace.inbound` handles a single pair of fields. For repeated headers,
use `trace.add_header` and `trace.extract`. A missing, invalid or duplicate
parent starts a new root. `trace.format_traceparent` and
`trace.format_tracestate` serialize context for another hop. An unsampled
span continues propagation. Entropy failure counts a loss and prevents
creation of a span. HTTP processing continues.

### Module integration

- Set `uz.sql.Query.trace_parent` to `request.trace_span()` for a PostgreSQL
  operation. The driver owns `trace_child` through completion. Only the
  prepared statement name goes into `db.statement.name`. Keep it static.
- For SQLite, pass `.{ .io = io, .parent = request.trace_span() }` as
  the third argument to `db.query_traced(index, params, context)` or
  `db.exec_traced(index, params, context)`. Names such as `sqlite.slot.2`
  identify the prepared statement slot. Reaching the end of the rows or
  releasing the lease ends the span. Bind, step and result-limit errors
  and deferred commit failures during reset mark it failed. The ordinary
  `query` and `exec` calls still count queries with a registry configured.
- Set `uz.client.Request.trace_parent` to the server or activity handle.
  The client creates a child, injects its context and rejects conflicting
  trace headers. Outbound attributes include method, status and body
  sizes. Only propagate to trusted destinations.
- For application-owned object stores, queues and caches, use
  `uz.diagnostics.Binding` with a worker registry, tracer and borrowed
  parent. `begin` accepts fixed S3 operation tags, `.job_enqueue` and
  `.job_execute`. Pass the returned `activity.span` to nested calls and
  call `finish(&activity, .ok, end_ns)` or use `.failed`. `cache` accepts
  `.hit`, `.miss` and `.eviction`. Omit disabled bindings.
- With [`uz.memory_cache`](cache.md), set `Config.diagnostics.tracer` and
  `Config.trace_io`. Leave `Config.diagnostics.parent` null because the
  worker outlives request spans. The worker records zero-duration `cache.hit`,
  `cache.miss` and `cache.eviction` spans at the time of each outcome.
  The spans contain no keys or payloads. The caller's monotonic expiry
  clock stays separate from trace timestamps.
- With [`uz.jobs`](jobs.md), set `Config.diagnostics.tracer` to the
  worker's tracer. Explicit enqueues emit `job.enqueue` producer spans.
  Each dispatched attempt emits a `job.execute` consumer span. A pending
  handler retains the span until settlement or cancellation. Use
  `JobContext.span` for nested operations. The queue never persists trace
  context or adds the job kind, payload or key to a span.

Keep private data out of resource fields, names, event labels and custom
values. The built-in instrumentation excludes raw request targets, SQL
parameters, object keys, cookies and credentials. Sensitive attribute
keys are rejected. During propagation, valid vendor state is preserved.
Before queueing and again during encoding, members with sensitive keys
are removed. Values under other names remain application-controlled.

## Collector and shutdown

Register the exporter before services that produce spans so they stop
first. Keep all borrowed configuration strings and the queue alive until
deinitialization.

```zig
var exporter: uz.otlp.Exporter = .{
    .queue = &tracer.queue,
    .config = .{
        .resource = .{ .service_name = "catalog", .service_version = "2.8.0" },
        .destination = .{ .https = .{
            .host = "127.0.0.1",
            .authority = "collector.example",
            .ca_path = "collector-ca.pem",
        } },
    },
};
try app.provide(uz.otlp.hooks(&exporter));
```

The HTTPS client connects to the numeric `host`. It uses `authority` for
the Host header, SNI and certificate verification with the supplied CA.
The default is `POST /v1/traces` on port 4318. To use this destination in
the example, set `UWZ_OTLP_HOST`, `UWZ_OTLP_AUTHORITY`, `UWZ_OTLP_CA` and
optionally `UWZ_OTLP_PORT`. `UWZ_HTTP_PORT` controls the example listener.

The exporter runs on its own thread and client loop. It sends up to 16
spans per batch when full or at the flush interval, which defaults to
1,000 ms. It accepts an HTTP 200 `application/x-protobuf` response up to
4,096 bytes. A partial success counts rejected spans without resending
the accepted part. Connect failures, timeouts, closed connections and
HTTP 429, 502, 503 and 504 permit retries. Other failures drop the batch.

The defaults allow three retries with jittered exponential backoff from
50 to 5,000 ms. `max_retries` is capped at 16. A valid `Retry-After` also
delays subsequent batches. A delay beyond the configured backoff limit
drops the current batch while preserving the collector's requested wait.
Each request has a 1,000 ms budget by default. Stop wakes the exporter
and sets a monotonic flush deadline, by default 2,000 ms. The consumer
continues accepting spans from cancellation callbacks until service
deinitialization or the deadline. Deinitialization joins the thread and
counts any remaining spans, including late completions, as dropped.
Local CA file reads or a stalled development log sink can delay the join.

Read `uz.trace.dropped(&tracer)` for combined local and export losses,
or scrape `uwz_trace_export_drops_total`. The exporter's `attempts` and
`sent` counters report HTTP attempts and accepted spans respectively.
For a build without tracing, leave `-Dtrace` off. `uz.otlp.noop` is an
inline discard sink for caller-supplied spans and starts no service.

## Verification

```sh
zig build test-unit -Dtrace=true -Dtest-filter=observability-test
sh scripts/test_sql.sh -Dtrace=true -Doptimize=safe
zig build observability-fuzz -Dtrace=true --fuzz=100K -Doptimize=safe -j1
sh scripts/check_observability_feature_gates.sh
```

The [chain test](../tests/observability-test/chain_tests.zig) runs an
HTTP request through a real TLS PostgreSQL query, an HTTP PutObject
fixture and a one-slot job queue. It decodes seven spans and checks each
parent, the shared trace ID, outcomes and absence of private fixture
values. The fixture exercises the application adapters. The
[jobs worker tests](../tests/jobs-test/service_tests.zig) check the
durable queue's span count, kinds, retry outcomes and redaction.
The [export tests](../tests/observability-test/otlp_tests.zig)
use a local HTTPS receiver and independently decoded golden payloads.

[ADR 0026](adr/0026-observability.md) · [W3C Trace Context](https://www.w3.org/TR/trace-context/) · [OTLP](https://opentelemetry.io/docs/specs/otlp/)

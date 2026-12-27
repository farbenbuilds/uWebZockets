# SSE delivery on Linux

The final 2.6.0 SSE candidate ran with Zig 0.17.0 in fast mode and one
io_uring server worker pinned to CPU 12. Eight Node.js 24.19.0 receiver threads
used CPUs 2–11. Each protocol delivered 32,000 events with 64-byte payloads to
all 64 TLS subscribers at 1,000 broadcasts per second.

Each value measures publication to the last subscriber receiving the complete
event. The gate requires p99 below 1 ms in each ten-second sample after the
two-second warm-up.

| Protocol | Sample 1 p99 | Sample 2 p99 | Sample 3 p99 |
| --- | ---: | ---: | ---: |
| HTTP/1.1 | 1.258 ms | 1.274 ms | 1.367 ms |
| HTTP/2 | 1.333 ms | 1.355 ms | 1.419 ms |

All six samples exceeded the latency limit. The Zig queue and replay tests
counted zero allocations after startup. A separate five-second window on the
TLS write path counted 320,674 native `malloc` calls using a glibc interposer.
The pinned BoringSSL record writer allocates its ciphertext buffer.

The local archive at `.zig-cache/sse_delivery_v1/linux-io_uring-sse.tar.gz`
contains per-event timings, server logs, host and client metadata, and the
allocation probe source. The runnable measurement client is
[sse_delivery.mjs](../../../sse_delivery.mjs).

| Archive | SHA-256 |
| --- | --- |
| `linux-io_uring-sse.tar.gz` | `4218588e04528aa464ed0c89ea840119149899d0ca33f87b6918a79eb1d36ddf` |

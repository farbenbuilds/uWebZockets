# Linux H2 cluster evidence for 2.5.5 development

Both four-worker clusters completed the full `h2-tls-scaling-v1` matrix with
zero failed, errored, timed-out, or non-2xx requests. Each worker closed every
connection it accepted. The runs used one loopback-only network namespace on
the same Linux host and sequential use of the same server binary. [Benchmark contract](../../../h2_tls_scaling_guarantee.md)

| Field | Value |
| --- | --- |
| Run starts (UTC) | Plaintext `2026-12-02T20:24:42Z`, TLS `2026-12-02T20:30:48Z` |
| Host and kernel | `foo`, Linux `7.0.0-44-generic`, x86_64 |
| CPU | Intel Xeon E5-2680 v4, 14 physical cores, 28 logical cores, `schedutil` |
| Load generator | h2load with nghttp2 1.69.0, eight threads |
| Application preview | `d11e82aa1b73e730fd2a662fc53bfaa73e0a7e00`, clean tree |
| libxev override | `19bde14cd58193bd394a7967c70a3f8385aead4c` |
| lsquic local source | `97c597273dfa54f1fdb24aa6687097da986169fc` |
| Toolchain and binary | Zig 0.17.0, `-Doptimize=fast`, `examples/tls_cluster.zig` |
| Server SHA-256 | `a539b525a0d8f6b4681882946683abfb37c56daa9ec1081ad6a6ecfeede3f292` |
| Configuration | Four workers, capacity 2,048, worker affinity disabled |
| TLS | TLS 1.3, ALPN `h2`, loopback certificate validated with a local CA |
| Contract | 64–2,048 connections, 1 or 8 streams, 2 s warmup and three 10 s samples for each row and mode |

## Completion and memory

RSS is the process resident set size observed at one-second intervals, reported
in KiB. Both modes verified the exact HTTP/2 response and exited successfully
after SIGTERM.

| Mode | Backend | Samples | Successful requests | RSS first / peak / last (KiB) | Status |
| --- | --- | ---: | ---: | ---: | --- |
| plaintext-cluster | io_uring | 30 | 83,527,252 | 19,904 / 416,044 / 416,044 | complete |
| tls-cluster | io_uring | 30 | 88,631,770 | 24,944 / 563,216 / 563,216 | complete |

## Throughput and latency

Each latency entry contains the median of the three p99 measurements followed
by their minimum and maximum, in microseconds.

| Connections | Streams | Plaintext median req/s | Plaintext p99 (µs) | TLS median req/s | TLS p99 (µs) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 64 | 1 | 239,251.30 | 458 (445–501) | 196,712.40 | 504 (475–504) |
| 64 | 8 | 307,399.60 | 3,020 (2,900–3,100) | 376,984.80 | 1,710 (1,570–2,640) |
| 256 | 1 | 257,358.70 | 1,600 (1,600–1,770) | 217,949.10 | 1,800 (1,690–2,000) |
| 256 | 8 | 315,054.00 | 9,410 (9,180–9,440) | 393,863.20 | 5,890 (5,460–6,140) |
| 512 | 1 | 260,805.30 | 3,230 (3,150–3,390) | 215,535.20 | 3,570 (3,560–3,740) |
| 512 | 8 | 315,032.00 | 18,720 (18,690–19,160) | 408,054.40 | 11,000 (10,820–11,530) |
| 1,024 | 1 | 250,549.20 | 6,460 (6,370–6,710) | 201,520.70 | 8,070 (7,620–8,230) |
| 1,024 | 8 | 309,582.60 | 36,130 (33,880–36,340) | 382,596.80 | 22,470 (21,200–22,640) |
| 2,048 | 1 | 222,560.40 | 14,240 (13,810–14,280) | 182,845.50 | 16,620 (15,910–18,020) |
| 2,048 | 8 | 306,611.70 | 67,530 (66,880–68,260) | 374,176.00 | 45,730 (42,470–46,950) |

## Replay and artifacts

The preview includes the scheduler failure handling, the timer workaround
removal, and the lsquic source-list update. It resolves the unpublished
sources locally. The development branch adopts the new pins after publication.
The native macOS matrix remains pending through the manual workflow.
[Roadmap](../../../../TODO.md#1112-carry-over-inventory-from-216) · [macOS workflow](../../../../.github/workflows/h2_macos.yml)

The same preview passed all 60 build and test steps, including the downstream
timer boundary regressions. Its test log is in the sibling release evidence
directory at `runtime/linux-preview-test.log`.

The raw Linux archive is under `../uwz-2.5.5-evidence/h2/` relative to the
repository root. It contains the 60 sample transcripts, per-cohort TSVs,
resource sampling, per-worker counters, terminal status, and the exact build
and launch evidence. Retrieve the source bundle under
`../uwz-2.5.5-evidence/runtime/` and replay its preview ref over `3a0feb4`.
The production dependency bundles are in the sibling `libxev` and `lsquic`
directories. A clean clone needs the retained archives to replay these exact
results.

| Local file | SHA-256 |
| --- | --- |
| `h2-linux-io_uring-d11e82a-2026_12_03.tar.gz` | `ab2799483279a4025520f009b2cf3515180996d4c13536f631052181ab114250` |
| `linux-preview-source.bundle` | `57db84b0449f362882741b2ece25c74e49e484bc12ba25c44cf1b1e4f774a84b` |

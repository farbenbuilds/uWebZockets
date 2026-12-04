# Historical local HttpArena gRPC profile evidence, 2026-12-02

This record was captured from a pre-release development worktree at base
`0592324ebf28e7f314abd547edbc5c9dc3b1f144`, before the 2.5.0 Zig 0.17.1
toolchain migration was complete. It is retained as historical development
evidence, not as a reproduction claim for the `v2.5.0` tag. The recorded
compiler and binary hashes belong to that pre-migration worktree; rebuilding
the final tag uses Zig 0.17.1 and the command in "Reproduction" below.

All 12 timed iterations completed with zero failed, errored, or timed-out
requests. The two finite probes each completed 200 requests and received
1,400 DATA bytes. The timed runs completed 10,135,679 requests in total.

The source hash manifest remained identical across the original build. Its
SHA-256 is `a6d54a6e981d9329aebba23e16a84ea588e9f6019f67402935f2e6d8e95c8920`.
The historical Zig 0.16.0 build used `ReleaseFast` with
`-Dgrpc=true -Dh2-max-streams=128`. The server binary SHA-256 is
`b57d7724a185a2a8aa30981a44700d3d1437cc112af11cb575e075ef7fe10312` and the codec SHA-256 is
`899bb04ad4826da0549747c570026ad250ed111c7dc6fb2b06a6623fbc34577b`.

## Wire and interop checks

The unmodified request fixture sends `000000000408011002`. The response
has HTTP status 200, `content-type: application/grpc`, DATA
`00000000020803`, and `grpc-status: 0` in trailing HEADERS. Both listeners
passed the grpcurl 1.9.4 matrix for unary, client streaming, server streaming,
bidirectional streaming, and the InvalidArgument status with its message.
The bidirectional test waits for the first reply before closing the input.

The unchanged unary gRPC and TLS probe bodies from HttpArena commit
`42feb9fe376932753cb5a24c90ac9831bad7af14` passed all nine assertions in a
local wrapper, including two randomized sums per listener. The TLS listener
served the mounted RSA certificate, negotiated ALPN `h2`, and selected
`TLS_AES_256_GCM_SHA384`. The local OpenSSL client lacked the option to offer SSLv3.
The dedicated adapter proposal also compiled as static
x86-64 musl and passed the grpcurl matrix.
[HttpArena validator](https://github.com/MDA2AV/HttpArena/blob/42feb9fe376932753cb5a24c90ac9831bad7af14/scripts/validate.sh)

## Workload and results

The sweep started at `2026-12-01T18:15:16+00:00` on a Xeon E5-2680 v4 host
with 14 physical cores, two hardware threads per core, no CPU quota, and
kernel 7.0.0-44-generic. The governor was `schedutil` and the memlock limit
was 8,192 KiB. The eight server workers ran on CPUs 0–7 and four load threads
ran on CPUs 8–11. The listener descriptors showed `io_uring`. Each worker
reserved a 420,122,240-byte startup slab for 256 connections. Observed server
RSS across sample boundaries ranged from 500,192 to 1,336,396 KiB.

The signed h2load 1.69.0 release drove 256 and 1,024 connections per transport,
with 100 concurrent streams per connection, no timed warmup, and three
five-second iterations per cohort. Each row reports the best throughput
and observed spread. These timings characterize the local shared host.
[HttpArena workload](https://github.com/MDA2AV/HttpArena/blob/42feb9fe376932753cb5a24c90ac9831bad7af14/site/content/docs/test-profiles/grpc/unary/implementation.md)

| Profile | Connections | Best requests/s | Requests/s range | p99 milliseconds range |
| --- | ---: | ---: | ---: | ---: |
| `unary-grpc` | 256 | 171,366.00 | 114,346.20–171,366.00 | 465.29–540.31 |
| `unary-grpc` | 1,024 | 252,035.60 | 236,457.80–252,035.60 | 725.56–1,153.34 |
| `unary-grpc-tls` | 256 | 150,380.00 | 129,220.00–150,380.00 | 137.37–207.75 |
| `unary-grpc-tls` | 1,024 | 147,840.00 | 128,400.00–147,840.00 | 526.07–824.32 |

The standalone codec benchmark decoded, added, and encoded the same message
without framing or the transport. Its three 10-million-operation samples
had a median of 42.597 ns per operation and a range
of 36.885–42.618 ns. Each sample warmed up for 100,000
operations before timing. The end-to-end transport timings above include
codec and service dispatch work.

An earlier h2c run with the default eight-stream build refused 23,552 of the
initial requests at 256 connections. The retained load profile still uses
`-m 100`. The benchmark build supplies 128 stream slots and the library keeps
the default eight-slot cohort for ordinary builds.

## Reproduction

```sh
zig build grpc-httparena grpc-codec-bench -Dgrpc=true -Dh2-max-streams=128 -Doptimize=fast
bash scripts/test_grpc.sh
UWZ_GRPC_SERVER_CPUS=0-7 UWZ_GRPC_LOAD_CPUS=8-11 UWEBZOCKETS_WORKERS=8 H2THREADS=4 \
  bash benchmarks/grpc_httparena.sh /path/to/HttpArena /tmp/grpc-evidence
```

The load script uses port 8080 for h2c and 8443 for TLS by default. The retained
local run used ports 18080 and 18443 because the shared host already had a
listener on 8080. Set `UWZ_GRPC_H2C_PORT` and `UWZ_GRPC_TLS_PORT` to reproduce
the alternate bindings. Use the `requests/` and `certs/` fixtures from the
pinned HttpArena checkout.

The raw archive at `/tmp/uwz-grpc_httparena_v1-2026_12_02.tar.gz` contains build logs, source
and tool hashes, the stock validator excerpts, grpcurl output, raw h2load
JSON, server CPU and RSS samples, and listener identification. Its SHA-256
is `e2b73b15c2d20f0b7219d38181f75c107efede0b1fd5e30834c6b53ef1c2e62a`. The archive includes the public benchmark
certificate and its fingerprint.

The dedicated adapter proposal prepares the two subscriptions. Official
activation awaits a reviewed release commit, its full dependency pin, and
the complete upstream validation and benchmark on the designated host.
[HttpArena adapter proposal](../../../httparena_grpc_adapter.patch)

## Prepare the upstream adapter

HttpArena's standard build commands leave `UWEBZOCKETS_REVISION` to the
Dockerfile default. Use a checkout of `farbenbuilds/uWebZockets` with the
published `v2.5.0` tag to render its adapter template with the tag's full
commit ID.
Set `arena` to a clean checkout at the tested HttpArena revision.

```sh
(
    set -eu
    arena=/path/to/HttpArena
    revision=$(git rev-parse --verify 'refs/tags/v2.5.0^{commit}')
    test "${#revision}" -eq 40
    test "$(git -C "$arena" rev-parse HEAD)" = 42feb9fe376932753cb5a24c90ac9831bad7af14
    template=$(git show "$revision:benchmarks/httparena_grpc_adapter.patch")
    test "$(printf '%s\n' "$template" | grep -Fxc '+ARG UWEBZOCKETS_REVISION')" -eq 1
    patch=$(mktemp)
    printf '%s\n' "$template" |
        sed "s/^+ARG UWEBZOCKETS_REVISION$/+ARG UWEBZOCKETS_REVISION=$revision/" > "$patch"
    git -C "$arena" apply --check "$patch"
    printf '%s\n' "$patch"
)
```

Apply the patch at the printed path in that HttpArena checkout before running
the upstream validator and benchmark for `unary-grpc` and `unary-grpc-tls`.

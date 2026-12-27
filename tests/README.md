# Repository tests

Every test source lives in this directory. `main.zig` is the aggregation root;
ordinary suites are grouped by subsystem in `<category>-test/` directories.
Fixtures, compliance servers, and downstream consumers keep their own
directories. Production code under `src/` never imports anything from here.

## Categories

| Directory | Suites |
| --- | --- |
| `core-test/` | Event loop, xev backend, signals, connection parking, helpers, kernel, datagram rings. |
| `http-test/` | HTTP/1.1, request bodies, templates, static files, multipart, middleware, web standards. |
| `http2-test/` | HTTP/2 frames, HPACK, server sessions, HTTP/2 file streaming. |
| `ws-test/` | RFC 6455 framing and bleeding-edge WebSocket integration. |
| `quic-test/` | QUIC, UDP, HTTP/3, and WebTransport suites. |
| `sql-test/` | PostgreSQL, SQLite, session revocation, wire codecs, migrations, runtime, and metrics. |
| `s3-test/` | SigV4, presigned URLs, XML, worker HTTPS transfers, retries, multipart and MinIO. |
| `observability-test/` | Prometheus metrics, terminal dev log, file watchers. |
| `app-test/` | Framework, router, RPC, configuration, module services, sealed sessions, JWTs and authentication routes. |
| `transport-test/` | Client, TLS, HTTPS key rotation and TLS echo. |
| `ffi-test/` | C ABI and C consumer suites. |
| `protocol-test/` | Optional Protobuf and gRPC suites. |
| `fuzz-test/` | Smith corpus harness and the root of the fuzz steps. |
| `support/` | Helpers shared across category suites. |

Fixtures stay outside the category tree: `autobahn/`, `h1spec/`, `c_api/`,
`sanitizers/`, `grpc/`, `package_consumer/`, and `static_interop/`.

## Naming

- File names are `snake_case`. Suites end in `_tests.zig`; helpers, fixtures,
  and compile-error roots do not.
- One suite per subsystem, placed in the matching `<category>-test/` directory.
- Imports inside a category stay bare (`file_stream_tests.zig`); imports across
  categories use a relative path (`../support/stream_pattern.zig`).
- Suites reach library code through the `test_support` module
  (`@import("test_support")`) and never import `src/` by relative path. The
  build graph keeps the support roots in `src/test_support.zig` and
  `src/fuzz_support.zig`.
- Test names read `"<area>: <behavior>"`, for example
  `"core: bitset pool acquires and releases slots"`. Fuzz names start with
  `fuzz: ` because the dedicated fuzz steps select them by name filter.

## Adding a suite

1. Add `tests/<category>-test/<area>_tests.zig`.
2. Import it from `tests/main.zig`. Gate an optional suite the way the SQL and
   SQLite blocks do (`@import("module_options").sql`, `.sqlite`) or the way the
   OS-gated block does (`@import("builtin").os.tag`).
3. Put shared helpers under `tests/support/`.
4. For a new optional protocol suite, add a case to the table in
   `builds/protocol_modules.zig` instead of importing it from `main.zig`.
5. Run `zig build test`.

## Running

- `zig build test` runs the whole gate: the centralized suites, the optional
  protocol suites, template rejection, the Autobahn verifier, the C ABI smoke
  program, the C++ header check, and the static archive check.
- `zig build test-unit` runs the centralized and optional protocol suites plus
  the template and archive checks.
- `zig build test-compile` compiles every suite without running it.
- `zig build test -Dtest-filter="<area>: <behavior>"` selects tests by name.
- `zig build test-proto` and `zig build test-grpc` run one optional protocol
  suite.
- `zig build fuzz`, `zig build sql-fuzz`, `zig build udp-fuzz`, and
  `zig build sqlite-fuzz` run the Smith corpus and the dedicated fuzz steps.
- `zig build test -Dsessions=true -Djwt=true` includes authentication
  routes and the HTTPS JWKS fixture. `sh scripts/test_sql.sh -Dsessions=true`
  adds live PostgreSQL revocation and idle refresh tests.
- `sh scripts/check_auth_feature_gates.sh` checks downstream symbols, including
  unused authentication with metrics both enabled and disabled. It runs the
  HTTPS example with temporary credentials using OpenSSL, curl and loopback.
  `zig build auth-fuzz --fuzz=100K -Doptimize=safe -j1`
  exercises the compact JWT and session envelope parsers.
- `zig build test-unit -Ds3=true -Dtrace=true -Dtest-filter=s3` exercises
  S3 vectors and the verified TLS peer. `zig build s3-allocations -Ds3=true`
  inspects the isolated codec object. `zig build s3-fuzz --fuzz=100K -Doptimize=safe -j1`
  runs the canonicalization and XML campaigns. See the
  [S3 gates](../CI_CD_PIPELINE.md#s3-gates) for downstream builds and the
  disposable `sh scripts/test_minio.sh` fixture.
- Other optional features include `-Dproto=true`, `-Dgrpc=true`, `-Dsql=true`
  and `-Dsqlite=true`.

## Packaging

`build.zig.zon` `.paths` ships `src`, never this directory, so a `zig fetch`
consumer receives a minimal Zig and C source set.
`scripts/check_package_paths.sh` proves it: it archives the tracked tree, fetches
it as a package, and fails when the fetched archive contains `tests`,
`src/tests`, or `src/test.zig`.

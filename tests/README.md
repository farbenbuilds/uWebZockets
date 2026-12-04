# Repository tests

Every test source lives in this directory. Flat unit suites sit next to
`main.zig`, the aggregation root; fixtures, compliance servers, and downstream
consumers get their own subdirectory. Production code under `src/` never
imports anything from here.

## Layout

| Path | Contents |
| --- | --- |
| `main.zig` | Aggregation root for `zig build test`; one `comptime` block imports every flat suite. |
| `<area>_tests.zig` | Flat unit suites, one per subsystem: `core_tests.zig`, `http_tests.zig`, `ws_tests.zig`, `quic_tests.zig`, `sql_*_tests.zig`, `webtransport_*_tests.zig`. |
| `fuzz_main.zig` | Smith corpus harness and root of the `fuzz`, `sql-fuzz`, and `udp-fuzz` steps. |
| `sql_test_support.zig`, `stream_pattern.zig` | Shared suite helpers, imported by suites only. |
| `proto_tests.zig`, `grpc_tests.zig` | Optional protocol suites with their own build roots and steps (`test-proto`, `test-grpc`). |
| `template_rejection.zig` | Compile-error fixture for the `test-template-compile-errors` step. |
| `autobahn/` | Autobahn compliance server and its report verifier. |
| `h1spec/` | h1spec compliance server. |
| `c_api/` | C ABI smoke program and the C++ header compile check. |
| `sanitizers/` | C boundary smoke input for the `msan` step. |
| `grpc/` | gRPC interop `.proto` fixtures. |
| `package_consumer/` | Downstream consumer for `scripts/check_package_paths.sh` and the protocol and SQL symbol gates. |
| `static_interop/` | Reviewed static-route interop consumer and its runner. |

## Naming

- File names are `snake_case`. Suites end in `_tests.zig`; helpers and fixtures
  do not.
- One suite per subsystem. A suite that needs its own fixtures, harness, or
  build root gets a subdirectory instead of a longer file name; the existing
  flat suites stay flat.
- Test names read `"<area>: <behavior>"`, for example
  `"core: bitset pool acquires and releases slots"`. Fuzz names start with
  `fuzz: ` because the dedicated fuzz steps select them by name filter.
- Suites reach library code through the `test_support` module
  (`@import("test_support")`) and never import `src/` by relative path. The
  build graph keeps the support roots in `src/test_support.zig` and
  `src/fuzz_support.zig`.

## Adding a suite

1. Add `tests/<area>_tests.zig`.
2. Import it from `tests/main.zig`. Gate an optional suite the way the SQL and
   SQLite blocks do (`@import("module_options").sql`, `.sqlite`) or the way the
   OS-gated block does (`@import("builtin").os.tag`).
3. For a new optional protocol suite, add a case to the table in
   `builds/protocol_modules.zig` instead of importing it from `main.zig`.
4. Run `zig build test`.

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
- Optional features: `-Dproto=true`, `-Dgrpc=true`, `-Dsql=true`,
  `-Dsqlite=true`.

## Packaging

`build.zig.zon` `.paths` ships `src`, never this directory, so a `zig fetch`
consumer receives a minimal Zig and C source set.
`scripts/check_package_paths.sh` proves it: it archives the tracked tree, fetches
it as a package, and fails when the fetched archive contains `tests`,
`src/tests`, or `src/test.zig`.

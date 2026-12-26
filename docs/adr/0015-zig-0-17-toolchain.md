# 0015. Zig 0.17 toolchain and libxev integration branch

- Status: Accepted
- Date: 2026-12-04
- Release: 2.5.0
- Related: [libxev fork policy](0005-libxev-fork.md),
  [maintained dependency forks](0006-dependency-forks.md)

## Context

Zig 0.17 changes the build runner, compiler-facing interfaces, and package
cache layout. The maintained libxev mirror has an upstream Zig 0.17 migration.
Earlier releases depend on a separate downstream tree and retain their
original compiler and dependency pins.

## Decision

Use Zig 0.17.1 for the 2.5.0 source package, Nix shell, workflows, and direct
consumer builds. Use `fast` and `safe` optimization values. The paired
benchmark continues to build its baseline with the baseline's compiler.

Keep `uwz/zig-0.16` intact. Carry the IOCP and kqueue fixes to `uwz/zig-0.17`
from the reviewed upstream mirror commit. Require a published full commit and
the existing provenance gates before activating the integration pin.

Keep C translation in the target-matched build graph. The existing
`addTranslateC` steps continue to supply the translated C interface. Zig 0.17
uses LLVM 22, so its Nix development shell supplies the matching
`compiler-rt`. Consumer and C ABI checks use the same compiler as the library.

The pinned Skills CLI installs `zig-0-17` and removes `zig-0.16`. Frozen
restore uses byte-identical project snapshots for the existing adaptations of
`test-driven-development` and `using-agent-skills`.
[Adapted skill sources](https://github.com/farbenbuilds/uWebZockets/tree/a137f82d54bb955ff93e4efa10b4d43d86a4c8db/.agents/skills)

## Migration boundaries

- **Build and packages.** The split between the configurer and maker changes
  how paths and file inputs are recorded. The build uses cache paths for
  dependency roots, declares BoringSSL's source list with
  `dependOnFileContents`, and passes script paths as file arguments. Test
  steps that use a loader follow the new runner protocol. Build options use
  `std.lang.Optimize` and the lowercase optimization values. Nix passes
  zon2nix's pinned package tree through `--system`.
- **Language and allocation.** The port uses `@splat` for repeated array
  values, `@backingInt` and `@fromBackingInt` for enum backing values, and
  the new pointer, struct, and error-set reflection fields. Enum iteration
  uses `std.meta.tags`. Bitsets use `.empty` and `.full`. Sentinel-terminated
  copies use `Allocator.dupeSentinel`. Allocator-backed APIs take
  `std.mem.Allocator`. The arena lifecycle test uses the deprecated
  `DebugAllocator` to detect leaked allocations.
- **I/O, networking, and threads.** Socket test helpers submit
  `.net_read` and `.net_write` through `std.Io.operate` and handle the
  returned operation results. The maintained libxev port carries the
  backend changes. Workers use `std.Thread.spawn` with per-worker I/O
  contexts. Cross-compilation verifies the Windows and
  macOS build paths. Native gates exercise callbacks and socket
  lifecycle behavior.
- **C translation and ABI.** Zig 0.17.0 removed `@cImport` and deprecated
  `addTranslateC`. Target-matched `addTranslateC` steps produce the BoringSSL,
  lsquic, libdeflate, and zlib bindings, plus SQLite bindings when enabled.
  The C shim updates its internal table
  initialization and opcode conversion. The installed header and C/C++
  consumer fixtures verify the exported API and calling conventions.
- **Coverage.** LLVM 22 is the compiler-rt baseline. The OSS-Fuzz shim
  registers the Zig coverage counter sections with external libFuzzer.
  The release gates check both the coverage objects and the linked
  harnesses.

## Evidence required to accept

Resolve the candidate from the maintained `uwz/zig-0.17` branch and verify
mirror equality and all four dependency views. Run the compiler, sanitizer,
consumer, protocol, native Windows, and benchmark gates on the release source.
Keep the toolchain change separate from the gRPC commits so it can be reverted
independently.

See the [Zig 0.17.0 release notes](https://ziglang.org/download/0.17.0/release-notes.html),
which also cover the 0.17.1 patch release, and the
[dependency ledger](../dependency_forks.md) for the migration and
retained fork fixes.

---
name: uwebzockets-workflow
description: Master high-performance workflow integrating all specialized skills for the µWebZockets project.
---

# µWebZockets High-Performance Master Workflow

This document outlines the unified workflow combining the specialized skills in
`.agents/skills/*` with the repository-local `graphify` integration to build a
blazingly fast, zero-allocation WebSocket/HTTP library.

Route work by phase (`using-agent-skills`): load the narrowest skill set that
fits the current step and never stack processes that do not apply.

## 1. Mindset & Optimization (`ponytail`, `caveman`, `dod`, `functional-programming-fundamentals`)
- **Functional & Pure (No OOP)**: Zero Object-Oriented Programming allowed. Emphasize pure functions, explicit state passing, and immutability where it doesn't cost performance. Never bind state and behavior into "classes".
- **Anti-Slop Gate**: `CODING_CONVENTION.md` sections 7 and 8 are mandatory. No `anytype` at module boundaries when the type set is known, no inline anonymous union payloads or callback fields, no `std.debug.print` outside tests, no dead code or TODO markers, no forwarding wrappers, and no weakening of lints or tests. Run `sh scripts/check_conventions.sh` before review.
- **Data-Oriented Design (`dod`)**: Performance starts with memory. Group data by access pattern, not by object. Use Struct of Arrays (SoA) to maximize CPU cache utilization and minimize pointer chasing. Functional pipelines must operate over these DOD-optimized structures without allocating.
- **Ponytail Mode (`ponytail`)**: Embrace extreme laziness and simplicity. Ask "Do we even need this?" before writing any code. Prefer native Zig language features over dependencies. Keep solutions minimal.
- **Caveman Mode (`caveman`)**: Keep communication dense and concise. High signal-to-noise ratio in documentation, commit messages, and PRs.

## 2. Core Architecture (`zig-0-17`, `zig-tiger-style`)
- **Zero-Allocation Hot Paths**: The request/response cycle must not allocate memory dynamically. Allocate contiguous fixed-capacity connection, message, and output storage during application startup and reuse it for every callback.
- **Event Loop & Dependencies**: Track `farbenbuilds/libxev`,
  `farbenbuilds/lsquic`, and `farbenbuilds/h1spec` as the maintained
  downstream forks. Upstream is read-only, pins use full 40-hex commits or
  submodule gitlinks, and local `patches/` plus `vendor/lsquic_overlay` are
  deleted ([policy](docs/dependency_forks.md)).
- Use Tachyon 0.1.5 (`farbenbuilds/tachyon`) for WebSocket handshake helpers,
  framing and message policy. Access its transitive `tachyon.zslay.Conn` for
  staged reads. Keep input and output disjoint and bounded. Preserve no
  context takeover and no per-message allocation. Follow the
  [codec and window rules](CODEBASE.md#websocket).
- **Zig 0.17 Primitives (`zig-0-17`)**: Strictly adhere to the supported `std.Io` interfaces. The repository floor is Zig 0.17.1; the skill's 0.17.0 title covers the 0.17.x API family and its vendored file is never hand-edited.
- **TigerStyle (`zig-tiger-style`)**: Safety > Performance > Developer Experience. Simple explicit control flow, split compound conditions and assertions, positive invariants, bounded loops and recursion, in-place initialization for large structs, and explicit capacity and bounds. `CODING_CONVENTION.md` section 9 records the alignment and the repository overrides that win: `snake_case` naming, no OOP, and functional purity.

## 3. Implementation & Build (`zig-best-practices`, `zig-comptime`, `zig-build-system`)
- **Idiomatic Zig (`zig-best-practices`)**: Follow standard Zig naming, error handling (native error sets), and explicit memory management. Combine with our Linux-style coding conventions (early returns, minimal indentation, and strictly Linux file naming `snake_case`).
- **Compile-Time Evaluation (`zig-comptime`)**: Use `comptime` for application capacities, storage sizing, and specialization. Keep route lookup in the fixed-capacity runtime radix structure so applications can register routes during startup.
- **Build Infrastructure (`zig-build-system`, `nix-best-practices`)**: Write lean `build.zig` scripts. Utilize Nix for reproducible developer environments to ensure identical cross-platform builds.

## 4. FFI, C/C++ Ecosystem & Cross-Compilation (`zig-cinterop`, `zig-cross`, `gcc`, `c-systems-programming`, `cpp-coding-standards`, `cpp-modules`)
- **C Interoperability (`zig-cinterop`)**: Integrate `BoringSSL`, `lsquic`, `libdeflate`, and `zlib`. Prefer using `translate-c` to convert headers to Zig for improved type safety and faster compilation over raw `@cImport`.
- **C/C++ Build Orchestration (`gcc`, `c-systems-programming`)**: Compile pinned C and C++ dependencies directly with Zig's `zig cc` and `zig c++` toolchain from `builds/*.zig` source lists. Keep generated artifacts pre-generated under `vendor/` so no external generator runs at build time.
- **Low-Level C/C++ (`c-systems-programming`, `cpp-coding-standards`, `cpp-modules`)**: Apply strict modern C/C++ standards when modifying or wrapping any native code, utilizing C++20 modules where applicable, and understanding low-level OS interaction.
- **Targeting (`zig-cross`)**: Ensure the library can cross-compile flawlessly to diverse target architectures using Zig's native cross-compilation toolchain.

## 5. Debugging & QA (`zig-testing`, `zig-debugging`, `zig-compiler`)
- **Zero-Leak Testing (`zig-testing`)**: Use `std.testing.allocator` whenever the code under test owns allocations. Exercise fixed-buffer paths with caller-owned storage, malformed-input corpora, Autobahn, and h1spec compliance tests.
- **Compiler Optimization (`zig-compiler`)**: Distinguish between `fast` and `safe`. Always ensure safe runtime checks during development, optimizing to `fast` only for proven hot paths.

## 6. Engineering Process (`using-agent-skills`, `interview-me`, `idea-refine`, `grill-me`, `grilling`, `improve-codebase-architecture`, `codebase-design`, `domain-modeling`, `spec-driven-development`, `planning-and-task-breakdown`, `incremental-implementation`, `test-driven-development`, `context-engineering`)
- **Route first (`using-agent-skills`)**: Identify the phase before acting; a bug fix does not need a spec, a new protocol surface does.
- **Test first (mandatory)**: Write tests before implementing anything. Write the failing test, confirm the failure, implement, then run the full gates. A behavior change without failing-test evidence is rejected, and behavior-preserving refactors add characterization coverage where feasible.
- **Refine the ask (`interview-me`, `idea-refine`)**: When a requirement is underspecified, close the gap before designing anything.
- **Grill the design (`grill-me`, `grilling`)**: When a plan is expensive or hard to reverse, walk the design tree in rounds until every branch is settled. Use plain `Q1`/`->` labels, not emojis.
- **Deepen the architecture (`improve-codebase-architecture`, `codebase-design`, `domain-modeling`)**: Scan hot paths for shallow modules and propose deep-module seams; keep the report in the OS temp directory, speak the `codebase-design` vocabulary, and record only resolved terms in `GLOSSARY.md`.
- **Spec the contract (`spec-driven-development`)**: For new surfaces write the observable contract first: capacities, error names, ownership, RFC clauses, platform matrix.
- **Slice the work (`planning-and-task-breakdown`, `incremental-implementation`)**: Land thin, verifiable slices; never mix a refactor with a protocol change.
- **Prove behavior (`test-driven-development`)**: New behavior starts as a failing test under `tests/`; bug fixes start as a failing reproduction. RED, then GREEN, then refactor, using the project's own commands.
- **Engineer context (`context-engineering`)**: Keep sessions scoped; reload `AGENTS.md`, `CODEBASE.md`, and the owning module before cross-cutting edits.

## 7. Quality, Security & Performance (`code-review-and-quality`, `thermo-nuclear-code-quality-review`, `doubt-driven-development`, `debugging-and-error-recovery`, `security-and-hardening`, `performance-optimization`, `observability-and-instrumentation`, `code-simplification`, `constraint-driven-development`)
- **Review before merge (`code-review-and-quality`)**: check correctness, ownership, tests, docs, and gate integrity, in that order.
- **Run the deep quality lens (`thermo-nuclear-code-quality-review`)**: on structural diffs, look for code-judo restructurings that delete complexity. This supplements the standard review and never overrides project gates; the 1000-line threshold is a flag, not a mechanical split.
- **Doubt the hard parts (`doubt-driven-development`)**: Crypto, C ABI, framing, completion ordering, and release changes get a fresh-context adversarial pass before landing.
- **Debug to root cause (`debugging-and-error-recovery`)**: reproduce, isolate, fix, and prevent; never paper over a failure with a retry.
- **Harden (`security-and-hardening`)**: threat-model every input boundary (TLS, HTTP, WebSocket, QUIC, C ABI) for smuggling, injection, replay, timing, and exhaustion; fail closed.
- **Measure (`performance-optimization`)**: prove hot-path claims with the benchmark contract and allocator evidence, never with assertions.
- **Instrument (`observability-and-instrumentation`)**: counters and timers stay zero-cost when disabled and truthful when enabled.
- **Simplify (`code-simplification`, `ponytail`)**: prefer the smallest correct change; delete code before adding it.
- **Guard the bar (`constraint-driven-development`)**: never lower a gate, threshold, or baseline to land a change.

## 8. Delivery & Documentation (`api-and-interface-design`, `source-driven-development`, `documentation-and-adrs`, `deprecation-and-migration`, `git-workflow-and-versioning`, `ci-cd-and-automation`, `shipping-and-launch`, `untangle-codebase`)
- **Design interfaces (`api-and-interface-design`)**: public surfaces are contracts: fixed capacities, explicit ownership, specific error names, additive evolution.
- **Cite sources (`source-driven-development`)**: ground RFC and upstream API decisions in the pinned specs and headers, not memory.
- **Record decisions (`documentation-and-adrs`)**: non-obvious choices land in `CODEBASE.md`, `docs/`, or `CHANGELOG.md`, not buried in code comments.
- **Migrate deliberately (`deprecation-and-migration`)**: removals ship with a migration path, a changelog entry, and a consumer rebuild.
- **Version atomically (`git-workflow-and-versioning`)**: one logical change per commit, conventional prefixes, synchronized version surfaces.
- **Automate (`ci-cd-and-automation`)**: workflows stay pinned, deterministic, and cache-correct; never weakened to pass.
- **Ship (`shipping-and-launch`)**: releases follow the documented checklist, and rollback precedes announcement.
- **Untangle (`untangle-codebase`)**: use the on-demand whole-codebase refactor pass for hidden links, needless links, surplus code, and special cases. Record its decision log outside the repository; behavior stays identical apart from fixed defects and every slice runs the project gates.

## 9. Knowledge Graph (`graphify`, every client)
- Ask the graph first: for architecture, file-relationship, or "how does X work" questions, use the `graphify` MCP tools or `graphify query` against `graphify-out/graph.json` instead of re-scanning the tree.
- After modifying code, run `graphify update .` (AST-only, no API cost). A full semantic rebuild runs only on explicit request (`/graphify`).
- `graphify-out/` is generated and git-ignored; do not commit it.
- Treat graph answers as navigation hints and confirm behavior in the source.
- The skill is vendored under `.opencode/skills/graphify/`, `.codex/skills/graphify/`, `.claude/skills/graphify/`, and `.agents/skills/graphify/`; the MCP entries live in `.opencode/opencode.json`, `.codex/config.toml`, and `.agents/mcp_config.json`. A missing graph never breaks a session: the plugins stay silent until `graphify update .` builds one.

## 10. Multi-Agent Work (`orca-cli`, `orchestration`)
- Multi-agent work runs through Orca worktrees, Orca agent launches, and `orca orchestration` (`worker-start`, `send`, `task-update`, `worker_done`). There is no terminal-multiplexer assumption.
- The 13-role roster lives in `.opencode/agents/`, `.codex/agents/`, `.claude/agents/`, and `.agents/agents/`; `AGENT_DIRECTORY.md` is the roster map and `AGENTS.md` owns the architect -> developer -> reviewer -> integrator sequence.

## 11. Vendored Skill Overrides
- **Project rules win**: `AGENTS.md` and `CODING_CONVENTION.md` outrank every vendored skill default.
- **TigerStyle overrides**: `zig-tiger-style` supplies Safety > Performance > Developer Experience, but `snake_case` naming, no OOP, functional purity, and the pinned C/C++ toolchain win. See `CODING_CONVENTION.md` section 9.
- **Manual-only passes**: `improve-codebase-architecture`, `grill-me`, `thermo-nuclear-code-quality-review`, and `untangle-codebase` are opt-in. Run them only when requested, by reading their `SKILL.md`; do not auto-load them for every task.
- **No emojis**: the `grilling` template's emoji markers become plain `Q1` and `->` labels. Architecture report badges become `[strong]`, `[worth exploring]`, and `[speculative]`.
- **Scratch artifacts**: architecture reports go to the OS temp directory and are never committed. `GLOSSARY.md` is created only when a domain term is actually resolved; until then `CODEBASE.md` is the vocabulary source.
- **Review is additive**: `thermo-nuclear-code-quality-review` and `improve-codebase-architecture` produce candidate findings. They do not edit production code, lower gates, or override specialist ownership.
- **No JS toolchain creep**: this repository has no JS/TS lint policy. Zig source and its build graph stay on `zig fmt` and `scripts/check_conventions.sh`.

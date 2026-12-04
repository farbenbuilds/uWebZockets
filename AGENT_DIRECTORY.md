# µWebZockets Agent Directory

`AGENTS.md` is the canonical rule set. This file is the roster map: it records
every role, what it owns, what it may do, and where each client keeps its
definition. The roster is 13 roles: four workflow roles and nine domain
specialists.

## Client definitions

| Client | Roster location | Frontmatter |
| --- | --- | --- |
| OpenCode | `.opencode/agents/<name>.md` | `description`, `mode: subagent`, optional `permission` |
| Codex | `.codex/agents/<name>.toml` | `name`, `description`, `sandbox_mode`, `developer_instructions` |
| Claude Code | `.claude/agents/<name>.md` | `name`, `description`, `tools`, `model: inherit` |
| Google Antigravity | `.agents/agents/<name>.md` | `name`, `description`, `tools`, `mainAgent`, `subagent`, `model`, `commandExecutionPolicy`, `skills` |

`.opencode/agents/` and `.codex/agents/` are the source of truth for the role
bodies. `.claude/agents/` and `.agents/agents/` mirror them, so a role change
lands in all four locations in one commit. The OpenCode roster pins
`opencode-go/deepseek-v4.1-flash#max` (DeepSeek V4.1 Flash 1017); Claude Code
and Antigravity use `model: inherit`, and Codex uses its configured default.
Every Orca dispatch for these roles passes the same OpenCode model explicitly.

## Workflow roles

| Role | Owns | OpenCode permission | Codex sandbox | Claude Code tools |
| --- | --- | --- | --- | --- |
| `architect` | Scoped plans, ownership boundaries, acceptance criteria, and the failing test each slice needs. Never implements. | `edit: deny` | `read-only` | `Read, Grep, Glob, Bash` |
| `developer` | The assigned slice only, inside the architect's scope. | default (write) | `workspace-write` | `Read, Grep, Glob, Bash, Edit, Write` |
| `reviewer` | Independent review of the diff and its evidence: correctness, ownership, security, compatibility, tests, conventions, scope. | `edit: deny`, `bash` denied except `git diff*` and `git status*` | `read-only` | `Read, Grep, Glob, Bash` |
| `integrator` | Ownership overlaps, finding routing, final combined diff, required verification, delivery summary. | default (write); no commit, push, PR, or publish unless requested | `workspace-write` | `Read, Grep, Glob, Bash, Edit, Write` |

## Domain specialists

| Role | Owns | Codex sandbox |
| --- | --- | --- |
| `build_vendor` | `build.zig`, `build.zig.zon` and its generated views, `builds/`, `vendor/`, `flake.nix`, `scripts/`, `.github/workflows/`, sanitizer modes, cross-compilation, release metadata, and the maintained libxev, lsquic, and h1spec fork policy. | `workspace-write` |
| `crypto_tls` | `src/crypto/` (TLS context, non-blocking handshake, `subtle`, kTLS key material), `init_https`/`init_http3` context policy, ALPN, certificate loading, secure zeroing, constant-time comparison. | `workspace-write` |
| `dx_router` | `src/router/` and `src/rpc/`, `src/root.zig` exports, `examples/`, capacity limits, route registration semantics, package-consumer API compatibility. | `workspace-write` |
| `ffi_edge` | `src/c_api.zig`, `include/uWebZockets.h`, `src/ffi/`, `src/edge/`, `src/edge_wasm.zig`, C/C++ consumer compatibility, error-code stability, edge exported-handle behavior. | `workspace-write` |
| `http_protocol` | `src/http/` and `src/http2/`: incremental parser, request/response writers, chunked framing, JSON body helpers, multipart, cookies, static files, middleware, HTTP/2 frame state machine, HPACK codec. | `workspace-write` |
| `quic_h3` | `src/quic/`: lsquic engine, stream header sets, packet-boundary inspection, RFC 9114 validation, RFC 9220 extended CONNECT, WebTransport draft-16 wire helpers, QPACK policy, `listen_udp`/`init_http3` integration. | `workspace-write` |
| `transport_io` | `src/core/` and `src/xdp/`: libxev event loop, connection pools, timers, TCP/TLS connection state machine, UDP/QUIC transport, SIMD byte-scan primitives, kTLS syscalls, AF_XDP, completion ordering, shutdown draining, write-ring backpressure. | `workspace-write` |
| `verification` | `tests/`, `fuzz/`, `oss-fuzz/`, `.clusterfuzzlite/`, `tests/autobahn/`, `tests/h1spec/`, `tests/sanitizers/`, `tests/c_api/`, `tests/package_consumer/`, `benchmarks/`, sanitizer matrices, HTTP/3 interop, and the gate reports. Owns the harness and the report, never the production fix. | `workspace-write` |
| `ws_protocol` | `src/ws/`: RFC 6455 framing, handshake validation, SIMD masking, streaming UTF-8, RFC 7692 permessage-deflate, backpressure streams, bounded pub/sub, Autobahn failures, close-code handling. | `workspace-write` |

## Shared rules for every role

- `AGENTS.md` and `CODING_CONVENTION.md` are binding. Read the owning role's
  instruction before editing inside its boundary.
- Write tests before implementing anything: failing test first, confirm the
  failure, implement, then run the full gates.
- Load `zig-tiger-style` and `zig-0-17` for Zig work; repository overrides apply
  first.
- Multi-agent work runs through Orca worktrees, Orca agent launches, and
  `orca orchestration`. Load `orca-cli` and `orchestration`.
- When `graphify-out/graph.json` exists, start every codebase question with
  `graphify query`, and run `graphify update .` after code changes.
- Report commands actually run with their outcomes; never claim an unrun check
  passed and never weaken a gate.

# 0029. Expose selected HTTP handlers as MCP tools

Accepted for the 2.14.0 implementation on 2026-12-27.

## Context

An agent needs a small, machine-readable set of operations. Publishing the
entire HTTP router would expose routes that have no tool contract. A second
set of handlers would have to reproduce middleware, authorization, error
mapping, tracing and shutdown. An outbound HTTP hop would add a connection
and a second set of resource limits to each local call.

The roadmap requires initialization, a session identifier, cancellation
and tool discovery. The [2025-11-25 transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)
and its 2025-06-18 predecessor support this session model.

## Decision

Enable `uz.mcp` explicitly on native Zig builds. Let applications associate
immutable OpenAPI metadata with an existing method and route template.
Require a separate tool opt-in. Build one fixed catalog per worker before
listening. Reject conflicting names, invalid schemas and unsupported routes
at registration. Match each synthetic request back to its exact template
and run the router's middleware before invoking the existing handler. A
JSON-RPC route must pin a procedure to expose that procedure as a tool.

Application callbacks authenticate every HTTP request, narrow visibility
and authorize destructive operations. The session table binds an opaque
identifier to a public principal and protocol revision. A session provides
neither access rights nor CSRF protection. Use worker-local request budgets,
a bounded response sink and a public error mapping. Limit telemetry to
registered names, public principals, worker-generated correlation numbers,
fixed outcome labels and timing.

Use the [worker lifecycle](0012-worker-module-lifecycle.md), timing wheel
and existing SSE pool. One outstanding invocation owns the synthetic request,
retained bytes, abort signal and response token for its session. Finish
the child span and audit once. Retire the token and release its storage
before closing a stream can wake another request. During
[drain](0027-graceful-drain.md), stop admission and cancel pending work
before releasing session or transport storage.

## Consequences

Clients need worker affinity across connections. The catalog fits one
response. Async tools require a working event stream. Slow subscribers
disconnect and must rediscover tools. No replay buffer, cross-worker
session map or background client is introduced. Applications own successful
result redaction and the policy for operations triggered by a model.

The [MCP contract](../mcp.md) records supported versions, limits and
handler lifetimes. Resources, prompts, stdio, stateless revisions and a C
API need separate decisions. The [module matrix](../modules.md) checks
that the disabled and unused server disappears from the consumer and that
the C exports remain stable. The [loopback check](../../scripts/check_mcp.py)
and [Zig tests](../../tests/mcp-test) exercise the session and invocation
contracts.

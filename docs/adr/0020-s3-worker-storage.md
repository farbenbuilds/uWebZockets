# 0020. Worker-owned S3 requests and TLS allocation

Implemented in the 2.10.0 candidate on 2026-12-27. The request-time
BoringSSL allocation exception is proposed and awaits maintainer approval.

## Context

Object data can be much larger than the HTTP client's fixed response
buffer. A worker must continue to serve other connections during an upload,
a download, or a retry delay. The HTTP client currently owns a single
request per connection. It verifies a DNS name against an explicit trust
store while dialing a numeric peer.

## Decision

Enable [S3](../s3.md) only on native builds that select `-Ds3=true`.
Keep the first API in Zig. One `S3` value belongs to one worker and admits
one logical operation, including any scheduled retry. A second submission
returns `Busy` immediately. The worker owns its TLS context, HTTP slot,
timer, signing storage and response metadata. The caller owns credentials,
object data, list output, completion XML and any callback state.

Reuse the HTTP client's request head for staging producer chunks after
the header write drains. Compact the response buffer after delivering each
decoded GET prefix. Keep non-200 bodies buffered so an error document cannot
be written to an object sink. The slot remains occupied until the socket,
timer and their cancellation callbacks are finished. This permits the
application completion callback to submit the next operation.

Use the existing scheduler for retry delays. An absolute deadline bounds
all attempts. Reject automatic replay after a producer or sink has been
used. Never resolve or dial a redirect target.

## Allocation and release decision

The Zig request path takes no allocator. Request preparation, SigV4,
presigning and response decoding use bounded storage. The transport creates
a BoringSSL session and a BIO pair per connection. TLS setup and record
handling can use the C heap during an operation. Every retry opens a fresh
connection. The strict zero-allocation requirement for the entire HTTPS
operation therefore remains open.

The proposed exception covers only BoringSSL allocations inside the existing
verified transport. It permits no new Zig heap use, credential discovery,
hidden worker pool or unbounded payload buffer. It does not change any SQL
allocation decision. Review this exception again when the outbound client
supports pooling. Reusing a socket alone cannot establish that TLS record
handling is allocation-free.

## Verification

- `zig build s3-allocations -Ds3=true` inspects the standalone codec object
  for allocator references and limits its external dependencies. It cannot
  measure code inside the linked C functions.
- A local Linux x86-64 probe counted calls to `malloc`, `calloc` and
  `realloc` with the pinned BoringSSL build. Preparing a signed PUT and
  presigning a GET made no observed allocations on the first call or in
  1,000 more pairs. The probe detected `OPENSSL_malloc` and allocations
  during `SSL_new` with an existing context. This measurement covers those
  inputs and that build only.
- The chained worker test exhausts the caller's fixed allocator before the
  first submission, checks cleared signature storage, and reuses the slot
  for four consecutive operations.
- The [S3 gates](../../CI_CD_PIPELINE.md#s3-gates) exercise the real client
  against a TLS peer, inspect downstream symbols and support disposable
  MinIO. Review of the proposed allocation exception remains a release
  decision independent of these checks.

# 0025. Standalone Protobuf and gRPC on HTTP/2

- Status: Accepted
- Date: 2026-12-02
- Release: 2.5.0

## Context

Protobuf is useful for gRPC and OTLP consumers. Each can use the wire codec
independently, including in programs without an HTTP server. The existing
HTTP/2 request body callbacks expose a response only at the end of the input.
Bidirectional RPC needs to send while the client is still writing.

## Decision

Publish `uz.proto` as a standalone opt-in package module. Schemas declare
numbered fields on Zig structs, and encoding and decoding work in bounded
caller-owned storage. Use a single codec from `uz.grpc` and future OTLP
tracing. Keep application schemas and Protobuf out of the core import graph.

Publish `uz.grpc` as an opt-in package module using the generic HTTP/2 profile
interface. The profile borrows request data during callbacks and owns bounded
per-call memory carved from the server startup slab. A generation-checked
stream handle uses the HTTP/2 writer and flow-control accounting for initial
headers, DATA prefixes, and final trailers. The core delivers reset or close
through the same lifecycle as normal stream completion.

Each RPC method declares its request and response cardinality. The profile
reassembles bounded input messages and queues one outgoing message per call.
An application can resume production on writable notification. gRPC status
and optional escaped diagnostics travel in the terminal header block.

## Consequences

Applications choose their Protobuf schemas and per-call memory limits. Core
HTTP routing uses the existing path for requests the profile declines. Modules
disabled or unreferenced by a package consumer add no codec or gRPC symbols.
The C ABI remains core-only. The OTLP payload vector tests codec reuse while
the exporter remains part of the tracing milestone.

The protocol guides describe dependency direction, storage, limits, and
interop commands. [Protobuf](../proto.md) · [gRPC](../grpc.md)

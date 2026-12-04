# Native gRPC profile contract

Enable `-Dgrpc=true` when consuming the package. Import the optional
`uz.grpc` module and the standalone `uz.proto` codec. The HTTP/2 server
exposes a generic stream profile used by both prior-knowledge h2c and
TLS with ALPN `h2`. The profile owns matching requests before HTTP routes
and middleware run.

`grpc.Service` holds up to 256 immutable, case-sensitive
`/package.Service/Method` registrations. The service, methods and any
application contexts must outlive the workers. Each profiled worker requires
startup storage of at least `profile.state_size` per HTTP/2 stream.
[Application guide](https://github.com/farbenbuilds/uWebZockets/wiki/grpc)

## Request and callback lifecycle

- The accepted content types are `application/grpc` and
  `application/grpc+proto`. Requests use `POST` and the registered path.
- An admitted call receives `.open` with borrowed HTTP headers, then
  `.message` for each complete protobuf payload. The adapter accepts DATA
  boundaries anywhere in the five-byte prefix or body.
- Unary and server-streaming calls require exactly one input message. Its
  callback runs once the request ends and cardinality has been checked.
  Client-streaming and bidirectional calls deliver messages before request
  completion and permit empty input streams.
- `.half_close` announces the peer's request end when the call is still
  executing. The application can continue to send responses afterward.
- `.completed` means the HTTP/2 stream closed normally after queueing
  terminal headers. Either a successful or an error status may have been
  sent. `.cancelled` reports reset or connection loss. The handler receives
  exactly one of these terminal events for each admitted call and must
  release any work it started. Neither terminal event can send.

The handler has the named signature `fn (*grpc.Call, grpc.Event) void`.
The call, request and message slices are borrowed for the callback. Place
per-call state in `call.state`, a zeroed 16-byte-aligned buffer sized by
`Service.context_bytes`. Decode messages with the bounded `uz.proto`
codec. Copy any bytes that a handler must retain. Each method also has
an optional context pointer for worker-owned dependencies.

## Response, queue and limits

`call.send` copies one encoded message into a staging slot.
`call.send_proto` encodes an explicit Zig schema directly into that slot.
A callback can stage one message. Retry after `.writable` if the slot is
occupied. The slot drains only as HTTP/2 can queue DATA, and the next
`.writable` callback can stage a further message. An input callback waits
while a staged reply cannot drain, preserving message order without a
second application queue. Methods that take a single request may send only
after that message has been validated at the request end.

Call `call.finish(status, message)` once. It drains preceding DATA before
committing `grpc-status` and optional `grpc-message` in final HEADERS.
Unary and client-streaming OK responses require one response message.
Streaming responses may contain zero or more. Status messages accept up to
256 UTF-8 bytes before percent encoding, with a fixed fallback for invalid
or oversized text. Immediate gRPC errors use trailers-only HTTP 200.
Unsupported media uses HTTP 415. Invalid inbound framing maps to
`INTERNAL` and inbound size or count exhaustion maps to
`RESOURCE_EXHAUSTED`. Missing or extra messages on single-request methods
return `UNIMPLEMENTED`.

`max_message_bytes` bounds each encoded and decoded message.
`max_messages_per_stream` bounds the message count in each direction.
The configured HTTP/2 stream capacity also bounds active calls per
connection. Every H2 stream slot in a profiled listener reserves the
reported stride at startup, including two message buffers plus one for
decompression when enabled. Size the connection and stream counts
together. The default is eight concurrent streams per connection. Set
`-Dh2-max-streams=128` when building the HttpArena profile, which can open
100 streams before reading the server settings. The adapter uses only the
storage reserved at startup on the request path.

Compression is opt-in through a caller-provided, bounded `grpc.Codec`.
Incoming compressed messages require a matching `grpc-encoding`.
`call.send_compressed` requires a compressor and matching
`grpc-accept-encoding`. Each message has an independent compression
context. Use `call.send` or `call.send_proto` for uncompressed messages.

The native profile covers protobuf over HTTP/2. Authentication, automatic
server deadlines, application metadata interpretation and protobuf
descriptor or reflection services are outside this profile. The request
headers are available to the method at `.open`.
[gRPC over HTTP/2](https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-HTTP2.md)

The [CI matrix](../CI_CD_PIPELINE.md#protobuf-and-grpc-gates) covers the wire
contract and all four call modes over h2c and TLS.

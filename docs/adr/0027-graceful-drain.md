# 0027. Bounded worker drain and Linux listener takeover

Accepted on 2026-12-27 for 2.9.0.

## Decision

A running TCP worker owns a single monotonic deadline for all connections.
The first shutdown request stops acceptance, disarms external watchers and
starts the [drain window](../../src/core/drain.zig). Subsequent requests
cannot extend it. The default grace period is 5,000 ms. Zero requests
immediate teardown. Startup rollback, a fatal service failure and cleanup
outside a running loop also use immediate teardown.

The worker keeps its scheduler and services available while admitted work
finishes. It polls only during drain or service lifecycle transitions.
When the grace period expires it cancels the remaining TCP work. The worker
still waits for completion ownership to return before releasing slots and
stopping services. The deadline bounds cooperative drain time. A blocking
application callback can delay the loop and process exit. QUIC
keeps its own cooldown and UDP completion lifecycle.

## Protocol boundaries

- A TCP accept that wins cancellation can deliver its first request. This
  includes fragmented protocol detection and a TLS client waiting to send
  HTTP/1.1 after ALPN. An idle keep-alive closes. An active HTTP/1 response
  finishes without dispatching another pipelined request. Uncommitted
  headers carry one `Connection: close` field. Already sent headers stay
  unchanged. An SSE writer finishes its chunked response when space permits.
- HTTP/2 freezes the last admitted peer stream ID for `GOAWAY(NO_ERROR)`.
  Later streams are refused while earlier streams retain flow control and
  response delivery. A blocked GOAWAY retains its boundary. Up to eight
  PING or SETTINGS acknowledgements can wait in order during drain.
  Exhaustion returns `PendingAckCapacityReached` and terminates the
  connection. Existing stream and reset limits still apply.
- A WebSocket stops accepting application sends, queues Close 1001 and
  waits for the peer Close or the deadline. An HTTP/2 tunnel sends its Close
  after GOAWAY. The transport flushes final bytes, including pending TLS
  records, before releasing an orderly connection.

## Listener ownership

`App.listen_systemd` accepts the Linux
[socket activation convention](https://man7.org/linux/man-pages/man3/sd_listen_fds.3.html)
for one to four consecutive listening IPv4 or IPv6 TCP sockets starting at
descriptor 3. `LISTEN_PID` must match the process. The worker checks the
whole set before registering accepts and uses the app's TLS policy for all
listeners. It sets close-on-exec and enables nonblocking I/O where required
by epoll. Nonblocking status is shared with other copies of that socket.
The manager retains its descriptors and accept queues across worker exits.
Use this mode when the queue must survive a failed replacement startup.

`App.listen_rolling` reserves a Linux `SO_REUSEPORT` group for one incumbent
and one replacement under the same effective UID. Both must opt in. The
[`SO_ATTACH_REUSEPORT_CBPF` selector](https://man7.org/linux/man-pages/man7/socket.7.html)
directs new connections to the second listening socket. Linux moves it to
index zero when the first socket leaves. A single socket receives all flows.
The group omits `TCP_DEFER_ACCEPT` so a connected peer can reach the worker
before sending data. Selector setup failure fails the bind. Ordinary
`listen_reuse_port` and cluster workers retain kernel load balancing.

Routing can change as soon as the replacement listens, before services
start. Prepare dependencies first, confirm that the replacement serves
requests before stopping the incumbent, and let it exit before starting
another replacement. Each listener owns its own
[pending connections](https://docs.kernel.org/networking/ip-sysctl.html).
This mode cannot guarantee delivery across startup failure, arbitrary
in-flight handshakes, exhausted queues or a missed grace deadline.

## Evidence

The [Linux process test](../../scripts/check_rolling_restart.py) measures
loss during successful, capacity-bounded handoffs. It never retries a
request. The [verification matrix](../../CI_CD_PIPELINE.md) also covers
native platform gates. Cross-compilation alone cannot validate kernel
completion ordering.

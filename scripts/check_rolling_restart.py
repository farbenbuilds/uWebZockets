"""Linux process test for overlapping listeners, signal delivery and drain."""

import base64
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import select
import signal
import socket
import ssl
import subprocess
import sys
import time


HOST = "127.0.0.1"
TIMEOUT = 8
REQUEST = b"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
CONTINUE = b"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\nExpect: 100-continue\r\n\r\n"


def require(condition, detail):
    if not condition:
        raise AssertionError(detail)


def exec_activated(binary, descriptors):
    # The manager retains its copies while each exec receives fd 3 onwards.
    for target, source in enumerate(map(int, descriptors), 3):
        if source != target:
            os.dup2(source, target)
            os.close(source)
        os.set_inheritable(target, True)
    os.environ.update(LISTEN_PID=str(os.getpid()), LISTEN_FDS=str(len(descriptors)))
    os.execv(binary, [binary])


def wait_ready(process):
    output = bytearray()
    until = time.monotonic() + TIMEOUT
    while b"rolling worker ready" not in output:
        wait = max(0, until - time.monotonic())
        readable, _, _ = select.select([process.stderr], [], [], wait)
        data = os.read(process.stderr.fileno(), 4096) if readable else b""
        require(data, f"worker failed to start: {output!r}")
        output.extend(data)


@contextmanager
def worker(binary, port, label, listeners=(), tls=False):
    env = os.environ.copy()
    for key in ("LISTEN_FDS", "LISTEN_PID", "LISTEN_FDNAMES", "UWZ_EXAMPLE_TLS"):
        env.pop(key, None)
    env.update(UWZ_HTTP_PORT=str(port), UWZ_WORKER=label)
    if tls:
        env["UWZ_EXAMPLE_TLS"] = "1"
    fds = tuple(sock.fileno() for sock in listeners)
    command = [binary]
    if fds:
        command = [sys.executable, "-B", __file__, "--activate", binary, *map(str, fds)]
    with subprocess.Popen(command, pass_fds=fds, env=env, stderr=subprocess.PIPE) as child:
        try:
            wait_ready(child)
            yield child
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=TIMEOUT)
            if child.returncode:
                sys.stderr.buffer.write(child.stderr.read())


def expect_exit(worker_process):
    status = worker_process.wait(timeout=TIMEOUT)
    require(status == 0, f"worker exited with {status}")


def connect(port, tls=None, handshake=True):
    raw = socket.create_connection((HOST, port), timeout=TIMEOUT)
    if not tls:
        return raw
    # The example creates an ephemeral certificate for this loopback process.
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    context.set_alpn_protocols([tls])
    client = context.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False,
                                 do_handshake_on_connect=handshake)
    if handshake:
        require(client.selected_alpn_protocol() == tls, "unexpected ALPN")
    return client


def read_exact(client, length):
    data = bytearray()
    while len(data) < length:
        part = client.recv(length - len(data))
        require(part, f"EOF at byte {len(data)} of {length}")
        data.extend(part)
    return bytes(data)


def read_head(client):
    data = bytearray()
    while not data.endswith(b"\r\n\r\n"):
        require(len(data) < 4096, "oversized response head")
        data.extend(read_exact(client, 1))
    return bytes(data)


def result(client, draining=False):
    head = read_head(client)
    require(head.startswith(b"HTTP/1.1 200 "), head)
    if draining:
        lines = [line.lower() for line in head.split(b"\r\n") if line.lower().startswith(b"connection:")]
        require(lines == [b"connection: close"], head)
    length = next(int(row.split(b":", 1)[1]) for row in head.splitlines() if row.lower().startswith(b"content-length:"))
    body = read_exact(client, length)
    require(client.recv(1) == b"", "unexpected second response")
    return body


def request(port):
    with connect(port) as client:
        client.sendall(REQUEST)
        return result(client)


def requests(port, allowed, count):
    with ThreadPoolExecutor(max_workers=8) as workers:
        replies = list(workers.map(request, [port] * count))
    require(len(replies) == count and set(replies) <= allowed, replies)
    return set(replies)


def signal_under_load(old, port, activated):
    allowed = {b"old", b"new"} if activated else {b"new"}
    seen = set()
    with ThreadPoolExecutor(max_workers=12) as workers:
        futures = [workers.submit(request, port) for _ in range(216)]
        for index, future in enumerate(as_completed(futures), 1):
            seen.add(future.result())
            if index == 56:
                require(b"new" in seen, "successor did not serve traffic before shutdown")
                old.send_signal(signal.SIGINT if activated else signal.SIGTERM)
    require(seen <= allowed, f"fresh requests reached {seen} during handoff")


def open_websocket(stack, port, tls=False):
    ws = stack.enter_context(connect(port, "http/1.1" if tls else None))
    key = base64.b64encode(os.urandom(16))
    ws.sendall(b"GET /live HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
               b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " + key + b"\r\n\r\n")
    require(read_head(ws).startswith(b"HTTP/1.1 101 "), "upgrade refused")
    return ws


def confirm_close(ws):
    mask = os.urandom(4)
    ws.sendall(b"\x88\x82" + mask + bytes([mask[0] ^ 3, mask[1] ^ 233]))
    require(ws.recv(1) == b"", "duplicate Close or extra data")


def frame(kind, flags, stream, payload):
    return len(payload).to_bytes(3, "big") + bytes([kind, flags]) + stream.to_bytes(4, "big") + payload


def receive_frame(client):
    header = read_exact(client, 9)
    length = int.from_bytes(header[:3], "big")
    return header[3], header[4], int.from_bytes(header[5:], "big"), read_exact(client, length)


def open_h2(stack, port, tls):
    client = stack.enter_context(connect(port, "h2" if tls else None))
    # HPACK static POST, scheme, path and literal :authority. A PING ACK
    # confirms both request heads were processed before the shutdown signal.
    head = (b"\x83\x87" if tls else b"\x83\x86") + b"\x84\x01\x09localhost"
    client.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(4, 0, 0, b"") +
                   frame(1, 4, 1, head) + frame(1, 4, 3, head) + frame(6, 0, 0, b"admitted"))
    while True:
        kind, flags, stream, data = receive_frame(client)
        if (kind, flags, stream, data) == (6, 1, 0, b"admitted"):
            return client
        require(kind == 4 and stream == 0, (kind, flags, stream, data))
        if flags == 0:
            client.sendall(frame(4, 1, 0, b""))


def finish_h2(client):
    require(receive_frame(client) == (7, 0, 0, b"\0\0\0\x03\0\0\0\0"), "invalid GOAWAY")
    client.sendall(frame(0, 1, 3, b"b") + frame(0, 1, 1, b"a"))
    replies = {1: b"", 3: b""}
    finished = set()
    while len(finished) != 2:
        kind, flags, stream, data = receive_frame(client)
        if kind == 8:
            continue
        require(kind in (0, 1) and stream in replies and stream not in finished, (kind, stream))
        if kind == 0:
            replies[stream] += data
        if flags & 1:
            finished.add(stream)
    require(replies == {1: b"old", 3: b"old"}, replies)
    require(client.recv(1) == b"", "HTTP/2 connection remained writable after drain")


def restart(binary, activated):
    with ExitStack() as stack:
        manager = stack.enter_context(socket.socket())
        manager.bind((HOST, 0))
        port = manager.getsockname()[1]
        listeners = []
        if activated:
            manager.listen()
            manager.setblocking(False)
            second = stack.enter_context(socket.socket())
            second.bind((HOST, 0))
            second.listen()
            listeners = [manager, second]
        else:
            manager.close()
        old = stack.enter_context(worker(binary, port, "old", listeners))
        require(request(port) == b"old", "initial worker unavailable")
        if activated:
            require(request(second.getsockname()[1]) == b"old", "second fd unavailable")
        first_requests = [stack.enter_context(connect(port)) for _ in range(8)]
        peers = [open_websocket(stack, port) for _ in range(16)]
        pending = [stack.enter_context(connect(port)) for _ in range(24)]
        for client in pending:
            client.sendall(CONTINUE)
            require(read_head(client) == b"HTTP/1.1 100 Continue\r\n\r\n", "request not admitted")
        h2 = open_h2(stack, port, False)
        # Keep requests in flight as the successor joins its listener group.
        with ThreadPoolExecutor(max_workers=8) as workers:
            startup = [workers.submit(request, port) for _ in range(64)]
            new = stack.enter_context(worker(binary, port, "new", listeners))
            require(all(reply.result() in (b"old", b"new") for reply in startup), "startup request lost")
        signal_under_load(old, port, activated)
        for ws in peers:
            require(read_exact(ws, 4) == b"\x88\x02\x03\xe9", "expected Close 1001")
        finish_h2(h2)
        for client in first_requests:
            client.sendall(REQUEST)
            require(result(client, draining=True) == b"old", "preconnected client lost")
        for client in pending:
            client.sendall(b"x" + REQUEST)
            require(result(client, draining=True) == b"old", "in-flight request lost")
        requests(port, {b"new"}, 64)
        require(old.poll() is None, "worker exited before peer close")
        for ws in peers:
            confirm_close(ws)
        expect_exit(old)
        requests(port, {b"new"}, 64)
        if not activated:
            # Linux moves the last listener to index zero on removal. Check
            # that a second replacement takes over the same group.
            third = stack.enter_context(worker(binary, port, "third"))
            requests(port, {b"third"}, 32)
        new.terminate()
        expect_exit(new)
        if activated:
            # A supervisor can queue clients even with no workers running.
            queued = stack.enter_context(connect(second.getsockname()[1]))
            queued.sendall(REQUEST)
            third = stack.enter_context(worker(binary, port, "third", listeners))
            require(result(queued) == b"third", "supervisor lost the queued client")
        requests(port, {b"third"}, 32)
        third.terminate()
        expect_exit(third)
    mode = "LISTEN_FDS" if activated else "SO_REUSEPORT"
    print(f"{mode} passed 64 startup requests, 216 handoff requests across 12 clients, 8 preconnected clients, "
          "24 uploads, 2 HTTP/2 streams and 16 WebSockets without retries")


def deadline_and_tls(binary):
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        listener.bind((HOST, 0))
        listener.listen()
        port = listener.getsockname()[1]
        old = stack.enter_context(worker(binary, port, "old", [listener], tls=True))
        # Hold one TCP connection before ClientHello and one after ALPN.
        waiting = stack.enter_context(connect(port, "http/1.1", handshake=False))
        ws = open_websocket(stack, port, tls=True)
        h2 = open_h2(stack, port, True)
        first = stack.enter_context(connect(port, "http/1.1"))
        idle = stack.enter_context(connect(port, "http/1.1"))
        idle.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        require(read_head(idle).startswith(b"HTTP/1.1 200 "), "keep-alive request failed")
        require(read_exact(idle, 3) == b"old", "wrong TLS worker")
        old.terminate()
        require(read_exact(ws, 4) == b"\x88\x02\x03\xe9", "missing TLS close")
        require(idle.recv(1) == b"", "idle keep-alive still open")
        first.sendall(REQUEST)
        require(result(first, draining=True) == b"old", "first request after ALPN lost")
        waiting.do_handshake()
        require(waiting.selected_alpn_protocol() == "http/1.1", "late TLS negotiation failed")
        waiting.sendall(REQUEST)
        require(result(waiting, draining=True) == b"old", "first request after late handshake lost")
        finish_h2(h2)
        confirm_close(ws)
        expect_exit(old)
        silent = stack.enter_context(worker(binary, port, "silent", [listener]))
        ws = open_websocket(stack, port)
        start = time.monotonic()
        silent.send_signal(signal.SIGINT)
        require(read_exact(ws, 4) == b"\x88\x02\x03\xe9", "missing timeout Close")
        require(ws.recv(1) == b"", "unexpected traffic while awaiting Close")
        elapsed = time.monotonic() - start
        require(1.95 <= elapsed < 4, f"unexpected grace duration {elapsed:.3f}s")
        expect_exit(silent)
        print(f"TLS handshakes passed and the unresponsive peer was closed after {elapsed:.3f}s")


if __name__ == "__main__":
    if sys.argv[1] == "--activate":
        exec_activated(sys.argv[2], sys.argv[3:])
    binary_path = str(Path(sys.argv[1]).resolve(strict=True))
    restart(binary_path, False)
    restart(binary_path, True)
    deadline_and_tls(binary_path)

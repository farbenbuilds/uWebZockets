"""Exercise the installed MCP example over HTTP/1.1 with an independent loopback client."""
from collections import namedtuple
import contextlib
import http.client
import json
import math
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time

HOST = "127.0.0.1"
VERSION = "2025-11-25"
PREVIOUS = "2025-06-18"
SESSION = "Mcp-Session-Id"
PROTOCOL = "MCP-Protocol-Version"
JSON = "application/json"
SSE = "text/event-stream"
MAX_BYTES = 32 * 1024
Server = namedtuple("Server", "process port token confirm marker sessions")


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def check_redaction(server, data):
    for value in (server.token, server.confirm, server.marker, *server.sessions):
        require(value.encode() not in data, "MCP exposed a credential, session or private argument")


def stop(process):
    require(process.poll() is None, "MCP server exited early")
    process.terminate()
    try:
        process.wait(timeout=8)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)
        raise
    require(process.returncode == 0, "MCP server failed to drain on SIGTERM")


def await_listener(server):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        require(server.process.poll() is None, "MCP server exited during startup")
        try:
            with socket.create_connection((HOST, server.port), timeout=1):
                return
        except ConnectionRefusedError:
            time.sleep(0.05)
    raise AssertionError("MCP server never started listening")


@contextlib.contextmanager
def running(binary, ttl_ms=60_000):
    with socket.socket() as listener:
        listener.bind((HOST, 0))
        port = listener.getsockname()[1]
    token, confirm = secrets.token_hex(32), secrets.token_hex(32)
    env = {k: v for k, v in os.environ.items() if not k.startswith("UWZ_")}
    env.update(UWZ_HTTP_PORT=str(port), UWZ_MCP_TOKEN=token, UWZ_MCP_CONFIRM=confirm,
               UWZ_MCP_SESSION_TTL_MS=str(ttl_ms))
    command = [binary]
    loader = env.get("UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER")
    if loader and "*" not in loader:
        command = [loader, "--library-path", env["UWEBZOCKETS_RUNTIME_LIBRARY_PATH"], binary]
    with tempfile.TemporaryFile() as logs:
        process = subprocess.Popen(command, env=env, stdout=logs, stderr=subprocess.STDOUT)
        server = Server(process, port, token, confirm, secrets.token_hex(16), [])
        try:
            await_listener(server)
            yield server
        finally:
            if process.poll() is None:
                stop(process)
            logs.seek(0)
            output = logs.read(1_048_577)
            require(len(output) <= 1_048_576, "excessive MCP server output")
            check_redaction(server, output)
        require(process.returncode == 0, "MCP server failed")


@contextlib.contextmanager
def exchange(server, headers, payload=None, *, method="POST", path="/mcp", status=200):
    fields = {"Accept": f"{JSON}, {SSE}", "Content-Type": JSON, **headers}
    body = payload
    if payload is not None and not isinstance(payload, bytes):
        body = json.dumps(payload, separators=(",", ":")).encode()
    connection = http.client.HTTPConnection(HOST, server.port, timeout=5)
    with contextlib.closing(connection):
        connection.request(method, path, body=body, headers=fields)
        with connection.getresponse() as response:
            require(response.status == status,
                    f"{method} {path} returned {response.status}, expected {status}")
            for key, value in response.getheaders():
                check_redaction(server, f"{key}: {value}".encode())
            yield response


def request(server, headers, payload=None, **options):
    with exchange(server, headers, payload, **options) as response:
        data = response.read(MAX_BYTES + 1)
        require(len(data) <= MAX_BYTES, "oversized HTTP response")
        check_redaction(server, data)
        if response.status != 200:
            require(SESSION not in response.headers, "unsuccessful request issued a session")
            if response.status in (202, 204):
                require(not data, "unexpected notification or termination body")
            return None
        require(response.headers.get_content_type() == JSON, "expected JSON response")
        return response.headers, json.loads(data)


def message(method, request_id=None, **params):
    body = {"jsonrpc": "2.0", "method": method}
    if request_id is not None:
        body["id"] = request_id
    if params:
        body["params"] = params
    return body


def unpack(reply, request_id, error=None):
    require(reply["jsonrpc"] == "2.0", "invalid JSON-RPC version")
    require(type(reply["id"]) is type(request_id) and reply["id"] == request_id,
            "wrong JSON-RPC response ID")
    if error is not None:
        require("result" not in reply and reply["error"]["code"] == error,
                f"expected JSON-RPC error {error}")
        require(reply["error"]["message"], "missing JSON-RPC error message")
        return None
    require("error" not in reply, "unexpected JSON-RPC error")
    return reply["result"]


def rpc(server, headers, payload, error=None):
    fields, reply = request(server, headers, payload)
    require(SESSION not in fields, "unexpected new session")
    return unpack(reply, payload.get("id") if isinstance(payload, dict) else None, error)


def hello(version):
    params = {"protocolVersion": version, "capabilities": {},
              "clientInfo": {"name": "loopback", "version": "1"}}
    return message("initialize", "start", **params)


def initialize(server, version):
    auth = {"Authorization": f"Bearer {server.token}"}
    fields, reply = request(server, auth, hello(version))
    result = unpack(reply, "start")
    require(result["protocolVersion"] == version, "server changed the requested revision")
    require(result["serverInfo"]["name"] and result["serverInfo"]["version"], "missing server info")
    require(result["capabilities"] == {"tools": {"listChanged": True}}, "unexpected capabilities")
    require(fields.get("Cache-Control") == "no-store", "cacheable session response")
    ids = fields.get_all(SESSION, [])
    require(len(ids) == 1 and len(ids[0]) == 32, "expected one bounded session ID")
    require(all(c in "0123456789abcdef" for c in ids[0]), "invalid session ID alphabet")
    require(ids[0] not in server.sessions, "server reused a session ID")
    server.sessions.append(ids[0])
    check_redaction(server, json.dumps(reply).encode())
    headers = {**auth, SESSION: ids[0], PROTOCOL: version}
    request(server, headers, message("notifications/initialized"), status=202)
    return headers


def check_admission(server):
    auth = {"Authorization": f"Bearer {server.token}"}
    payload = hello(VERSION)
    request(server, {}, payload, status=401)
    request(server, {"Authorization": f"Bearer {server.confirm}"}, payload, status=401)
    request(server, {**auth, "Origin": "https://foreign.invalid"}, payload, status=403)
    request(server, {**auth, "Content-Type": "text/plain"}, payload, status=415)
    for accept in (JSON, SSE, "*/*", f"{JSON}, {SSE};q=0"):
        request(server, {**auth, "Accept": accept}, payload, status=406)
    rpc(server, auth, hello("2025-03-26"), -32602)
    request(server, auth, message("tools/list", 1), status=400)


def check_session(server, headers):
    ping = message("ping", 0)
    for rejected in ({PROTOCOL: "invalid"}, {PROTOCOL: PREVIOUS},
                     {SESSION: "x" * 32}, {SESSION: "0" * 33}):
        request(server, {**headers, **rejected}, ping, status=400)
    request(server, {**headers, SESSION: "0" * 32}, ping, status=404)
    request(server, {**headers, "Accept": JSON}, method="GET", status=406)
    request(server, headers, hello(VERSION), status=400)
    request(server, {SESSION: headers[SESSION], PROTOCOL: VERSION}, ping, status=401)
    require(rpc(server, headers, ping) == {}, "ping failed")
    rpc(server, headers, b"{", -32700)
    rpc(server, headers, [message("ping", 1)], -32600)
    for method in ("resources/list", "prompts/list"):
        rpc(server, headers, message(method, method), -32601)


def check_discovery(server, headers):
    tools = rpc(server, headers, message("tools/list", 2))["tools"]
    require([tool["name"] for tool in tools] == ["planet_lookup", "wait", "erase"],
            "tool names or discovery order changed")
    for tool, field, upper in zip(tools, ("id", "ms", "id"), (8, 30_000, 8)):
        schema = tool["inputSchema"]
        require(schema["type"] == "object" and schema["required"] == [field], "wrong input schema")
        prop = schema["properties"][field]
        require(prop["type"] == "integer" and prop["minimum"] == 1 and prop["maximum"] == upper,
                "wrong tool argument bounds")
        read_only = tool["name"] != "erase"
        require(tool["annotations"]["readOnlyHint"] is read_only, "wrong read-only hint")
        require(tool["annotations"]["destructiveHint"] is not read_only, "wrong destructive hint")
    require(tools[2]["annotations"]["idempotentHint"] is True, "missing DELETE hint")
    require(tools[0]["outputSchema"]["properties"]["name"]["type"] == "string",
            "missing planet output schema")
    require("outputSchema" not in tools[1], "stream declared an output schema")


def check_result(result, expected):
    require(result.get("isError", False) is False, "unexpected tool error")
    # Python equality would accept the number 1 for the JSON boolean true.
    encoded = json.dumps(expected, sort_keys=True)
    require(json.dumps(result["structuredContent"], sort_keys=True) == encoded,
            "wrong structured tool result")
    item, = result["content"]
    require(item["type"] == "text", "expected text content")
    require(json.dumps(json.loads(item["text"]), sort_keys=True) == encoded,
            "text result disagrees with structured content")


def check_calls(server, headers):
    request(server, {}, method="GET", path="/planet/3", status=401)
    _, planet = request(server, {"Authorization": headers["Authorization"]},
                        method="GET", path="/planet/3")
    require(planet == {"name": "Earth"}, "wrong HTTP planet")
    lookup = message("tools/call", 3, name="planet_lookup", arguments={"id": 3})
    check_result(rpc(server, headers, lookup), planet)
    rpc(server, headers, message("tools/call", 4, name="private", arguments={}), -32602)
    for index, value in enumerate((0, 9, True, server.marker), 5):
        invalid = message("tools/call", index, name="planet_lookup", arguments={"id": value})
        require(rpc(server, headers, invalid)["isError"] is True, "invalid lookup succeeded")
    for index, ms in enumerate((0, 30_001), 9):
        invalid = message("tools/call", index, name="wait", arguments={"ms": ms})
        require(rpc(server, headers, invalid)["isError"] is True, "invalid wait succeeded")
    attempts = ((None, False), (server.token, False), (server.confirm, True),
                (server.confirm, False))
    for index, (proof, allowed) in enumerate(attempts, 11):
        erase = message("tools/call", index, name="erase", arguments={"id": 8})
        fields = {**headers, "X-MCP-Confirm": proof} if proof else headers
        result = rpc(server, fields, erase)
        if allowed:
            require(result == {"content": []}, "confirmed erase failed")
        else:
            require(result["isError"] is True, "unconfirmed or repeated erase succeeded")


def event(server, response):
    data = []
    remaining = MAX_BYTES
    while remaining > 0:
        line = response.readline(remaining + 1)
        remaining -= len(line)
        require(remaining >= 0 and line.endswith(b"\n"), "oversized or truncated SSE event")
        check_redaction(server, line)
        line = line.rstrip(b"\r\n")
        if not line and data:
            return json.loads(b"\n".join(data))
        if line.startswith(b"data:"):
            data.append(line[5:])
    raise AssertionError("missing SSE data")


@contextlib.contextmanager
def wait_stream(server, headers, request_id, ms=30_000, token=None):
    payload = message("tools/call", request_id, name="wait", arguments={"ms": ms})
    if token is not None:
        payload["params"]["_meta"] = {"progressToken": token}
    with exchange(server, headers, payload) as response:
        require(response.headers.get_content_type() == SSE, "expected wait event stream")
        if token is not None:
            progress = event(server, response)
            require(progress["jsonrpc"] == "2.0" and "id" not in progress, "invalid notification")
            require(progress["method"] == "notifications/progress", "expected progress")
            params = progress["params"]
            require(type(params["progressToken"]) is type(token), "wrong progress token type")
            require(params["progressToken"] == token, "wrong progress token")
            require(type(params["progress"]) in (int, float), "expected numeric progress")
            require(math.isfinite(params["progress"]), "non-finite progress")
        yield response


def final_event(server, response, request_id, error=None):
    result = unpack(event(server, response), request_id, error)
    require(response.read(1) == b"", "SSE response continued after the terminal event")
    if error is None:
        check_result(result, {"done": True})


def check_streams(server, headers):
    with exchange(server, headers, method="GET") as idle:
        require(idle.headers.get_content_type() == SSE, "expected idle event stream")
        comment = idle.readline(MAX_BYTES + 1)
        require(comment.startswith(b":") and comment.endswith(b"\n"), "missing SSE comment")
        check_redaction(server, comment)
        with wait_stream(server, headers, "cancel", token="pending") as stream:
            require(rpc(server, headers, message("ping", 15)) == {}, "blocked concurrent ping")
            cancel = message("notifications/cancelled", **{"requestId": "cancel", "reason": "stop"})
            request(server, headers, cancel, status=202)
            final_event(server, stream, "cancel", -32800)
    # Drop a live stream after the first event, then verify the session still serves calls.
    with wait_stream(server, headers, 16, token=0):
        require(rpc(server, headers, message("ping", 17)) == {}, "blocked by an idle reader")
    with wait_stream(server, headers, 18, ms=1) as stream:
        final_event(server, stream, 18)
    with wait_stream(server, headers, 19, ms=20, token="ok") as stream:
        final_event(server, stream, 19)


def check_pipeline(server, headers):
    # Closing one event stream can synchronously dispatch the next request.
    def frame(number):
        data = message("tools/call", number, name="wait", arguments={"ms": 20})
        body = json.dumps(data, separators=(",", ":")).encode()
        fields = {"Host": HOST, "Accept": f"{JSON}, {SSE}", "Content-Type": JSON,
                  "Content-Length": len(body), **headers}
        if number == 22:
            fields["Connection"] = "close"
        head = "".join(f"{k}: {v}\r\n" for k, v in fields.items())
        return b"POST /mcp HTTP/1.1\r\n" + head.encode() + b"\r\n" + body

    with socket.create_connection((HOST, server.port), timeout=5) as connection:
        connection.sendall(frame(21) + frame(22))
        data = bytearray()
        while data.count(b"\r\n0\r\n\r\n") < 2:
            block = connection.recv(4096)
            require(block, "pipelined calls closed before both final events")
            data.extend(block)
            require(len(data) < MAX_BYTES, "pipelined calls exceeded the response budget")
    check_redaction(server, data)
    require(data.count(b"HTTP/1.1 200 OK") == 2, "missing pipelined HTTP responses")
    events = [json.loads(line[5:]) for line in data.splitlines() if line.startswith(b"data:")]
    require(len(events) == 2, "expected two pipelined results")
    for number, event_body in enumerate(events, 21):
        check_result(unpack(event_body, number), {"done": True})


def check_guide(binary):
    with running(binary) as server:
        check_admission(server)
        headers = initialize(server, VERSION)
        check_session(server, headers)
        tools = rpc(server, headers, message("tools/list", 2))["tools"]
        require([t["name"] for t in tools] == ["say_hello"], "unexpected guide catalog")
        result = rpc(server, headers, message("tools/call", 3, name="say_hello", arguments={}))
        require(result["content"] == [{"type": "text", "text": "Hello"}], "guide call failed")
        require(result["structuredContent"] == {"text": "Hello"}, "wrong guide result")
        request(server, {}, method="GET", path="/hello", status=401)
        with exchange(server, {"Authorization": headers["Authorization"]},
                      method="GET", path="/hello") as response:
            require(response.read(MAX_BYTES + 1) == b"Hello", "guide HTTP/tool results differ")
        request(server, headers, method="DELETE", status=204)
        request(server, headers, message("ping", 4), status=404)
    print("MCP guide passed authentication, discovery, invocation and session checks")


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--guide":
        return check_guide(Path(sys.argv[2]).resolve())
    if len(sys.argv) > 2:
        raise SystemExit("usage: python3 -B scripts/check_mcp.py [[--guide] path/to/server]")
    binary = Path(sys.argv[1] if len(sys.argv) == 2 else "zig-out/bin/mcp_server").resolve()
    if not binary.is_file():
        raise SystemExit(f"missing MCP example {binary}")
    with running(binary) as server:
        check_admission(server)
        headers = initialize(server, VERSION)
        check_session(server, headers)
        check_discovery(server, headers)
        check_calls(server, headers)
        check_streams(server, headers)
        check_pipeline(server, headers)
        request(server, headers, method="DELETE", status=204)
        request(server, headers, message("ping", 20), status=404)
        previous = initialize(server, PREVIOUS)
        with wait_stream(server, previous, "drain", token=1) as stream:
            stop(server.process)
            final_event(server, stream, "drain", -32800)
    with running(binary, ttl_ms=1000) as server:
        headers = initialize(server, VERSION)
        require(rpc(server, headers, message("ping", 1)) == {}, "session initially unavailable")
        time.sleep(1.1)
        request(server, headers, message("ping", 2), status=404)
    print("MCP HTTP, sessions, tools, SSE, cancellation, shutdown and redaction passed")


if __name__ == "__main__":
    try:
        main()
    except (http.client.HTTPException, UnicodeError) as error:
        # HTTP exceptions can include raw response bytes.
        raise SystemExit(f"MCP response failed with {type(error).__name__}") from None

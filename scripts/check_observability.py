"""Check the live dashboard, both scrape formats and access/trace correlation."""
import argparse
import http.client
import json
import math
import os
import re
import secrets
import socket
import subprocess
import time

from prometheus_client.openmetrics.parser import text_string_to_metric_families as openmetrics
from prometheus_client.parser import text_string_to_metric_families as prometheus


TRACE = "11111111111111111111111111111111"
HIT_TRACE = "33333333333333333333333333333333"
MISS_TRACE = "44444444444444444444444444444444"
OPEN_TRACE = "55555555555555555555555555555555"
CLOSE_TRACE = "66666666666666666666666666666666"
SECRET = "never-expose-this-marker"
HOST = "127.0.0.1"
CLASSES = {"1xx", "2xx", "3xx", "4xx", "5xx", "other"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def parse(text, parser):
    samples = {}
    for family in parser(text):
        for sample in family.samples:
            key = (sample.name, tuple(sorted(sample.labels.items())))
            require(key not in samples, f"duplicate series {key}")
            require(math.isfinite(sample.value), f"nonfinite sample {key}")
            samples[key] = sample.value
    return samples


def check_s3(samples, enabled):
    # The catalog has no S3 traffic. Require every expected series at zero.
    expected = {("uwz_s3_calls_total", ()), ("uwz_s3_errors_total", ())}
    if enabled:
        operations = ("get_object", "put_object", "delete_object", "head_object",
                      "list_objects_v2", "copy_object", "create_multipart_upload",
                      "upload_part", "complete_multipart_upload", "abort_multipart_upload")
        limits = (100, 250, 500, 1000, 2500, 5000, 10000, 25000, 50000, 100000, 250000,
                  500000, 1000000, 5000000, 30000000, 120000000, "+Inf")
        expected.update(("uwz_s3_operations_total", (("operation", op),)) for op in operations)
        expected.update(("uwz_s3_responses_total", (("class", status),)) for status in CLASSES)
        expected.update(("uwz_s3_latency_microseconds_bucket", (("le", str(limit)),)) for limit in limits)
        expected.update(("uwz_s3_" + name, ()) for name in (
            "bytes_sent_total", "bytes_received_total", "retries_total",
            "latency_microseconds_sum", "latency_microseconds_count"))
    actual = {key for key in samples if key[0].startswith("uwz_s3_")}
    require(actual == expected, "wrong S3 series or labels")
    require(all(samples[key] == 0 for key in actual), "unexpected S3 activity")


def check_mcp(samples, enabled):
    events = {"session_opened": 1, "session_closed": 1, "call": 2, "failed": 1,
              "cancelled": 0, "dropped": 0, "rate_limited": 0} if enabled else {}
    expected = {("uwz_mcp_events_total", (("event", event),)): count
                for event, count in events.items()}
    actual = {key: value for key, value in samples.items() if key[0].startswith("uwz_mcp_")}
    require(actual == expected, "wrong MCP event series, labels or counts")


def check_scrape(text, parser, s3, mcp_secrets):
    require(all(value not in text for value in (SECRET, *mcp_secrets)), "secret in scrape")
    samples = parse(text, parser)
    check_s3(samples, s3)
    check_mcp(samples, bool(mcp_secrets))
    values = {key: value for (key, labels), value in samples.items() if not labels}
    counts = {}
    bounds = []
    for (name, labels), value in samples.items():
        if not labels or name.startswith(("uwz_s3_", "uwz_mcp_")):
            continue
        if name == "uwz_http_responses_total":
            require(len(labels) == 1 and labels[0][0] == "class", "unexpected status label")
            counts[labels[0][1]] = value
        else:
            require(name in ("uwz_http_latency_microseconds_bucket", "uwz_latency_packets_bucket"),
                    f"unexpected labeled series {name}")
            require(len(labels) == 1 and labels[0][0] == "le", "unexpected bucket label")
            if name == "uwz_http_latency_microseconds_bucket":
                bounds.append((float(labels[0][1]), value))
    require(set(counts) == CLASSES, "status classes")
    # One direct cache miss, plus both rejected credentials when MCP is enabled.
    require(counts["2xx"] >= 1 and counts["4xx"] == (3 if mcp_secrets else 1),
            "response accounting")
    total = values["uwz_http_latency_microseconds_count"]
    require(total == sum(counts.values()), "inconsistent response count")
    require(bounds[-1] == (math.inf, total), "missing terminal bucket")
    require(len(bounds) == 17, "unexpected histogram width")
    for (lower, first), (upper, second) in zip(bounds, bounds[1:]):
        require(lower < upper and first <= second, "histogram is not cumulative")
    lookups = 2 if mcp_secrets else 1
    require(values["uwz_cache_hits_total"] == values["uwz_cache_misses_total"] == lookups,
            "cache counters")
    require(values["uwz_active_connections"] >= 1, "connection gauge")
    require(values["uwz_slab_capacity"] == 8, "slab capacity")
    require(values["uwz_trace_export_drops_total"] == 0, "unexpected trace loss")
    require(values["uwz_access_log_drops_total"] == 0, "unexpected access log loss")
    for name in ("bytes_received", "bytes_sent", "ws_messages", "http2_streams",
                 "quic_connections", "http3_requests", "sql_queries", "s3_calls",
                 "jwks_calls", "jobs_completed", "client_calls"):
        require(f"uwz_{name}_total" in values, f"missing counter {name}")
    print(f"{parser.__module__} validated {len(samples)} series")


def request(port, path, accept="*/*", *, method="GET", fields=None, body=None, trace=TRACE):
    if fields is None:
        fields = {"Authorization": f"Bearer {SECRET}", "Cookie": f"session={SECRET}"}
    connection = http.client.HTTPConnection(HOST, port, timeout=4)
    try:
        connection.request(method, path, body=body, headers={
            **fields,
            "Accept": accept,
            "traceparent": f"00-{trace}-2222222222222222-01",
        })
        response = connection.getresponse()
        return response.status, response.headers, response.read().decode()
    finally:
        connection.close()


def exercise_mcp(port, token):
    version = "2025-11-25"
    fields = {"Content-Type": "application/json"}
    expected = []

    def send(method, request_id=None, params=None, *, status=200, trace=TRACE):
        verb = "POST" if method else "DELETE"
        message = {"jsonrpc": "2.0", "method": method}
        if request_id is not None:
            message["id"] = request_id
        if params is not None:
            message["params"] = params
        body = json.dumps(message) if method else None
        code, headers, data = request(port, "/mcp", "application/json, text/event-stream",
                                      method=verb, fields=fields, body=body, trace=trace)
        require(code == status, f"MCP {method or verb} returned {code}, expected {status}")
        expected.append((verb, "/mcp", status, trace))
        reply = str(headers) + data
        require(token not in reply and SECRET not in reply, "credential or argument in MCP response")
        if code != 200:
            require(not data and "Mcp-Session-Id" not in headers, "unexpected MCP response")
            return
        require(headers.get_content_type() == "application/json", "MCP response is not JSON")
        envelope = json.loads(data)
        require(envelope["jsonrpc"] == "2.0" and envelope["id"] == request_id,
                "MCP response correlation")
        return headers, envelope["result"]

    hello = {"protocolVersion": version, "capabilities": {},
             "clientInfo": {"name": "observability", "version": "1"}}
    send("initialize", 1, hello, status=401)
    fields["Authorization"] = f"Bearer {SECRET}"
    send("initialize", 1, hello, status=401)
    fields["Authorization"] = f"Bearer {token}"
    headers, result = send("initialize", 1, hello, trace=OPEN_TRACE)
    require(result["protocolVersion"] == version, "wrong MCP protocol version")
    require(result["capabilities"] == {"tools": {"listChanged": True}}, "wrong MCP capabilities")
    session = headers["Mcp-Session-Id"]
    require(re.fullmatch("[0-9a-f]{32}", session or ""), "invalid MCP session ID")
    fields.update({"Mcp-Session-Id": session, "MCP-Protocol-Version": version})
    send("notifications/initialized", status=202)
    _, result = send("tools/list", 2)
    tool, = result["tools"]
    require(tool["name"] == "item_lookup" and tool["annotations"]["readOnlyHint"] is True,
            "wrong MCP tool")
    require(tool["inputSchema"]["properties"]["id"]["type"] == "string", "wrong item schema")
    _, hit = send("tools/call", 3, {"name": "item_lookup", "arguments": {"id": "greeting"}},
                  trace=HIT_TRACE)
    require(hit["structuredContent"] == {"text": "hello"} and not hit.get("isError"),
            "MCP cache hit failed")
    _, miss = send("tools/call", 4, {"name": "item_lookup", "arguments": {"id": SECRET}},
                   trace=MISS_TRACE)
    require(miss["isError"] is True and miss["structuredContent"] == {"error": "Not found"},
            "MCP cache miss was not a tool error")
    send(None, status=204, trace=CLOSE_TRACE)
    return expected, (token, session)


def check_mcp_spans(logs, trace, server_id):
    # The development sink exports IDs and completion order, but omits parent IDs.
    spans = re.findall(rf'trace_id={trace} span_id=([0-9a-f]{{16}}) name="([^"]+)" status=(\w+)',
                       logs)
    if trace == OPEN_TRACE:
        expected = [("mcp.session.open", "ok"), ("POST", "ok")]
    elif trace == CLOSE_TRACE:
        expected = [("mcp.session.close", "ok"), ("DELETE", "ok")]
    else:
        hit = trace == HIT_TRACE
        expected = [("cache.hit" if hit else "cache.miss", "ok"),
                    ("mcp.tools.call", "ok" if hit else "failed"), ("POST", "ok")]
    actual = [(name, status) for _, name, status in spans]
    require(actual == expected, f"wrong MCP trace chain {actual}")
    require(len({span[0] for span in spans}) == len(expected) and spans[-1][0] == server_id,
            "MCP trace did not end with the correlated HTTP span")


def check_dashboard(port, requests, hits, misses, mcp_spans=0):
    status, headers, page = request(port, f"/dashboard?secret={SECRET}", "text/html")
    require(status == 200, f"dashboard returned {status}")
    require(headers.get_content_type() == "text/html" and headers.get_content_charset() == "utf-8",
            "wrong dashboard representation")
    require(headers.get("Cache-Control") == "no-store", "dashboard can be cached")
    require("default-src 'none'" in headers.get("Content-Security-Policy", ""), "missing CSP")
    require(SECRET not in str(headers) + page and TRACE not in page, "request data in dashboard")
    require("<script" not in page.lower() and 'href="/metrics"' in page, "unsafe or missing link")
    fields = re.findall(r'<dd id="([a-z-]+)">([0-9]+)</dd>', page)
    values = {key: int(value) for key, value in fields}
    require(len(fields) == len(values) == 6, "missing or duplicate dashboard counter")
    require(values["requests"] == requests, "dashboard request count")
    require(values["cache-hits"] == hits and values["cache-misses"] == misses, "dashboard cache")
    require(values["dropped"] == 0, "dashboard trace loss")
    # The current request is active. Each item lookup adds a completed child span.
    completed = requests - 1 + hits + misses + mcp_spans
    require(values["delivered"] + values["pending"] <= completed, "extra dashboard spans")
    return values["delivered"], values["pending"]


def delivery_complete(delivered, pending, completed, initial=8):
    # All original spans must reach the sink. Refreshes can still be queued.
    return delivered >= initial and delivered + pending == completed


def exercise(server, port, s3, token):
    deadline = time.monotonic() + 10
    while True:
        try:
            status, _, data = request(port, f"/items/greeting?secret={SECRET}")
            break
        except ConnectionRefusedError:
            if server.poll() is not None or time.monotonic() >= deadline:
                raise
            time.sleep(0.02)
    require((status, data) == (200, "hello"), "cache hit failed")
    check_dashboard(port, requests=2, hits=1, misses=0)
    require(request(port, "/items/missing")[0] == 404, "cache miss failed")
    mcp_records, mcp_secrets = exercise_mcp(port, token) if token else ([], ())
    for mime, parser in (("text/plain", prometheus), ("application/openmetrics-text", openmetrics)):
        status, headers, text = request(port, "/metrics", mime)
        require(status == 200 and headers.get_content_type() == mime, "wrong scrape representation")
        require(headers.get("Vary") == "Accept", "missing Vary header")
        require(text.endswith("# EOF\n") == (parser is openmetrics), "invalid EOF marker")
        check_scrape(text, parser, s3, mcp_secrets)
    require(request(port, "/metrics", "application/json")[0] == 406, "unsupported scrape format")
    # A batch in transit appears in neither counter until the sink accepts it.
    requests = 6 + len(mcp_records)
    # Initialization, two calls and explicit session termination.
    mcp_spans = 4 if token else 0
    lookups = 2 if token else 1
    initial = requests + mcp_spans + 2 * lookups
    for attempt in range(8):
        delivered, pending = check_dashboard(port, requests + 1 + attempt, lookups, lookups, mcp_spans)
        if delivery_complete(delivered, pending, initial + attempt, initial):
            print(f"Dashboard validated {delivered} delivered and {pending} pending spans")
            status, headers, body = request(port, f"/ready?secret={SECRET}")
            require((status, body) == (200, "ready"), "registered services are not ready")
            require(headers.get("Cache-Control") == "no-store", "readiness can be cached")
            return attempt + 1, mcp_records, mcp_secrets
        if attempt < 7:
            time.sleep(0.025 * 2 ** attempt)
    raise ValueError("dashboard did not account for delivered and pending spans")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("--s3", action="store_true", help="expect the S3 operation and latency series")
    parser.add_argument("--mcp", action="store_true", help="exercise the authenticated item tool")
    args = parser.parse_args()
    require(delivery_complete(8, 0, 8), "drained queue rejected")
    require(delivery_complete(8, 1, 9), "queued refresh rejected")
    require(not delivery_complete(7, 1, 8), "incomplete initial delivery accepted")
    require(not delivery_complete(8, 0, 9), "missing pending span accepted")
    require(not delivery_complete(8, 2, 9), "extra pending span accepted")
    for text in ("x NaN\n", "x +Inf\n", "x -Inf\n", "x 1\nx 2\n"):
        try:
            parse(text, prometheus)
        except ValueError:
            continue
        raise ValueError("invalid sample fixture was accepted")
    with socket.socket() as listener:
        listener.bind((HOST, 0))
        port = listener.getsockname()[1]
    env = {key: value for key, value in os.environ.items() if not key.startswith("UWZ_OTLP_")}
    env["UWZ_HTTP_PORT"] = str(port)
    env.pop("UWZ_MCP_TOKEN", None)
    token = secrets.token_hex(32) if args.mcp else None
    if token:
        env["UWZ_MCP_TOKEN"] = token
    command = [args.binary]
    loader = env.get("UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER")
    if loader and "*" not in loader:
        command = [loader, "--library-path", env["UWEBZOCKETS_RUNTIME_LIBRARY_PATH"], *command]
    server = subprocess.Popen(command, env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        refreshes, mcp_records, mcp_secrets = exercise(server, port, args.s3, token)
    finally:
        server.terminate()
        try:
            access, logs = server.communicate(timeout=8)
        except subprocess.TimeoutExpired:
            server.kill()
            server.communicate()
            raise
    require(server.returncode == 0, f"example exit code {server.returncode}")
    require(all(value not in access + logs for value in (SECRET, *mcp_secrets)), "secret in logs")
    records = [json.loads(line) for line in access.splitlines()]
    expected = [("GET", "/items/greeting", 200, TRACE), ("GET", "/dashboard", 200, TRACE),
                ("GET", "/items/missing", 404, TRACE)] + mcp_records
    expected += [("GET", "/metrics", code, TRACE) for code in (200, 200, 406)]
    expected += [("GET", "/dashboard", 200, TRACE)] * refreshes + [("GET", "/ready", 200, TRACE)]
    require([(r["method"], r["path"], r["status"], r["trace_id"]) for r in records] == expected,
            "missing or misattributed access record")
    require(records[0]["path"] == "/items/greeting" and records[0]["bytes_sent"] == 5, "path or size")
    for record in records:
        require(record["client_ip"] == HOST, "request attribution")
        require(record["timestamp"] > 0 and record["latency_us"] >= 0, "timing")
        trace = record["trace_id"]
        require(f"trace_id={trace} span_id={record['span_id']} " in logs, "missing server span")
        if trace in (HIT_TRACE, MISS_TRACE, OPEN_TRACE, CLOSE_TRACE):
            check_mcp_spans(logs, trace, record["span_id"])
    require('name="cache.hit"' in logs and 'name="cache.miss"' in logs, "missing cache spans")
    print("JSON access logs and exported spans agree after graceful shutdown")


if __name__ == "__main__":
    main()

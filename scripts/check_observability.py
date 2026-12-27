"""Check the live dashboard, both scrape formats and access/trace correlation."""
import argparse
import http.client
import json
import math
import os
import re
import socket
import subprocess
import time

from prometheus_client.openmetrics.parser import text_string_to_metric_families as openmetrics
from prometheus_client.parser import text_string_to_metric_families as prometheus


TRACE = "11111111111111111111111111111111"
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


def check_scrape(text, parser, s3):
    require(SECRET not in text, "secret in scrape")
    samples = parse(text, parser)
    check_s3(samples, s3)
    values = {key: value for (key, labels), value in samples.items() if not labels}
    counts = {}
    bounds = []
    for (name, labels), value in samples.items():
        if not labels or name.startswith("uwz_s3_"):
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
    require(counts["2xx"] >= 1 and counts["4xx"] == 1, "response accounting")
    total = values["uwz_http_latency_microseconds_count"]
    require(total == sum(counts.values()), "inconsistent response count")
    require(bounds[-1] == (math.inf, total), "missing terminal bucket")
    require(len(bounds) == 17, "unexpected histogram width")
    for (lower, first), (upper, second) in zip(bounds, bounds[1:]):
        require(lower < upper and first <= second, "histogram is not cumulative")
    require(values["uwz_cache_hits_total"] == values["uwz_cache_misses_total"] == 1, "cache counters")
    require(values["uwz_active_connections"] >= 1, "connection gauge")
    require(values["uwz_slab_capacity"] == 8, "slab capacity")
    require(values["uwz_trace_export_drops_total"] == 0, "unexpected trace loss")
    require(values["uwz_access_log_drops_total"] == 0, "unexpected access log loss")
    for name in ("bytes_received", "bytes_sent", "ws_messages", "http2_streams",
                 "quic_connections", "http3_requests", "sql_queries", "s3_calls",
                 "jwks_calls", "jobs_completed", "client_calls"):
        require(f"uwz_{name}_total" in values, f"missing counter {name}")
    print(f"{parser.__module__} validated {len(samples)} series")


def request(port, path, accept="*/*"):
    connection = http.client.HTTPConnection(HOST, port, timeout=4)
    try:
        connection.request("GET", path, headers={
            "Accept": accept,
            "Authorization": f"Bearer {SECRET}",
            "Cookie": f"session={SECRET}",
            "traceparent": f"00-{TRACE}-2222222222222222-01",
        })
        response = connection.getresponse()
        return response.status, response.headers, response.read().decode()
    finally:
        connection.close()


def check_dashboard(port, requests, hits, misses):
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
    completed = requests - 1 + hits + misses
    require(values["delivered"] + values["pending"] <= completed, "extra dashboard spans")
    return values["delivered"], values["pending"]


def delivery_complete(delivered, pending, completed):
    # Six requests and two lookups must reach the sink. Refreshes can still be queued.
    return delivered >= 8 and delivered + pending == completed


def exercise(server, port, s3):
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
    for mime, parser in (("text/plain", prometheus), ("application/openmetrics-text", openmetrics)):
        status, headers, text = request(port, "/metrics", mime)
        require(status == 200 and headers.get_content_type() == mime, "wrong scrape representation")
        require(headers.get("Vary") == "Accept", "missing Vary header")
        require(text.endswith("# EOF\n") == (parser is openmetrics), "invalid EOF marker")
        check_scrape(text, parser, s3)
    require(request(port, "/metrics", "application/json")[0] == 406, "unsupported scrape format")
    # A batch in transit appears in neither counter until the sink accepts it.
    for attempt in range(8):
        delivered, pending = check_dashboard(port, requests=7 + attempt, hits=1, misses=1)
        if delivery_complete(delivered, pending, 8 + attempt):
            print(f"Dashboard validated {delivered} delivered and {pending} pending spans")
            status, headers, body = request(port, f"/ready?secret={SECRET}")
            require((status, body) == (200, "ready"), "registered services are not ready")
            require(headers.get("Cache-Control") == "no-store", "readiness can be cached")
            return attempt + 1
        if attempt < 7:
            time.sleep(0.025 * 2 ** attempt)
    raise ValueError("dashboard did not account for delivered and pending spans")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("--s3", action="store_true", help="expect the S3 operation and latency series")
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
    command = [args.binary]
    loader = env.get("UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER")
    if loader and "*" not in loader:
        command = [loader, "--library-path", env["UWEBZOCKETS_RUNTIME_LIBRARY_PATH"], *command]
    server = subprocess.Popen(command, env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        refreshes = exercise(server, port, args.s3)
    finally:
        server.terminate()
        try:
            access, logs = server.communicate(timeout=8)
        except subprocess.TimeoutExpired:
            server.kill()
            server.communicate()
            raise
    require(server.returncode == 0, f"example exit code {server.returncode}")
    require(SECRET not in access + logs, "secret in logs")
    records = [json.loads(line) for line in access.splitlines()]
    statuses = [200, 200, 404, 200, 200, 406] + [200] * (refreshes + 1)
    paths = ["/items/greeting", "/dashboard", "/items/missing"] + ["/metrics"] * 3
    require([r["status"] for r in records] == statuses, "missing access record")
    paths += ["/dashboard"] * refreshes + ["/ready"]
    require([r["path"] for r in records] == paths, "access paths")
    require(records[0]["path"] == "/items/greeting" and records[0]["bytes_sent"] == 5, "path or size")
    for record in records:
        require(record["client_ip"] == HOST and record["method"] == "GET", "request attribution")
        require(record["timestamp"] > 0 and record["latency_us"] >= 0, "timing")
        require(record["trace_id"] == TRACE, "parent context lost")
        require(f"trace_id={TRACE} span_id={record['span_id']} " in logs, "missing server span")
    require('name="cache.hit"' in logs and 'name="cache.miss"' in logs, "missing cache spans")
    print("JSON access logs and exported spans agree after graceful shutdown")


if __name__ == "__main__":
    main()

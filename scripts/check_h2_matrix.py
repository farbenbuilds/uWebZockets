"""Validate a paired h2-tls-scaling-v1 run before emitting its README."""

import argparse
import csv
import hashlib
import itertools
import math
import re
import sys
import tarfile
from pathlib import Path

CONNECTIONS = "64 256 512 1024 2048"
STREAMS = "1 8"
MODES = ("plaintext-cluster", "tls-cluster")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def table(path, columns):
    with path.open() as source:
        rows = csv.reader(source, delimiter="\t")
        require(next(rows, []) == columns.split(), f"{path}: invalid header")
        for row in rows:
            require(len(row) == len(columns.split()), f"{path}: invalid row")
            yield row


def resources(prefix, meta):
    path = prefix("cpu_rss.tsv")
    mac = meta["platform"] == "Darwin"
    rss = []
    cpu = []
    for stamp, seconds, percent, memory in table(
        path, "timestamp_s cpu_seconds cpu_percent_rolling_average rss_kb"
    ):
        value, unused = (percent, seconds) if mac else (seconds, percent)
        require(
            stamp.isdecimal()
            and not unused
            and re.fullmatch(r"\d+(?:\.\d+)?", value)
            and math.isfinite(float(value))
            and int(memory) > 0,
            f"{path}: invalid observation",
        )
        cpu.append(float(value))
        rss.append(int(memory))
    require(
        rss
        and [len(rss), rss[0], max(rss), rss[-1]]
        == [int(meta[k]) for k in ("rss_samples", "rss_first_kb", "rss_peak_kb", "rss_last_kb")],
        f"{path}: inconsistent RSS metadata",
    )
    return (
        f"First / peak / last over {len(cpu)} observations in [{path.name}](raw/{path.name}) "
        f"for {meta['cpu_observation']} were {cpu[0]} / {max(cpu)} / {cpu[-1]}, "
        f"with RSS {rss[0]} / {max(rss)} / {rss[-1]} KiB."
    )


def metadata(root, prefix, mode):
    meta = {}
    for line in prefix("metadata.txt").read_text().splitlines():
        key, value = line.split("=", 1)
        require(key not in meta, f"duplicate {key}")
        meta[key] = value
    mac = meta["platform"] == "Darwin"
    tls = mode == "tls-cluster"
    expected = {
        "url": ("https" if tls else "http") + "://127.0.0.1:8443/",
        "alpn": "h2" if tls else "not_applicable",
        "curl_insecure": "0",
        "benchmark_id": "h2-tls-scaling-v1",
        "schema_version": "2",
        "mode": mode,
        "label": mode.replace("-", "_"),
        "git_dirty": "no",
        "flake_lock_sha256": digest(root / "flake.lock"),
        "dependency_manifest_sha256": digest(root / "build.zig.zon"),
        "zig_version": "0.17.1",
        "connections": CONNECTIONS,
        "streams": STREAMS,
        "samples": "3",
        "duration_seconds": "10",
        "warmup_seconds": "2",
        "threads": "8",
        "requests": "100000000",
        "h2load_extra_args": "",
        "max_clients": "2048",
        "workers": "4",
        "cpu_affinity": "0",
        "listener_port": "8443",
        "listener_released": "yes",
        "server_shutdown": "clean",
        "server_log_shutdown": "clean",
        "run_status": "complete",
        "cpu_observation": "ps_cpu_percent_rolling_average" if mac else "process_cpu_seconds",
    }
    for key, value in expected.items():
        require(meta.get(key) == value, f"{mode}: incorrect or missing {key}")
    require(
        meta["platform"] in ("Linux", "Darwin")
        and meta["backend"] in (("kqueue",) if mac else ("epoll", "io_uring")),
        "invalid backend",
    )
    require(re.fullmatch("[a-f0-9]{40}", meta["git_revision"]), "invalid revision")
    if tls:
        require(
            re.fullmatch(r"(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}", meta["certificate_sha256"]),
            "missing certificate fingerprint",
        )
    version = re.search(r"nghttp2/(\d+)\.(\d+)\.(\d+)", meta["h2load_version"])
    require(version and tuple(map(int, version.groups())) >= (1, 69, 0), "invalid h2load")
    listener = prefix("listener.txt").read_text()
    pid = int(meta["server_pid"])
    tool = meta["listener_tool"]
    require(tool in (("lsof",) if mac else ("ss", "lsof")), "invalid listener tool")
    pattern = rf"^\S+\s+{pid}\s.*:8443\s+\(LISTEN\)" if tool == "lsof" else rf":8443\s.*pid={pid},"
    require(pid > 0 and re.search(pattern, listener, re.MULTILINE), "missing listener owner")
    require(prefix("run.status").read_text() == "complete\n", f"{mode}: incomplete")
    require(prefix("body.bin").read_bytes() == b"hello from a TLS worker group", "wrong body")
    log = prefix("server.log").read_text()
    require(
        not re.search("panic|protocol[ _-]*error|libxev.*invalid state", log, re.IGNORECASE),
        "server log error",
    )
    workers = prefix("workers.tsv").read_text()
    indices = re.findall(r"worker_accepts index=(\d+) accepted=\d+ closed=\d+", workers)
    require(
        indices == ["0", "1", "2", "3"]
        and workers.splitlines() == [line for line in log.splitlines() if "worker_accepts" in line],
        "missing worker counts",
    )
    return meta


def sample(path, row, tls):
    raw = path.read_text()
    rate, count = row[4:6]
    require(
        re.fullmatch(r"\d+(?:\.\d+)?", rate)
        and 0 < float(rate) < math.inf
        and count.isdecimal()
        and int(count) > 0
        and row[6:10] == ["0"] * 4,
        f"{path}: bad sample counters",
    )
    timing = re.findall(
        r"^spawning thread #(\d+): (\d+) total client\(s\)\. Timing-based test with "
        r"2s of warm-up time and 10s of main duration for measurements\.$",
        raw,
        re.MULTILINE,
    )
    require(
        sorted(timing) == [(str(n), str(int(row[1]) // 8)) for n in range(8)],
        f"{path}: unexpected concurrency, duration or warmup",
    )
    patterns = [
        "^Application protocol: " + ("h2" if tls else "h2c") + "$",
        rf"^finished in .*?, {re.escape(rate)} req/s,",
        rf"^requests: .*? {count} succeeded, 0 failed, 0 errored, 0 timeout$",
        rf"^status codes: {count} 2xx, 0 3xx, 0 4xx, 0 5xx$",
        r"^request\s*:\s+" + r"\s+".join(map(re.escape, row[10:])) + r"\s",
    ]
    if tls:
        patterns.append(r"^TLS Protocol: TLSv1\.3$")
    for pattern in patterns:
        require(re.search(pattern, raw, re.MULTILINE), f"{path}: raw output disagrees with {pattern}")
    times = []
    for text in row[10:]:
        match = re.fullmatch(r"(\d+(?:\.\d+)?)(us|ms|s)", text)
        require(match, f"{path}: invalid latency")
        times.append(float(match[1]) * {"us": 1, "ms": 1000, "s": 1000000}[match[2]])
    require(0 < times[4] < math.inf, f"{path}: invalid p99")
    return float(rate), round(times[4], 3)


def cohorts(root, prefix, meta):
    rows = list(
        table(
            prefix("summary.tsv"),
            "cohort connections streams sample rate succeeded "
            "failed errored timeout non_2xx min max median p95 p99 mean sd",
        )
    )
    stats = list(
        table(
            prefix("cohort_medians.tsv"),
            "cohort rate_median rate_min rate_max p99_median_us p99_min_us p99_max_us",
        )
    )
    require(len(rows) == 30 and len(stats) == 10, "matrix size mismatch")
    yield "| Cohort | Median req/s | Range | Median p99 us | Range | Raw samples |"
    yield "|---|---:|---:|---:|---:|---|"
    for index, (c, m) in enumerate(itertools.product(CONNECTIONS.split(), STREAMS.split())):
        key = f"{meta['label']}_c{c}_m{m}"
        values = []
        links = []
        for i in range(3):
            row = rows[index * 3 + i]
            require(row[:4] == [key, c, m, str(i + 1)], f"{key}: sample mismatch")
            path = root / f"{key}_{i + 1}.txt"
            values.append(sample(path, row, meta["mode"] == "tls-cluster"))
            links.append(f"[{i + 1}](raw/{path.name})")
        expected = []
        for column in zip(*values):
            low, mid, high = sorted(column)
            expected.extend([mid, low, high])
        name, rate, lo, hi, p99, first, last = stats[index]
        require(
            name == key and list(map(float, stats[index][1:])) == expected,
            f"{key}: invalid median or spread",
        )
        yield f"| {key} | {rate} | {lo}-{hi} | {p99} | {first}-{last} | {' '.join(links)} |"


def report(root):
    identity = None
    sections = []
    for mode in MODES:
        label = mode.replace("-", "_")

        def prefix(name, label=label):
            return root / f"{label}_{name}"

        meta = metadata(root, prefix, mode)
        host = [
            meta[k]
            for k in (
                "hostname",
                "platform",
                "kernel",
                "backend",
                "git_revision",
                "zig_version",
                "h2load_version",
            )
        ]
        require(
            all(v and v != "unknown" for v in host) and identity in (None, host),
            "missing or mixed host, backend or toolchain",
        )
        identity = host
        sections.extend(
            [
                f"## [{mode}](raw/{label}_metadata.txt)",
                "",
                resources(prefix, meta),
                "",
                *cohorts(root, prefix, meta),
                "",
            ]
        )
    return "\n".join(
        [
            "# H2 cluster characterization",
            "",
            " / ".join(identity),
            "",
            (
                "Three 10 s samples after 2 s warmup per sample. Extract the external "
                "archive here to follow raw links. Clean-clone replay is unavailable."
            ),
            "",
            *sections,
        ]
    )


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def package(raw, output, text):
    require(not output.resolve().is_relative_to(raw.resolve()), "output must be outside raw")
    output.mkdir()
    archive = output / "raw.tar.gz"
    with tarfile.open(archive, "w:gz") as files:
        files.add(raw, arcname="raw")
    readme = output / "README.md"
    readme.write_text(text + f"\nExternal raw.tar.gz SHA-256 `{digest(archive)}`\n")
    (output / "manifest.sha256").write_text(f"{digest(readme)}  README.md\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("raw", type=Path)
    parser.add_argument("output", type=Path, nargs="?")
    args = parser.parse_args()
    try:
        text = report(args.raw)
        if args.output:
            package(args.raw, args.output, text)
        else:
            print(text)
    except (KeyError, ValueError, OSError) as error:
        sys.exit(f"invalid H2 matrix: {error}")

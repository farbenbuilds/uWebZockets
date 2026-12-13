"""Exercise the offline H2 matrix gate without starting a server."""

import hashlib
import itertools
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

CHECK = Path(__file__).resolve().parents[1] / "scripts/check_h2_matrix.py"


def fixture(root, mode, darwin=False):
    for file in ("flake.lock", "build.zig.zon"):
        (root / file).write_bytes(b"synthetic")
    pin = hashlib.sha256(b"synthetic").hexdigest()
    env = "h2_tls_scaling_v1.env"
    (root / env).write_bytes((CHECK.parents[1] / "benchmarks" / env).read_bytes())
    (root / "provenance.txt").write_text(
        "a" * 40 + "\nsynthetic host\n0.17.1\ncurl 8\nOpenSSL 3\nh2load nghttp2/1.69.0\n"
        "workflow_run=local attempt=local\nzig build -j3 -Doptimize=fast\n"
    )
    prefix = mode.replace("-", "_")

    def save(name, text):
        (root / f"{prefix}_{name}").write_text(text)

    tls = mode == "tls-cluster"
    tool = "lsof" if darwin else "ss"
    save(
        "listener.txt",
        "server 42 user 5u IPv6 TCP *:8443 (LISTEN)\n"
        if darwin
        else 'LISTEN 0 128 127.0.0.1:8443 *:* users:(("server",pid=42,fd=5))\n',
    )
    save(
        "metadata.txt",
        f"""benchmark_id=h2-tls-scaling-v1
schema_version=2
label={prefix}
mode={mode}
hostname=local
uname=synthetic host
recorded_at=2026-01-01T00:00:00Z
server_command=./zig-out/bin/tls_cluster
server_binary=./zig-out/bin/tls_cluster
output_directory=/tmp/raw
cpu_model=synthetic
nproc=4
physical_cores=4
cpu_quota={"not_applicable_native_host" if darwin else "2.000 cores"}
backend_fallback_status={"not_applicable_static_backend" if darwin else "not_exposed"}
memlock_kb=8192
open_files=4096
open_files_required=2176
workers_source=UWZ_WORKERS
load_started_s=1767225601
load_finished_s=1767225961
kernel=1
platform={"Darwin" if darwin else "Linux"}
backend={"kqueue" if darwin else "epoll"}
listener_tool={tool}
listener_port=8443
url={"https" if tls else "http"}://127.0.0.1:8443/
alpn={"h2" if tls else "not_applicable"}
curl_insecure=0
server_pid=42
listener_released=yes
git_revision={"a" * 40}
git_dirty=no
flake_lock_sha256={pin}
dependency_manifest_sha256={pin}
certificate_sha256={":".join(["AB"] * 32) if tls else "unknown"}
zig_version=0.17.1
h2load_version=h2load nghttp2/1.69.0
h2load_extra_args=
connections=64 256 512 1024 2048
streams=1 8
samples=3
duration_seconds=10
warmup_seconds=2
threads=8
requests=100000000
max_clients=2048
workers=4
cpu_affinity=0
cpu_observation={"ps_cpu_percent_rolling_average" if darwin else "process_cpu_seconds"}
rss_samples=363
rss_first_kb=20
rss_peak_kb=40
rss_last_kb=30
server_shutdown=clean
server_log_shutdown=clean
run_status=complete
""",
    )
    save("run.status", "complete\n")
    workers = "".join(f"info: worker_accepts index={i} accepted=1 closed=1\n" for i in range(4))
    save("server.log", workers)
    save("workers.tsv", workers)
    save("body.bin", "hello from a TLS worker group")
    save(
        "cpu_rss.tsv",
        "timestamp_s\tcpu_seconds\tcpu_percent_rolling_average\trss_kb\n"
        + "".join(
            f"{i}\t" + ("\t1.2" if darwin else "1.2\t") + f"\t{rss}\n"
            for i, rss in enumerate([20] + [40] * 361 + [30], 1767225600)
        ),
    )
    rows = [
        "cohort connections streams sample rate succeeded failed errored timeout non_2xx min max median p95 p99 mean sd"
    ]
    spreads = ["cohort rate_median rate_min rate_max p99_median_us p99_min_us p99_max_us"]
    for c, m in itertools.product([64, 256, 512, 1024, 2048], [1, 8]):
        key = f"{prefix}_c{c}_m{m}"
        spreads.append(f"{key} 2 1 3 2000 1000 3000")
        for i, rate in enumerate([3, 1, 2], 1):
            times = f"1us 5ms 1ms 1ms {rate}ms 1ms 1us"
            rows.append(f"{key} {c} {m} {i} {rate} 10 0 0 0 0 {times}")
            timing = "".join(
                f"spawning thread #{n}: {c // 8} total client(s). Timing-based test "
                "with 2s of warm-up time and 10s of main duration for measurements.\n"
                for n in range(8)
            )
            save(
                f"c{c}_m{m}_{i}.txt",
                timing
                + ("TLS Protocol: TLSv1.3\n" if tls else "")
                + f"Application protocol: {'h2' if tls else 'h2c'}\n"
                f"finished in 12s, {rate} req/s, 1B/s\n"
                "requests: 10 total, 10 started, 10 done, 10 succeeded, 0 failed, 0 errored, 0 timeout\n"
                f"status codes: 10 2xx, 0 3xx, 0 4xx, 0 5xx\nrequest : {times} 0.00%\n",
            )
    save("summary.tsv", "\n".join(rows).replace(" ", "\t") + "\n")
    save("cohort_medians.tsv", "\n".join(spreads).replace(" ", "\t") + "\n")


class Matrix(unittest.TestCase):
    def check(self, root, valid):
        result = subprocess.run(["python3", CHECK, root], check=False, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if valid else 1, result.stderr)
        if valid:
            self.assertIn("tls_cluster_c2048_m8", result.stdout)
        return result.stdout

    def run_package(self, root, output, *extra):
        return subprocess.run(
            ["python3", CHECK, root, output, *extra],
            check=False,
            capture_output=True,
            text=True,
        )

    def test_linux_quota_pair(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            left = root / "plaintext_cluster_metadata.txt"
            right = root / "tls_cluster_metadata.txt"
            fixture(root, "plaintext-cluster")
            fixture(root, "tls-cluster")
            originals = [(path, path.read_text()) for path in (left, right)]
            for a, b, valid in (
                ("unknown", "unknown", True),
                ("unlimited", "unlimited", True),
                ("unknown", "unlimited", False),
                ("2.000 cores", "unknown", False),
                ("2.000 cores", "1.000 cores", False),
                ("invalid", "invalid", False),
            ):
                with self.subTest(a=a, b=b):
                    for (path, text), value in zip(originals, (a, b), strict=True):
                        path.write_text(text.replace("2.000 cores", value))
                    report = self.check(root, valid)
                    if a == b == "unknown":
                        self.assertIn("CPU quota unavailable", report)
            for path, text in originals:
                path.write_text(text.replace("physical_cores=4", "physical_cores=unknown"))
            self.check(root, True)
            left.write_text(originals[0][1])
            self.check(root, False)

    def test_process_cgroup(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            membership = root / "membership"
            membership.write_text("0::/jobs/worker\n")
            group = root / "jobs/worker"
            group.mkdir(parents=True)

            def check(value):
                output = subprocess.check_output(
                    ["sh", CHECK.with_name("h2_cpu_quota.sh"), membership, root], text=True
                )
                self.assertEqual(output.strip(), value)

            check("unknown")
            (group / "cpu.max").write_text("max 100000\n")
            check("unlimited")
            (group.parent / "cpu.max").write_text("150000 100000\n")
            check("1.500 cores")
            (group / "cpu.max").write_text("50000 100000\n")
            check("0.500 cores")
            membership.write_text("3:cpu,cpuacct:/worker\n0::/\n")
            legacy = root / "cpu/worker"
            legacy.mkdir(parents=True)
            (legacy / "cpu.cfs_quota_us").write_text("200000\n")
            (legacy / "cpu.cfs_period_us").write_text("100000\n")
            check("2.000 cores")

    def test_runner_rejects_inconsistent_status_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixture(root, "plaintext-cluster")
            raw = (root / "plaintext_cluster_c64_m1_1.txt").read_text()

            def executable(name, content):
                path = root / name
                path.write_text(content)
                path.chmod(0o755)
                return path

            server = executable("server", f"""#!{sys.executable}
import os
import signal
from pathlib import Path

signal.signal(signal.SIGTERM, lambda *_: exit(0))
Path(os.environ["FIXTURE_PID"]).write_text(str(os.getpid()))
signal.pause()
""")
            executable("uname", '#!/bin/sh\n[ "$1" != -s ] || echo Darwin\n')
            executable("ps", """#!/bin/sh
case "$4" in %cpu=) echo '0.0 40' ;; esac
""")
            executable("lsof", """#!/bin/sh
pid=$(cat "$FIXTURE_PID" 2>/dev/null) && kill -0 "$pid" 2>/dev/null || exit 1
printf 'server %s fixture 1 KQUEUE\n' "$pid"
""")
            executable("curl", """#!/bin/sh
while [ "$1" != --output ]; do shift; done
printf 'hello from a TLS worker group' >"$2"
echo '2 200'
""")
            executable("h2load", """#!/bin/sh
case "$1" in
    --version) echo 'h2load nghttp2/1.70.0' ;;
    -n) [ -s "$FIXTURE_PID" ] && echo 'requests: 1 succeeded' ;;
    *) cat "$FIXTURE_SAMPLE" ;;
esac
""")
            for count in (10, 9, 11):
                with self.subTest(status_2xx=count):
                    output = root / f"output-{count}"
                    reply = root / "sample.txt"
                    reply.write_text(raw.replace("10 2xx", f"{count} 2xx"))
                    result = subprocess.run(
                        ["sh", CHECK.with_name("benchmark_h2_tls.sh"), "fixture", server,
                         output, "http://127.0.0.1:8443/"],
                        env={
                            "PATH": f"{root}:{os.environ['PATH']}",
                            "UWZ_MODE": "plaintext-cluster",
                            "UWZ_MAX_CLIENTS": "2048",
                            "FIXTURE_PID": str(root / f"pid-{count}"),
                            "FIXTURE_SAMPLE": str(reply),
                        },
                        capture_output=True, text=True, timeout=30, check=False,
                    )
                    self.assertEqual(
                        (output / "fixture_c64_m1_1.txt").read_bytes(), reply.read_bytes()
                    )
                    summary = (output / "fixture_summary.tsv").read_text().splitlines()
                    if count == 10:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(len(summary), 31)
                    else:
                        self.assertEqual(len(summary), 1)
                        self.assertEqual(result.returncode, 1, result.stderr)
                        self.assertIn(f"succeeded=10 2xx={count}", result.stderr)
                        self.assertEqual((output / "fixture_c64_m1_rates.txt").stat().st_size, 0)

    def test_review_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for mode in ("plaintext-cluster", "tls-cluster"):
                fixture(root, mode, True)
            self.check(root, True)
            path = root / "tls_cluster_c64_m1_1.txt"
            raw = path.read_text()
            for field in ("total", "started", "done"):
                for replacement in ("", f"9 {field}, "):
                    path.write_text(raw.replace(f"10 {field}, ", replacement))
                    with self.subTest(counter=field, replacement=replacement):
                        self.check(root, False)
            path.write_text(raw)
            for count in (9, 11):
                with self.subTest(status_2xx=count):
                    path.write_text(raw.replace("10 2xx", f"{count} 2xx"))
                    self.check(root, False)
            path.write_text(raw)
            self.check(root, True)
            for filename in ("provenance.txt", "h2_tls_scaling_v1.env"):
                path = root / filename
                original = path.read_bytes()
                path.unlink()
                with self.subTest(missing=filename):
                    self.check(root, False)
                path.write_bytes(original)
            path = root / "tls_cluster_metadata.txt"
            meta = path.read_text()
            for key in (
                "recorded_at",
                "cpu_model",
                "nproc",
                "cpu_quota",
                "open_files",
                "open_files_required",
                "memlock_kb",
                "workers_source",
                "server_command",
                "output_directory",
            ):
                path.write_text(
                    "".join(line for line in meta.splitlines(True) if not line.startswith(key + "="))
                )
                with self.subTest(missing=key):
                    self.check(root, False)
            cpu = root / "tls_cluster_cpu_rss.tsv"
            rows = cpu.read_text().splitlines(True)
            for length in (1, 350):
                cpu.write_text("".join(rows[: length + 1]))
                peak = 20 if length == 1 else 40
                path.write_text(
                    meta.replace("rss_samples=363", f"rss_samples={length}")
                    .replace("rss_last_kb=30", f"rss_last_kb={peak}")
                    .replace("rss_peak_kb=40", f"rss_peak_kb={peak}")
                )
                with self.subTest(truncated=length):
                    self.check(root, False)

    def test_package(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "raw"
            root.mkdir()
            output = root.parent / "results"
            for mode in ("plaintext-cluster", "tls-cluster"):
                fixture(root, mode)
            subprocess.run(["python3", CHECK, root, output], check=True)
            self.assertEqual(
                sorted(p.name for p in output.iterdir()), ["README.md", "manifest.sha256", "raw.tar.gz"]
            )
            readme = (output / "README.md").read_bytes()
            text = readme.decode()
            archive = output / "raw.tar.gz"
            self.assertIn(hashlib.sha256(archive.read_bytes()).hexdigest(), text)
            self.assertEqual(
                (output / "manifest.sha256").read_text(),
                hashlib.sha256(readme).hexdigest() + "  README.md\n",
            )
            self.assertNotIn("](raw/", text)
            self.assertIn("`raw/plaintext_cluster_metadata.txt`", text)
            self.assertIn("`raw/tls_cluster_c64_m1_1.txt`", text)
            with tarfile.open(archive) as files:
                self.assertIn("raw/tls_cluster_c2048_m8_3.txt", files.getnames())

    def test_package_reuses_external_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "raw"
            root.mkdir()
            output = root.parent / "results"
            output.mkdir()
            for mode in ("plaintext-cluster", "tls-cluster"):
                fixture(root, mode)
            archive = root.parent / "retained.tar.gz"
            with tarfile.open(archive, "w:gz") as files:
                files.add(root, arcname="raw")
            subprocess.run(["python3", CHECK, root, output, "--archive", archive], check=True)
            self.assertEqual(sorted(p.name for p in output.iterdir()), ["README.md", "manifest.sha256"])
            readme = (output / "README.md").read_bytes()
            text = readme.decode()
            self.assertIn(hashlib.sha256(archive.read_bytes()).hexdigest(), text)
            self.assertNotIn("](raw/", text)
            self.assertEqual(
                (output / "manifest.sha256").read_text(),
                hashlib.sha256(readme).hexdigest() + "  README.md\n",
            )

    def test_package_rejects_preexisting_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "raw"
            root.mkdir()
            for mode in ("plaintext-cluster", "tls-cluster"):
                fixture(root, mode)
            output = root.parent / "results"
            output.mkdir()
            result = self.run_package(root, output)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("invalid H2 matrix:", result.stderr)
            self.assertEqual(list(output.iterdir()), [])
            (output / "README.md").write_text("retained\n")
            (output / "keep.txt").write_text("retained\n")
            archive = root.parent / "retained.tar.gz"
            with tarfile.open(archive, "w:gz") as files:
                files.add(root, arcname="raw")
            result = self.run_package(root, output, "--archive", archive)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("invalid H2 matrix:", result.stderr)
            self.assertEqual((output / "README.md").read_text(), "retained\n")
            self.assertEqual((output / "keep.txt").read_text(), "retained\n")
            self.assertFalse((output / "manifest.sha256").exists())

    def test_package_rejects_mismatched_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "raw"
            root.mkdir()
            for mode in ("plaintext-cluster", "tls-cluster"):
                fixture(root, mode)
            archive = root.parent / "raw.tar.gz"
            with tarfile.open(archive, "w:gz") as files:
                files.add(root, arcname="raw")
            output = root.parent / "results"
            path = root / "tls_cluster_c64_m1_1.txt"
            original = path.read_bytes()
            path.write_bytes(original + b"tampered\n")
            result = self.run_package(root, output, "--archive", archive)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("external archive member differs", result.stderr)
            self.assertFalse(output.exists())
            path.write_bytes(original)
            (root / "extra.txt").write_text("extra\n")
            result = self.run_package(root, output, "--archive", archive)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("external archive members differ", result.stderr)
            self.assertFalse(output.exists())

    def test_package_rejects_corrupt_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "raw"
            root.mkdir()
            for mode in ("plaintext-cluster", "tls-cluster"):
                fixture(root, mode)
            archive = root.parent / "raw.tar.gz"
            archive.write_bytes(b"not a gzip stream")
            output = root.parent / "results"
            result = self.run_package(root, output, "--archive", archive)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("invalid H2 matrix:", result.stderr)
            self.assertIn("unreadable", result.stderr)
            self.assertNotIn("Traceback", result.stderr)
            self.assertFalse(output.exists())

    def test_matrix_rejects_missing_cohort(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for darwin in (False, True):
                for mode in ("plaintext-cluster", "tls-cluster"):
                    fixture(root, mode, darwin)
                self.check(root, True)
                for suffix, fragment in [
                    ("summary.tsv", "tls_cluster_c2048_m8"),
                    ("cohort_medians.tsv", "2000"),
                    ("run.status", "complete"),
                    ("listener.txt", "42"),
                    ("cpu_rss.tsv", "1.2"),
                    ("metadata.txt", "rss_peak_kb=40"),
                    ("metadata.txt", "server_shutdown=clean"),
                    ("metadata.txt", "hostname=local"),
                    ("metadata.txt", hashlib.sha256(b"synthetic").hexdigest()),
                    ("metadata.txt", "AB:AB"),
                    ("metadata.txt", "kqueue" if darwin else "epoll"),
                    ("metadata.txt", "warmup_seconds=2"),
                    ("metadata.txt", "duration_seconds=10"),
                    ("workers.tsv", "index=1"),
                    ("c64_m1_1.txt", "Application protocol: h2"),
                    ("c64_m1_1.txt", "2s of warm-up"),
                    ("c64_m1_1.txt", "0 failed"),
                    ("c64_m1_1.txt", "TLSv1.3"),
                ]:
                    path = root / ("tls_cluster_" + suffix)
                    data = path.read_text()
                    path.write_text(data.replace(fragment, "invalid", 1))
                    with self.subTest(fragment=fragment):
                        self.check(root, False)
                    path.write_text(data)
                (root / "plaintext_cluster_c512_m8_2.txt").unlink()
                self.check(root, False)


if __name__ == "__main__":
    unittest.main()

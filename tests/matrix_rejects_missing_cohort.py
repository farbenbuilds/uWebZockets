"""Exercise the offline H2 matrix gate without starting a server."""

import hashlib
import itertools
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

CHECK = Path(__file__).resolve().parents[1] / "scripts/check_h2_matrix.py"


def fixture(root, mode, darwin=False):
    for file in ("flake.lock", "build.zig.zon"):
        (root / file).write_bytes(b"synthetic")
    pin = hashlib.sha256(b"synthetic").hexdigest()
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
rss_samples=3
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
            for i, rss in enumerate([20, 40, 30], 1)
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
            archive = output / "raw.tar.gz"
            self.assertIn(hashlib.sha256(archive.read_bytes()).hexdigest(), readme.decode())
            self.assertEqual(
                (output / "manifest.sha256").read_text(),
                hashlib.sha256(readme).hexdigest() + "  README.md\n",
            )
            with tarfile.open(archive) as files:
                self.assertIn("raw/tls_cluster_c2048_m8_3.txt", files.getnames())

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

#!/usr/bin/env sh
# Run from a clean checkout. Keep temporary keys outside the evidence tree.
set -eu
cd "$(dirname "$0")/.."
. ./benchmarks/h2_tls_scaling_v1.env
[ "$#" -eq 1 ] && [ -n "$1" ] || { echo "usage: run_h2_matrix.sh /absolute/new-directory" >&2; exit 2; }
case "$1" in
    /*) work=$1 ;;
    *) echo "expected absolute output path" >&2; exit 2 ;;
esac
mkdir "$work"
raw=$work/raw
mkdir "$raw"
status=$(git status --porcelain)
[ -z "$status" ] || { echo "clean checkout and external output directory required" >&2; exit 1; }
[ "$(zig version)" = 0.17.1 ] || { echo "requires Zig 0.17.1" >&2; exit 1; }
h2load_path=$(command -v h2load) || { echo "pinned h2load is required" >&2; exit 1; }
h2load_version=$("$h2load_path" --version)
[ "$h2load_version" = 'h2load nghttp2/1.70.0 uwz-timed-accounting-v1' ] || {
    echo "requires the pinned h2load from scripts/h2_load/default.nix (found $h2load_version)" >&2
    exit 1
}
python3 tests/matrix_rejects_missing_cohort.py
keys=$(mktemp -d)
trap 'rm -rf "$keys"' EXIT
export LC_ALL=C
export UWZ_WORKERS=4 UWZ_MAX_CLIENTS=2048 UWZ_CPU_AFFINITY=0
export UWZ_TLS_BIND=127.0.0.1 UWZ_TLS_PORT=8443
unset UWEBZOCKETS_WORKERS UWZ_TLS_CERT UWZ_TLS_KEY UWZ_H2LOAD_EXTRA_ARGS UWZ_CURL_INSECURE
cp benchmarks/h2_tls_scaling_v1.env build.zig.zon flake.lock "$raw/"
{
    git rev-parse HEAD
    uname -a
    zig version
    curl --version
    openssl version
    printf '%s\n' "$h2load_version"
    printf 'h2load_path=%s\n' "$h2load_path"
    printf 'h2load_source_revision=85e300c79fb6dbcfa9c1013215c8710c1c2cd3d2\n'
    printf 'h2load_executable_sha256=%s\n' "$(openssl dgst -sha256 -r "$h2load_path" | cut -d ' ' -f 1)"
    printf 'h2load_correction_sha256=%s\n' "$(openssl dgst -sha256 -r scripts/h2_load/timed_accounting.patch | cut -d ' ' -f 1)"
    printf 'workflow_run=%s attempt=%s\n' "${GITHUB_RUN_ID:-local}" "${GITHUB_RUN_ATTEMPT:-local}"
    printf 'zig build -j3 -Doptimize=%s\n' "$BUILD_OPTIMIZE"
} >"$raw/provenance.txt"
zig build -j3 -Doptimize="$BUILD_OPTIMIZE" >"$raw/build.log" 2>&1 || {
    cat "$raw/build.log" >&2
    exit 1
}

server=./zig-out/bin/tls_cluster
runner=./scripts/benchmark_h2_tls.sh
UWZ_MODE=plaintext-cluster "$runner" plaintext_cluster "$server" "$raw" http://127.0.0.1:8443/

export UWZ_TLS_CERT="$keys/leaf.pem" UWZ_TLS_KEY="$keys/leaf.key"
export SSL_CERT_FILE="$keys/ca.pem" CURL_CA_BUNDLE="$keys/ca.pem"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=H2-local-CA \
    -keyout "$keys/ca.key" -out "$SSL_CERT_FILE" -addext basicConstraints=critical,CA:TRUE
openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost \
    -keyout "$UWZ_TLS_KEY" -out "$keys/leaf.csr"
printf 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' >"$keys/extensions"
openssl x509 -req -in "$keys/leaf.csr" -CA "$SSL_CERT_FILE" -CAkey "$keys/ca.key" \
    -CAcreateserial -days 1 -extfile "$keys/extensions" -out "$UWZ_TLS_CERT"
UWZ_MODE=tls-cluster "$runner" tls_cluster "$server" "$raw" https://127.0.0.1:8443/
python3 scripts/check_h2_matrix.py "$raw" "$work/results"

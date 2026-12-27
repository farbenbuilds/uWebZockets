#!/usr/bin/env sh
# Optional integration fixture. Use a local binary and a fresh loopback store.
set -eu
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."
if [ -z "${UWZ_MINIO_BIN:-}" ] && ! command -v minio >/dev/null 2>&1; then
    printf '%s\n' 'Skipping MinIO integration because no local minio binary was found. Set UWZ_MINIO_BIN to enable it.'
    exit 0
fi
minio_bin=${UWZ_MINIO_BIN:-minio}
command -v "$minio_bin" >/dev/null || { printf '%s\n' 'Configured MinIO binary is unavailable.' >&2; exit 1; }

umask 077
directory=$(mktemp -d "${TMPDIR:-/tmp}/uwz_minio.XXXXXXXX")
pid=
app_pid=
cleanup()
{
    if [ -n "$app_pid" ]; then
        # Cleanup is best effort if the app already exited.
        kill "$app_pid" 2>/dev/null || true
        wait "$app_pid" 2>/dev/null || true
    fi
    if [ -n "$pid" ]; then
        # The process can exit on its own after an initialization error.
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$directory"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

mkdir "$directory/certs" "$directory/home" "$directory/data"
UWZ_MINIO_TEST_CA=$directory/ca.pem
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=uwz-minio-test-ca \
    -keyout "$directory/ca.key" -out "$UWZ_MINIO_TEST_CA" 2>"$directory/cert.log"
openssl req -newkey rsa:2048 -nodes -subj /CN=localhost \
    -keyout "$directory/certs/private.key" -out "$directory/cert.csr" 2>>"$directory/cert.log"
printf '%s\n' 'subjectAltName=DNS:localhost' 'extendedKeyUsage=serverAuth' >"$directory/extensions.cnf"
openssl x509 -req -days 1 -in "$directory/cert.csr" -CA "$UWZ_MINIO_TEST_CA" \
    -CAkey "$directory/ca.key" -CAcreateserial -extfile "$directory/extensions.cnf" \
    -out "$directory/certs/public.crt" 2>>"$directory/cert.log"

seed=$(od -An -N2 -tu2 /dev/urandom)
UWZ_MINIO_TEST_PORT=$((16000 + seed % 16000))
UWZ_MINIO_TEST_USER=uwz$(openssl rand -hex 8)
UWZ_MINIO_TEST_PASSWORD=$(openssl rand -hex 24)
env -i PATH="$PATH" HOME="$directory/home" MINIO_BROWSER=off MINIO_UPDATE=off \
    MINIO_ROOT_USER="$UWZ_MINIO_TEST_USER" MINIO_ROOT_PASSWORD="$UWZ_MINIO_TEST_PASSWORD" \
    "$minio_bin" server --quiet --address "127.0.0.1:$UWZ_MINIO_TEST_PORT" \
    --certs-dir "$directory/certs" "$directory/data" >"$directory/server.log" 2>&1 &
pid=$!
origin="https://localhost:$UWZ_MINIO_TEST_PORT"
local_curl()
{
    curl -q --http1.1 --noproxy '*' --resolve "localhost:$UWZ_MINIO_TEST_PORT:127.0.0.1" \
        --silent --show-error --fail --cacert "$UWZ_MINIO_TEST_CA" --max-time 5 "$@"
}
if ! local_curl --retry 12 --retry-delay 1 --retry-connrefused "$origin/minio/health/ready" \
    >"$directory/ready" 2>"$directory/health.log"; then
    printf '%s\n' 'MinIO failed to become ready on the disposable HTTPS endpoint.' >&2
    exit 1
fi
kill -0 "$pid"
# Supply the synthetic account on stdin instead of the curl command line.
printf 'user = "%s:%s"\n' "$UWZ_MINIO_TEST_USER" "$UWZ_MINIO_TEST_PASSWORD" |
    local_curl --config - --aws-sigv4 aws:amz:us-east-1:s3 --request PUT \
        --data-binary '' "$origin/uwz-integration" >"$directory/bucket"

export UWZ_MINIO_TEST_PORT UWZ_MINIO_TEST_CA UWZ_MINIO_TEST_USER UWZ_MINIO_TEST_PASSWORD
# A fresh build ID prevents reuse of a previous offline skip.
result=0
"${UWZ_ZIG:-zig}" build test-unit -Ds3=true -Dtest-filter='s3: MinIO integration' \
    --build-id="0x$(openssl rand -hex 16)" --test-timeout 90s "$@" --summary all \
    >"$directory/test.log" 2>&1 || result=$?
check_logs()
{
    if grep -Fq -e "$UWZ_MINIO_TEST_USER" -e "$UWZ_MINIO_TEST_PASSWORD" -e 'X-Amz-Signature=' "$@"; then
        printf '%s\n' 'MinIO test exposed authentication material.' >&2
        exit 1
    elif [ "$?" -ne 1 ]; then
        exit 1
    fi
}
check_logs "$directory/test.log"
if [ "$result" -ne 0 ] || ! grep -Fq '1/1 tests passed' "$directory/test.log"; then
    cat "$directory/test.log" >&2
    exit 1
fi
"${UWZ_ZIG:-zig}" build s3-examples -Ds3=true "$@" --prefix "$directory/examples"
export UWZ_MINIO_CA="$UWZ_MINIO_TEST_CA" UWZ_MINIO_PORT="$UWZ_MINIO_TEST_PORT"
export UWZ_MINIO_ACCESS_KEY="$UWZ_MINIO_TEST_USER" UWZ_MINIO_SECRET_KEY="$UWZ_MINIO_TEST_PASSWORD"
export UWZ_MINIO_REGION=us-east-1 UWZ_MINIO_BUCKET=uwz-integration UWZ_MINIO_KEY=example.txt
unset UWZ_MINIO_SESSION_TOKEN
export UWZ_HTTP_PORT=$((32000 + seed % 12000))
# Keep the actual HTTP server PID when starting through the Nix loader.
case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
    ''|*'*'*) set -- ;;
    *) set -- "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" ;;
esac
"$@" "$directory/examples/bin/s3_presigned_upload" >"$directory/upload.log" 2>&1
"$@" "$directory/examples/bin/s3_minio" >"$directory/route.log" 2>&1 &
app_pid=$!
curl -q --noproxy '*' --fail --silent --show-error --max-time 5 --retry 5 --retry-connrefused \
    --retry-delay 1 --dump-header "$directory/headers" --output "$directory/body" \
    "http://127.0.0.1:$UWZ_HTTP_PORT/object" 2>"$directory/request.log"
kill "$app_pid"
wait "$app_pid"
app_pid=
check_logs "$directory/route.log" "$directory/upload.log" "$directory/headers" "$directory/body"
printf '%s' 'Hello from the presigned uploader' | cmp - "$directory/body"
printf '%s\n' 'MinIO HTTPS integration passed for all ten operations, presigned GET and PUT, and both examples.'

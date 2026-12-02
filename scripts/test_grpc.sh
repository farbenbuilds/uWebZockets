#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
server=${1:-"$root/zig-out/bin/grpc_httparena"}
grpcurl=${GRPCURL:-grpcurl}
h2c_port=${UWZ_GRPC_H2C_PORT:-18080}
tls_port=${UWZ_GRPC_TLS_PORT:-18443}
authorization_probe=uwz-grpc-authorization-probe-2e20a092
cookie_probe=uwz-grpc-cookie-probe-6e01431a
scratch=$(mktemp -d "${TMPDIR:-/tmp}/uwz_grpc_test.XXXXXXXX")
output=${2:-"$scratch/evidence"}
mkdir -p "$output"
server_pid=
echo_pid=

cleanup() {
    local status=$?
    if [[ -n $echo_pid ]]; then
        kill "$echo_pid" 2>/dev/null || true
        wait "$echo_pid" 2>/dev/null || true
    fi
    if [[ -n $server_pid ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    if (( status != 0 )); then
        for log in "$output"/*.log; do
            if [[ -f $log ]]; then
                printf '\n%s\n' "$log" >&2
                cat "$log" >&2
            fi
        done
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT

[[ -x $server ]] || { printf 'missing executable: %s\n' "$server" >&2; exit 1; }
for command in "$grpcurl" curl jq openssl; do
    command -v "$command" >/dev/null
done

umask 077
openssl req -new -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj /CN=localhost -addext 'subjectAltName=IP:127.0.0.1' \
    -keyout "$scratch/key.pem" -out "$scratch/cert.pem" >"$output/openssl.log" 2>&1
printf '\x00\x00\x00\x00\x04\x08\x01\x10\x02' > "$scratch/unary.bin"
printf '\x00\x00\x00\x00\x02\x08\x03' > "$scratch/unary.expected"
printf '\x00\x00\x00\x00\x00' > "$scratch/empty_stream.bin"
# StreamRequest.count is field 3, and 129 exceeds the application limit.
printf '\x00\x00\x00\x00\x03\x18\x81\x01' > "$scratch/invalid_count.bin"

rpc() {
    local method=$1
    shift
    "$grpcurl" "${rpc_transport[@]}" -max-time 5 -emit-defaults \
        -import-path "$root/tests/grpc" -proto benchmark.proto "$@" \
        "127.0.0.1:$port" "benchmark.BenchmarkService/$method"
}

wire() {
    local method=$1 payload=$2
    shift 2
    curl -sS "${curl_transport[@]}" --max-time 3 \
        -H 'content-type: application/grpc' -H 'te: trailers' \
        -H "authorization: Bearer $authorization_probe" -H "cookie: session=$cookie_probe" \
        --data-binary "@$payload" "$@" \
        "$scheme://127.0.0.1:$port/benchmark.BenchmarkService/$method"
}

check_echo() {
    local pipe="$scratch/$mode.fifo"
    local echo_output="$output/$mode.echo.json"
    mkfifo "$pipe"
    rpc EchoSum -d @ < "$pipe" > "$echo_output" 2> "$output/$mode.echo.log" &
    echo_pid=$!
    exec 3> "$pipe"
    printf '%s\n' '{"a": 20, "b": -3}' >&3
    # The first reply must arrive while the request stream remains open.
    for _ in {1..100}; do
        if jq -e '.result == 17' "$echo_output" >/dev/null 2>&1; then break; fi
        if ! kill -0 "$echo_pid" 2>/dev/null; then break; fi
        sleep 0.05
    done
    jq -e '.result == 17' "$echo_output" >/dev/null
    printf '%s\n' '{"a": -4, "b": 1}' >&3
    exec 3>&-
    wait "$echo_pid"
    echo_pid=
    jq -se 'map(.result) == [17, -3]' "$echo_output" >/dev/null
}

check_profile() {
    local mode=$1 port=$2 scheme=http
    local -a server_tls=() rpc_transport=(-plaintext) curl_transport=(--http2-prior-knowledge)
    if [[ $mode == h2 ]]; then
        scheme=https
        server_tls=("$scratch/cert.pem" "$scratch/key.pem")
        rpc_transport=(-cacert "$scratch/cert.pem")
        curl_transport=(--http2 --cacert "$scratch/cert.pem")
    fi
    UWEBZOCKETS_WORKERS=1 "$server" 127.0.0.1 "$port" "${server_tls[@]}" \
        > "$output/$mode.server.log" 2>&1 &
    server_pid=$!
    local header_file="$output/$mode.unary.headers" body_file="$output/$mode.unary.bin" protocol=
    for _ in {1..100}; do
        kill -0 "$server_pid"
        if protocol=$(wire GetSum "$scratch/unary.bin" -D "$header_file" -o "$body_file" \
            -w '%{http_version}' 2> "$output/$mode.curl.log"); then
            break
        fi
        sleep 0.1
    done
    [[ $protocol == 2 ]]
    tr -d '\r' < "$header_file" | awk '
        /^HTTP\/2 200/ { status = 1 }
        /^$/ { trailers = 1 }
        trailers && tolower($0) == "grpc-status: 0" { ok = 1 }
        END { exit !(status && ok) }
    '
    cmp "$scratch/unary.expected" "$body_file"

    rpc GetSum -d '{"a": -300, "b": 17}' > "$output/$mode.unary.json"
    jq -se 'map(.result) == [-283]' "$output/$mode.unary.json" >/dev/null
    rpc StreamSum -d '{"a": -4, "b": 7, "count": 4}' > "$output/$mode.stream.json"
    jq -se 'map(.result) == [3, 3, 3, 3]' "$output/$mode.stream.json" >/dev/null

    local empty_headers="$output/$mode.empty_stream.headers" empty_body="$output/$mode.empty_stream.bin"
    rpc StreamSum -d '{"count":0}' > "$output/$mode.empty_stream.json"
    [[ ! -s $output/$mode.empty_stream.json ]]
    wire StreamSum "$scratch/empty_stream.bin" -D "$empty_headers" -o "$empty_body"
    [[ ! -s $empty_body ]]
    # A successful stream with no messages still sends a separate trailer block.
    tr -d '\r' < "$empty_headers" | awk '
        /^HTTP\// {
            status = $0 ~ /^HTTP\/2 200([[:blank:]]|$)/
            trailers = 0
            success = 0
            next
        }
        /^$/ { trailers = 1 }
        tolower($0) ~ /^grpc-status:/ {
            if (status && trailers && tolower($0) == "grpc-status: 0") success++
            else invalid = 1
        }
        END { exit !(status && success == 1 && !invalid) }
    '

    printf '%s\n' '{"a":1,"b":2}' '{"a":3,"b":4}' '{"a":-11,"b":1}' |
        rpc CollectSum -d @ > "$output/$mode.collect.json"
    jq -se 'map(.result) == [0]' "$output/$mode.collect.json" >/dev/null
    check_echo

    # EchoSum permits 128 requests. The next message must end the stream after its replies.
    jq -cn 'range(129) | {a: ., b: 1}' > "$scratch/echo_limit.json"
    local status=0
    rpc EchoSum -d @ < "$scratch/echo_limit.json" > "$output/$mode.echo_limit.json" \
        2> "$output/$mode.echo_limit.log" || status=$?
    [[ $status == 72 ]]
    jq -se 'map(.result) == [range(1; 129)]' "$output/$mode.echo_limit.json" >/dev/null
    grep -Fq 'Code: ResourceExhausted' "$output/$mode.echo_limit.log"
    grep -Fq 'message count limit exceeded' "$output/$mode.echo_limit.log"

    status=0
    rpc StreamSum -d '{"count":-1}' > "$output/$mode.status.json" 2> "$output/$mode.status.log" || status=$?
    [[ $status == 67 ]]
    grep -Eq 'Code: InvalidArgument' "$output/$mode.status.log"
    grep -Fq 'invalid count: expected 0..128' "$output/$mode.status.log"

    local error_headers="$output/$mode.invalid_count.headers" error_body="$output/$mode.invalid_count.bin"
    wire StreamSum "$scratch/invalid_count.bin" -D "$error_headers" -o "$error_body"
    tr -d '\r' < "$error_headers" | awk '
        /^HTTP\/2 200/ { status = 1 }
        tolower($0) == "grpc-status: 3" { invalid = 1 }
        END { exit !(status && invalid) }
    '
    [[ ! -s $error_body ]]
    kill "$server_pid"
    wait "$server_pid"
    server_pid=

    local redaction_status=0
    grep -aFq -e "$authorization_probe" -e "$cookie_probe" -- \
        "$header_file" "$body_file" "$empty_headers" "$empty_body" "$error_headers" "$error_body" \
        "$output/$mode.server.log" || redaction_status=$?
    if (( redaction_status != 1 )); then
        printf '%s credential redaction check failed\n' "$mode" >&2
        return 1
    fi
    printf '%s RPC modes, response bytes, trailers, mapped error, and credential redaction passed\n' "$mode"
}

"$grpcurl" -version
check_profile h2c "$h2c_port"
check_profile h2 "$tls_port"

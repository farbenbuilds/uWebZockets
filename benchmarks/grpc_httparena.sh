#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

if (( $# != 2 )); then
    printf 'usage: bash %s <HttpArena checkout> <new report directory>\n' "$0" >&2
    exit 2
fi

root=$(git rev-parse --show-toplevel)
arena=$(cd -- "$1" && pwd)
output=$2
server=${UWZ_GRPC_SERVER:-"$root/zig-out/bin/grpc_httparena"}
codec=${UWZ_GRPC_CODEC:-"$root/zig-out/bin/grpc_codec_bench"}
server_cpus=${UWZ_GRPC_SERVER_CPUS:?Set UWZ_GRPC_SERVER_CPUS to the server CPU list}
load_cpus=${UWZ_GRPC_LOAD_CPUS:?Set UWZ_GRPC_LOAD_CPUS to the client CPU list}
workers=${UWEBZOCKETS_WORKERS:-8}
threads=${H2THREADS:-4}
h2c_port=${UWZ_GRPC_H2C_PORT:-8080}
tls_port=${UWZ_GRPC_TLS_PORT:-8443}
h2load=${H2LOAD:-h2load}
request="$arena/requests/grpc-sum.bin"
cert="$arena/certs/server.crt"
key="$arena/certs/server.key"
server_pid=

stop_server() {
    kill "$server_pid"
    wait "$server_pid"
    server_pid=
}

cleanup() {
    if [[ -n $server_pid ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

[[ -x $server && -x $codec && -r $cert && -r $key ]]
printf '\x00\x00\x00\x00\x04\x08\x01\x10\x02' | cmp - "$request"
version=$("$h2load" --version)
if [[ ! $version =~ nghttp2/([0-9]+)\.([0-9]+)\.[0-9]+ ]] ||
    (( BASH_REMATCH[1] < 1 || (BASH_REMATCH[1] == 1 && BASH_REMATCH[2] < 69) )); then
    printf 'h2load 1.69 or later is required: %s\n' "$version" >&2
    exit 1
fi

mkdir -- "$output"
{
    date -u --iso-8601=seconds
    printf '%s\n' "$version"
    zig version
    curl --version
    openssl version
    uname -a
    lscpu
    printf 'server CPUs=%s workers=%s client CPUs=%s threads=%s\n' "$server_cpus" "$workers" "$load_cpus" "$threads"
    printf 'listeners=h2c/127.0.0.1:%s,h2/127.0.0.1:%s\n' "$h2c_port" "$tls_port"
    printf 'memlock=%s nofile=%s\n' "$(ulimit -l)" "$(ulimit -n)"
    cgroup_path=$(awk -F: '$1 == 0 { print $3; exit }' /proc/self/cgroup)
    if [[ -r /sys/fs/cgroup$cgroup_path/cpu.max ]]; then
        printf 'CPU quota: '
        cat "/sys/fs/cgroup$cgroup_path/cpu.max"
    fi
    if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
        printf 'CPU 0 governor: '
        cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor
    fi
    git -C "$arena" rev-parse HEAD
    git -C "$root" rev-parse HEAD
    git -C "$root" status --short
    git -C "$root" diff --binary HEAD | sha256sum
    git -C "$root" ls-files --others --exclude-standard -z |
        (cd -- "$root" && xargs -0 -r sha256sum)
    sha256sum "$root/build.zig.zon" "$root/flake.lock" "$server" "$codec" "$request" "$cert"
    printf '%s\n' 'request=000000000408011002 reply=00000000020803 grpc-status=0'
    printf '%s\n' 'connections=256,1024 streams=100 duration_seconds=5 warmup_seconds=0 samples=3 summary=best'
} > "$output/run.txt"

for sample in 1 2 3; do
    taskset -c "$server_cpus" "$codec" 10000000 > "$output/codec.$sample.txt"
done

run_profile() {
    local profile=$1 port=$2 scheme=$3
    local -a credentials=() curl_options=(--http2-prior-knowledge)
    local application_protocol=h2c
    if [[ $scheme == https ]]; then
        credentials=("$cert" "$key")
        curl_options=(--http2 --cacert "$cert")
        application_protocol=h2
    fi
    local url="$scheme://127.0.0.1:$port/benchmark.BenchmarkService/GetSum"
    UWEBZOCKETS_WORKERS="$workers" taskset -c "$server_cpus" \
        "$server" 127.0.0.1 "$port" "${credentials[@]}" > "$output/$profile.server.log" 2>&1 &
    server_pid=$!
    local protocol= header="$output/$profile.headers" body="$output/$profile.bin"
    for _ in {1..100}; do
        kill -0 "$server_pid"
        if protocol=$(curl -sS "${curl_options[@]}" --max-time 3 \
            -H 'content-type: application/grpc' -H 'te: trailers' --data-binary "@$request" \
            -D "$header" -o "$body" -w '%{http_version}' "$url" 2> "$output/$profile.curl.log"); then
            break
        fi
        sleep 0.1
    done
    [[ $protocol == 2 ]]
    tr -d '\r' < "$header" | awk '
        /^HTTP\/2 200/ { status = 1 }
        /^$/ { trailers = 1 }
        trailers && tolower($0) == "grpc-status: 0" { ok = 1 }
        END { exit !(status && ok) }
    '
    printf '\x00\x00\x00\x00\x02\x08\x03' | cmp - "$body"
    ss -ltnp "sport = :$port" > "$output/$profile.listener.txt"
    grep -Fq "pid=$server_pid," "$output/$profile.listener.txt"
    ls -l "/proc/$server_pid/fd" > "$output/$profile.fd.txt"
    if grep -Fq 'anon_inode:[io_uring]' "$output/$profile.fd.txt"; then
        printf 'io_uring\n' > "$output/$profile.backend.txt"
    else
        grep -Fq 'anon_inode:[eventpoll]' "$output/$profile.fd.txt"
        printf 'epoll\n' > "$output/$profile.backend.txt"
    fi

    local -a load_args=("$url" -d "$request" -H 'content-type: application/grpc' -H 'te: trailers' -m 100)
    local connections sample log
    log="$output/$profile.exact"
    timeout --kill-after=5s 20s taskset -c "$load_cpus" "$h2load" "${load_args[@]}" \
        -n 200 -c 1 -t 1 --output-file="$log.json" > "$log.txt" 2>&1
    grep -Fxq "Application protocol: $application_protocol" "$log.txt"
    jq -e '.measurements | .requests.succeeded == 200 and .requests.failed == 0 and
        .status_codes["2xx"] == 200 and .traffic.data == 1400' "$log.json" >/dev/null

    for connections in 256 1024; do
        for sample in 1 2 3; do
            log="$output/$profile.$connections.$sample"
            timeout --kill-after=5s 20s taskset -c "$load_cpus" "$h2load" "${load_args[@]}" \
                -c "$connections" -t "$threads" -D 5 --output-file="$log.json" > "$log.txt" 2>&1
            ps -L -p "$server_pid" -o pid,lwp,psr,rss,pcpu > "$log.server.txt"
            grep -Fxq "Application protocol: $application_protocol" "$log.txt"
            # Duration mode can observe headers or DATA for requests still
            # in flight when h2load stops. The finite probe above drains them.
            jq -e '.measurements as $m | $m.requests | .succeeded > 0 and
                .failed == 0 and .errored == 0 and .timeout == 0 and .done == .succeeded and
                $m.status_codes["2xx"] >= .succeeded and $m.status_codes["2xx"] <= .started and
                $m.status_codes["3xx"] == 0 and $m.status_codes["4xx"] == 0 and $m.status_codes["5xx"] == 0 and
                $m.traffic.data >= (.succeeded * 7) and $m.traffic.data <= (.started * 7) and
                $m.performance.request.p99 > 0' \
                "$log.json" >/dev/null
            jq -r --arg name "$profile/$connections/$sample" \
                '.measurements | [ $name, .request_per_second, .performance.request.p99 ] | @tsv' "$log.json"
        done
    done
    stop_server
}

printf 'profile\trequests_per_second\tp99_seconds\n'
run_profile unary-grpc "$h2c_port" http
run_profile unary-grpc-tls "$tls_port" https

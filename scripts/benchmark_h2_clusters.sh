#!/usr/bin/env sh
set -eu

if [ "$#" -ne 2 ]; then
    printf '%s\n' "usage: benchmark_h2_clusters.sh <server-binary> <new-output-directory>" >&2
    exit 2
fi
server_binary=$1
output=$2
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
mkdir "$output"
for mode in plaintext-cluster tls-cluster; do
    printf 'not_run\n' >"$output/$mode.status"
done

record_fork()
{
    pinned=$(sed -n "s|.*github.com/farbenbuilds/$1#\([0-9a-f]\{40\}\)\",|\1|p" "$script_dir/../build.zig.zon")
    revision=${2:-$pinned}
    case "$revision" in '' | *[!0-9a-f]*) return 1 ;; esac
    [ "${#revision}" -eq 40 ] && [ "${#pinned}" -eq 40 ] || return 1
    printf '%s_manifest_revision=%s\n%s_build_revision=%s\n' "$1" "$pinned" "$1" "$revision"
}

export UWEBZOCKETS_WORKERS=${UWEBZOCKETS_WORKERS:-${UWZ_WORKERS:-4}}
export UWZ_MAX_CLIENTS=2048 UWZ_CPU_AFFINITY=0 UWZ_CURL_INSECURE=0
export UWZ_TLS_BIND=127.0.0.1 UWZ_TLS_PORT=${UWZ_TLS_PORT:-8443}
{
    git -C "$script_dir/.." rev-parse HEAD
    uname -a
    openssl dgst -sha256 "$server_binary"
    record_fork libxev "${UWZ_LIBXEV_REVISION:-}"
    record_fork lsquic "${UWZ_LSQUIC_REVISION:-}"
} >"$output/build.txt"

run_mode() (
    export UWZ_MODE=$1
    case "$UWZ_MODE" in
        plaintext-cluster)
            unset UWZ_TLS_CERT UWZ_TLS_KEY
            scheme=http
            ;;
        tls-cluster)
            if [ ! -r "${SSL_CERT_FILE:-}" ]; then
                printf '%s\n' 'SSL_CERT_FILE must name the trusted benchmark CA' >&2
                exit 1
            fi
            export CURL_CA_BUNDLE=$SSL_CERT_FILE
            scheme=https
            ;;
    esac
    exec sh "$script_dir/benchmark_h2_tls.sh" "$UWZ_MODE" "$server_binary" \
        "$output/$UWZ_MODE" "$scheme://$UWZ_TLS_BIND:$UWZ_TLS_PORT/"
)

result=0
for mode in plaintext-cluster tls-cluster; do
    printf 'running\n' >"$output/$mode.status"
    if run_mode "$mode" >"$output/$mode.log" 2>&1; then
        if grep -qx complete "$output/$mode/${mode}_run.status"; then
            printf 'complete\n' >"$output/$mode.status"
            continue
        fi
        code=1
    else
        code=$?
    fi
    printf 'failed exit=%s\n' "$code" >"$output/$mode.status"
    tail -n 15 "$output/$mode.log" >&2
    result=1
done
exit "$result"

#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_protocol_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15

sh "$script_dir/check_protocol_imports.sh"

for cohort in disabled proto; do
    enabled=false
    if [ "$cohort" = proto ]; then enabled=true; fi
    (
        cd "$repo_root/tests/package_consumer"
        zig build -Dproto="$enabled" --prefix "$output/$cohort"
    )
    nm -a "$output/$cohort/bin/package_consumer" > "$output/$cohort.symbols"
done

proto_symbols='[[:space:]]((uz\.)?proto\.|decode\.Decoder\.|encode\.Encoder\.|wire\.(field_key|read_value|write_value)$)'
grpc_symbols='[[:space:]]((uz\.)?grpc\.|frame\.Reader\.|server\.(Call|Service)\.)'
if grep -Eq "$proto_symbols|$grpc_symbols" "$output/disabled.symbols"; then
    printf '%s\n' 'disabled consumer contains optional protocol symbols' >&2
    exit 1
fi
if ! grep -Eq "$proto_symbols" "$output/proto.symbols"; then
    printf '%s\n' 'standalone consumer did not exercise the Protobuf codec' >&2
    exit 1
fi
if grep -Eq "$grpc_symbols|[[:space:]](uwz_app_create|SSL_CTX_new)$" "$output/proto.symbols"; then
    printf '%s\n' 'standalone consumer links gRPC or native server symbols' >&2
    exit 1
fi
"$output/proto/bin/package_consumer" roundtrip
printf '%s\n' 'disabled consumer links neither protocol and the standalone consumer links only Protobuf'

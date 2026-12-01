#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."

# The gRPC adapter imports the core. The core and ABI never import either module.
pattern='@import\s*\(\s*"(uz\.(proto|grpc)|([^"/\r\n]+/)*(proto|grpc)/[^"\r\n]+)"'
status=0
rg -n -U --glob '*.zig' --glob '!src/proto/**' --glob '!src/grpc/**' --glob '!src/tests/**' \
    --glob '!src/fuzz/**' --glob '!src/fuzz_support.zig' --glob '!src/trace/**' \
    "$pattern" src || status=$?
case "$status" in
    0) printf '%s\n' 'core sources import an optional protocol module' >&2; exit 1 ;;
    1) printf '%s\n' 'core sources have no Protobuf or gRPC imports' ;;
    *) exit "$status" ;;
esac

# The codec has no dependency on the gRPC adapter or server, even when enabled.
status=0
rg -n -U --pcre2 --glob '*.zig' '@import\s*\(\s*"(?!(?:std|(?:[a-z0-9_]+/)*[a-z0-9_]+\.zig)")' \
    src/proto || status=$?
case "$status" in
    0) printf '%s\n' 'Protobuf sources import outside the standalone module' >&2; exit 1 ;;
    1) printf '%s\n' 'Protobuf sources are standalone' ;;
    *) exit "$status" ;;
esac

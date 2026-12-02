#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."

# Zig permits line comments between tokens in an import.
import_trivia='(?:\s|//[^\r\n]*\r?\n)*'
# Skip comments, quoted literals, and Zig multiline string lines while scanning.
quoted_literals='"(?:\\.|[^"\\\r\n])*"|\x27(?:\\.|[^\x27\\\r\n])*\x27'
ignored_tokens='//[^\r\n]*|\\\\[^\r\n]*|'"$quoted_literals"
import_prefix="(?:$ignored_tokens)(*SKIP)(*F)|@import${import_trivia}\(${import_trivia}\""

# The gRPC adapter imports the core. The core and ABI never import either module.
pattern="$import_prefix"'(uz\.(proto|grpc)|([^"/\r\n]+/)*(proto|grpc)/[^"\r\n]+)"'
status=0
rg -n -U --pcre2 --glob '*.zig' --glob '!src/proto/**' --glob '!src/grpc/**' --glob '!src/tests/**' \
    --glob '!src/fuzz/**' --glob '!src/fuzz_support.zig' --glob '!src/trace/**' \
    "$pattern" src || status=$?
case "$status" in
    0) printf '%s\n' 'core sources import an optional protocol module' >&2; exit 1 ;;
    1) printf '%s\n' 'core sources have no Protobuf or gRPC imports' ;;
    *) exit "$status" ;;
esac

# The codec has no dependency on the gRPC adapter or server, even when enabled.
status=0
rg -n -U --pcre2 --glob '*.zig' "$import_prefix"'(?!(?:std|(?:[a-z0-9_]+/)*[a-z0-9_]+\.zig)")' \
    src/proto || status=$?
case "$status" in
    0) printf '%s\n' 'Protobuf sources import outside the standalone module' >&2; exit 1 ;;
    1) printf '%s\n' 'Protobuf sources are standalone' ;;
    *) exit "$status" ;;
esac

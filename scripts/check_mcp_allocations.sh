#!/usr/bin/env sh
# Inspect an optimized, unstripped object independent of network and application callbacks.
set -eu
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_mcp_storage.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15
nm -a "$1" >"$output/symbols"
nm -u "$1" >"$output/imports"
for entry in parse list result session; do
    grep -Eq "[[:space:]]T[[:space:]]+_?probe_mcp_$entry$" "$output/symbols"
done
if grep -Ev '[[:space:]]_?(memcpy|memmove|memset|memcmp|bcmp|__stack_chk_fail|__stack_chk_guard)$' "$output/imports"; then
    printf '%s\n' 'Unexpected external dependency in the MCP object.' >&2
    exit 1
elif [ "$?" -ne 1 ]; then
    exit 1
fi
# The std.json scanner uses a FixedBufferAllocator over caller-owned bytes.
if grep -E 'heap\.|[[:space:]]_?(malloc|calloc|realloc|free|mmap|munmap|aligned_alloc)$' "$output/symbols" >"$output/heap"; then
    if grep -Fv 'heap.FixedBufferAllocator.' "$output/heap"; then
        printf '%s\n' 'MCP data paths referenced heap storage.' >&2
        exit 1
    elif [ "$?" -ne 1 ]; then
        exit 1
    fi
elif [ "$?" -ne 1 ]; then
    exit 1
fi
printf '%s\n' 'MCP parsing, discovery, results and sessions have no heap dependencies.'

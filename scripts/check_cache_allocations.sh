#!/usr/bin/env sh
set -eu
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_cache_storage.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15
nm -a "$1" >"$output/symbols"
nm -u "$1" >"$output/imports"

for entry in record read write retire; do
    grep -Eq "[[:space:]]T[[:space:]]+_?probe_cache_$entry$" "$output/symbols"
done
if grep -Ev '[[:space:]]_?(memcpy|memmove|memset|memcmp|bcmp|__stack_chk_fail|__stack_chk_guard)$' "$output/imports"; then
    printf '%s\n' 'Unexpected external dependency in the memory cache object.' >&2
    exit 1
elif [ "$?" -ne 1 ]; then
    exit 1
fi
if grep -E 'mem\.Allocator\.|heap\.|[[:space:]]_?(malloc|calloc|realloc|free|mmap|munmap|aligned_alloc)$' "$output/symbols"; then
    printf '%s\n' 'Memory cache referenced an allocator.' >&2
    exit 1
elif [ "$?" -ne 1 ]; then
    exit 1
fi
printf '%s\n' 'Memory cache object has no allocator symbols.'

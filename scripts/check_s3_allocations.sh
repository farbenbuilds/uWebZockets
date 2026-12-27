#!/usr/bin/env sh
# The standalone object exercises pure S3 logic, separate from TLS setup.
set -eu
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_s3_storage.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15
nm -a "$1" >"$output/symbols"
nm -u "$1" >"$output/imports"

for entry in prepare response presign; do
    grep -Eq "[[:space:]]T[[:space:]]+_?probe_s3_$entry$" "$output/symbols"
done
for primitive in HMAC EVP_sha256 SHA256; do
    grep -Eq "[[:space:]]_?$primitive$" "$output/imports"
done
if grep -Ev '[[:space:]]_?(HMAC|EVP_sha256|SHA256|memcpy|memmove|memset|memcmp|bcmp|__stack_chk_fail|__stack_chk_guard)$' "$output/imports"; then
    printf '%s\n' 'Unexpected external dependency in the S3 codec object.' >&2
    exit 1
elif [ "$?" -ne 1 ]; then
    exit 1
fi
if grep -E 'mem\.Allocator\.|heap\.|[[:space:]]_?(malloc|calloc|realloc|free|mmap|munmap|aligned_alloc)$' "$output/symbols"; then
    printf '%s\n' 'S3 codecs referenced an allocator.' >&2
    exit 1
elif [ "$?" -ne 1 ]; then
    exit 1
fi
printf '%s\n' 'S3 codec object has no allocator symbols.'

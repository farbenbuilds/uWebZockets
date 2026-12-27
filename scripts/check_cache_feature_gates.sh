#!/usr/bin/env sh
set -eu
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$repo_root/zig-pkg}"
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_cache_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15
cd "$repo_root/tests/package_consumer"
set -- "$@" -Dmetrics=false -Dtrace=false

check_symbols()
{
    if grep -Eq "$1" "$symbols"; then
        actual=true
    elif [ "$?" -eq 1 ]; then
        actual=false
    else
        printf '%s\n' "Cannot inspect $cohort symbols for $1" >&2
        exit 1
    fi
    if [ "$actual" != "$2" ]; then
        printf '%s\n' "Unexpected $cohort symbol presence for $1 (expected $2)" >&2
        exit 1
    fi
}

probe()
(
    cohort=$1
    expected=$2
    shift 2
    zig build "$@" -Doptimize=debug --prefix "$output/$cohort"
    binary=$output/$cohort/bin/package_consumer
    symbols=$output/$cohort.symbols
    nm -a "$binary" >"$symbols"
    # The HTTP validator remains available regardless of the storage flag.
    check_symbols 'http\.cache\.etag$' true
    check_symbols '[[:space:]]_?cache\.' "$expected"
    check_symbols 'main\.memory_cache_surface$' "$expected"
    check_symbols '(jobs|sql|s3|jwt)\.|[[:space:]]_?sqlite3_' false
    check_symbols 'observability\.(metrics|trace)\.|trace\.(otlp|codec)\.' false
    export UWZ_PACKAGE_CONSUMER_CACHE=1
    case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
        ''|*'*'*) "$binary" ;;
        *) "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" \
            --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" "$binary" ;;
    esac
    printf '%s\n' "Consumer $cohort passed with memory cache symbols=$expected"
)

probe default false "$@"
probe disabled false "$@" -Dcache=false
probe unused false "$@" -Dcache=true -Dexercise-cache=false
probe enabled true "$@" -Dcache=true

if zig build check "$@" --color off -Dcache=true -Dcache-guide="$PWD/cache_invalid.zig" \
    >"$output/invalid.log" 2>&1; then
    printf '%s\n' 'Memory cache accepted a nested pointer' >&2
    exit 1
fi
if ! grep -Fq 'error: memory cache values must be pointer-free' "$output/invalid.log"; then
    cat "$output/invalid.log" >&2
    exit 1
fi
printf '%s\n' 'Memory cache rejected a nested pointer'

guide=$output/cache_guide.zig
awk '
    /^```zig$/ { block = 1; count++; next }
    /^```$/ { block = 0; next }
    block { print }
    END { if (block || count != 1) exit 1 }
' "$repo_root/docs/cache.md" >"$guide"
zig build check "$@" -Dcache=true -Dcache-guide="$guide"
printf '%s\n' 'Cache guide compiles against the package'

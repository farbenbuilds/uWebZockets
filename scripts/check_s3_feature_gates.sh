#!/usr/bin/env sh
set -eu
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$repo_root/zig-pkg}"
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_s3_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15

probe()
(
    cohort=$1
    enabled=$2
    exercise=$3
    expected=$4
    shift 4
    cd "$repo_root/tests/package_consumer"
    zig build "$@" -Doptimize=debug -Ds3="$enabled" -Dexercise-s3="$exercise" \
        -Dmetrics=false -Dtrace=false --prefix "$output/$cohort"
    binary=$output/$cohort/bin/package_consumer
    symbols=$output/$cohort.symbols
    nm -a "$binary" >"$symbols"
    # Confirm the symbol table is usable even in the two negative cases.
    grep -Eq 'router\.app\..*\.run$' "$symbols"
    if grep -Eq 'observability\.(metrics|trace)\.' "$symbols"; then
        printf '%s\n' "Disabled diagnostics linked into $cohort S3 consumer" >&2
        exit 1
    elif [ "$?" -ne 1 ]; then
        printf '%s\n' "Cannot inspect diagnostics in $cohort" >&2
        exit 1
    fi
    for unit in service signing canonical request xml; do
        if grep -Eq "s3\\.$unit\\." "$symbols"; then
            actual=true
        elif [ "$?" -eq 1 ]; then
            actual=false
        else
            printf '%s\n' "Cannot inspect S3 $unit in $cohort" >&2
            exit 1
        fi
        if [ "$expected" != "$actual" ]; then
            printf '%s\n' "Unexpected S3 $unit symbol presence in $cohort" >&2
            exit 1
        fi
    done
    export UWZ_PACKAGE_CONSUMER_S3=1
    case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
        ''|*'*'*) "$binary" ;;
        *) "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" "$binary" ;;
    esac
    printf '%s\n' "Consumer $cohort passed with S3 symbols=$actual"
)

probe disabled false true false "$@"
probe unused true false false "$@"
probe enabled true true true "$@"

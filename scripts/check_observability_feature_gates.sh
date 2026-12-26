#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_observability_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$repo_root/zig-pkg}"

# Zig gives the standalone uz.proto module's files top-level symbol names.
proto_symbols='[[:space:]]_?((uz\.)?proto|encode|decode|wire|scalar|schema)\.'

require_symbols()
(
    symbols=$output/$1.symbols
    if [ ! -s "$symbols" ]; then
        printf '%s\n' "$1: missing or empty symbol table" >&2
        exit 2
    fi
    if grep -Eq "$4" "$symbols"; then
        actual=true
    elif [ "$?" -eq 1 ]; then
        actual=false
    else
        printf '%s\n' "$1: failed to scan $2 symbols" >&2
        exit 2
    fi
    if [ "$actual" != "$3" ]; then
        printf '%s\n' "$1: expected $2 symbols=$3, found $actual" >&2
        exit 1
    fi
)

# A broken inspection must never count as evidence that a feature was removed.
reject_fixture()
{
    expected=$1
    shift
    if require_symbols "$@" 2>"$output/fixture.log"; then
        printf '%s\n' "accepted invalid symbol fixture $1" >&2
        exit 1
    elif [ "$?" -ne "$expected" ]; then
        cat "$output/fixture.log" >&2
        exit 1
    fi
}

: > "$output/empty.symbols"
printf '%s\n' '00000000 t observability.trace.start' > "$output/leak.symbols"
printf '%s\n' '00000000 t encode.Encoder.write' > "$output/codec.symbols"
reject_fixture 2 missing trace false 'observability\.trace\.'
reject_fixture 2 empty trace false 'observability\.trace\.'
reject_fixture 2 leak trace false '['
reject_fixture 1 leak trace false 'observability\.trace\.'
reject_fixture 1 leak metrics true 'observability\.metrics\.'
reject_fixture 1 codec protobuf false "$proto_symbols"

inspect()
(
    cohort=$1
    nm -a "$2" > "$output/$cohort.symbols"
    require_symbols "$cohort" server true 'router\.app\..*\.run$'
    require_symbols "$cohort" metrics "$3" 'observability\.metrics\.'
    require_symbols "$cohort" trace "$4" 'observability\.trace\.'
    require_symbols "$cohort" exporter "$5" 'trace\.otlp\.'
    require_symbols "$cohort" codec "$5" 'trace\.codec\.'
    require_symbols "$cohort" protobuf "$5" "$proto_symbols"
    if [ "$5" = true ]; then
        require_symbols "$cohort" hooks true 'trace\.otlp\.hooks$'
        require_symbols "$cohort" encoder true 'trace\.codec\.encode$'
    fi
    printf '%s\n' "$cohort: metrics=$3 trace=$4 OTLP=$5"
)

probe()
(
    cohort=$1
    metrics=$2
    trace=$3
    exercise=$4
    shift 4
    cd "$repo_root/tests/package_consumer"
    if [ "$cohort" != default ]; then
        set -- "$@" -Dmetrics="$metrics" -Dtrace="$trace"
    fi
    zig build "$@" -Doptimize=debug -Dexercise-observability="$exercise" \
        --prefix "$output/$cohort"
    binary=$output/$cohort/bin/package_consumer
    otlp=false
    if [ "$exercise" = otlp ]; then otlp=true; fi
    inspect "$cohort" "$binary" "$metrics" "$trace" "$otlp"
    export UWZ_PACKAGE_CONSUMER_OBSERVABILITY=1
    case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
        ''|*'*'*) "$binary" ;;
        *) "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" "$binary" ;;
    esac
)

probe default true false local "$@"
probe disabled false false local "$@"
probe metrics true false local "$@"
probe trace false true otlp "$@"
probe both true true otlp "$@"
probe unused true true unused "$@"
probe noop true true noop "$@"

# Path dependencies can see files excluded from the source package.
sh "$script_dir/check_package_paths.sh" -Dtrace=true -Dexercise-observability=otlp "$@"

# The Linux TLS benchmark exercises server paths independently of the fixture.
if [ "$(uname -s)" = Linux ]; then
    cd "$repo_root"
    zig build sse-benchmark-server "$@" -Doptimize=debug -Dmetrics=false -Dtrace=false \
        --prefix "$output/server"
    inspect server "$output/server/bin/sse_benchmark" false false false
fi

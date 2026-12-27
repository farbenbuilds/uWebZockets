#!/usr/bin/env sh
set -eu
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$repo_root/zig-pkg}"
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_mcp_gates.XXXXXXXX")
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
    # Require an unstripped consumer with its real application entry point.
    check_symbols 'router\.app\..*\.run$' true
    check_symbols 'mcp\.' "$expected"
    check_symbols 'main\.mcp_surface$' "$expected"
    check_symbols '(jobs|sql|s3|jwt)\.|[[:space:]]_?(cache\.|sessions\.|sqlite3_)' false
    check_symbols 'observability\.(metrics|trace)\.|trace\.(otlp|codec)\.' false
    export UWZ_PACKAGE_CONSUMER_MCP=1
    case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
        ''|*'*'*) "$binary" ;;
        *) "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" \
            --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" "$binary" ;;
    esac
    printf '%s\n' "Consumer $cohort passed with MCP symbols=$expected"
)

probe default false "$@"
probe disabled false "$@" -Dmcp=false
probe unused false "$@" -Dmcp=true -Dexercise-mcp=false
probe enabled true "$@" -Dmcp=true

guide=$output/mcp_guide.zig
awk '
    /^```zig$/ { block = 1; count++; next }
    /^```$/ { block = 0; next }
    block { print }
    END { if (block || count != 1) exit 1 }
' "$repo_root/docs/mcp.md" >"$guide"
zig build check install "$@" -Dmcp=true -Dmcp-guide="$guide" --prefix "$output/guide"
python3 -B "$script_dir/check_mcp.py" --guide "$output/guide/bin/package_consumer"

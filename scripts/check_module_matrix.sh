#!/usr/bin/env sh
# Native Linux release check. Forward build options such as -j4 to Zig.
set -eu
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}"
export LC_ALL=C
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_modules.XXXXXXXX")
trap 'rm -rf "$output"' EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

fail()
{
    printf '%s\n' "$1" >&2
    exit 1
}

run_binary()
{
    case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
        ''|*'*'*) "$@" ;;
        *) "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" \
            --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" "$@" ;;
    esac
}

consumer()
(
    cohort=$1
    shift
    cd tests/package_consumer
    zig build "$@" -Doptimize=debug --prefix "$output/$cohort"
    nm -a "$output/$cohort/bin/package_consumer" >"$output/$cohort.symbols"
    # Reject stripped executables before testing for absent symbols.
    grep -Eq 'router\.app\..*\.run$' "$output/$cohort.symbols" ||
        fail "Missing server symbols in $cohort consumer"
)

check_symbol()
{
    pattern="[[:space:]]_?$1"
    grep -Eq "$pattern" "$output/on.symbols" || fail "Missing enabled symbol $1"
    if grep -Eq "$pattern" "$output/$2.symbols"; then
        fail "Unexpected $2 consumer symbol $1"
    elif [ "$?" -ne 1 ]; then
        fail "Unable to inspect $2 consumer"
    fi
}

exports()
(
    cohort=$1
    nm -g "$output/$cohort/lib/libuWebZockets.a" >"$output/$cohort.archive"
    awk '$2 ~ /^[A-Z]$/ && $2 != "U" && $3 ~ /^_?uwz_/ {print $3}' \
        "$output/$cohort.archive" >"$output/$cohort.names"
    sort -u "$output/$cohort.names" >"$output/$cohort.exports"
    grep -Eq '^_?uwz_version$' "$output/$cohort.exports" ||
        fail "Missing C exports in $cohort library"
)

zig build lib module-examples "$@" -Dmetrics=false -Dtrace=false --prefix "$output/off"
[ ! -d "$output/off/bin" ] || fail "Disabled build installed module recipes"
consumer off "$@" -Dmetrics=false -Dtrace=false
exports off
if (ulimit -c 0; zig build module-examples "$@" -Dsqlite=true -Dsql=false) \
    >"$output/invalid.log" 2>&1; then
    fail "SQLite built without SQL"
fi
grep -Fq -- '-Dsqlite=true requires -Dsql=true' "$output/invalid.log" ||
    fail "Unexpected error for SQLite without SQL"

# gRPC must make both protocol modules available to native consumers.
set -- "$@" -Dsql=true -Dsqlite=true -Djobs=true -Ds3=true -Dcache=true \
    -Dsessions=true -Djwt=true -Dgrpc=true -Dmcp=true -Dmetrics=true -Dtrace=true
zig build lib module-examples test-unit cache-allocations s3-allocations mcp-allocations \
    "$@" --test-timeout 90s --prefix "$output/on" --summary all
consumer on "$@" -Dexercise-observability=otlp
exports on
diff -u "$output/off.exports" "$output/on.exports"
grep -Eo 'uwz_[[:alnum:]_]+\(' include/uWebZockets.h | sed 's/($//' | sort -u >"$output/header"
diff -u "$output/header" "$output/on.exports"
for symbol in 'sql\.' 'sqlite3_' 'jobs\.' 's3\.' 'cache\.' 'jwt\.' 'sessions\.' 'mcp\.' \
    'observability\.metrics\.' 'observability\.trace\.' 'trace\.otlp\.' 'trace\.codec\.' \
    'encode\.Encoder\.' 'decode\.Decoder\.' 'frame\.Reader\.'; do
    check_symbol "$symbol" off
done
consumer unused "$@" -Dexercise-observability=otlp -Dexercise-cache=false \
    -Dexercise-jobs=false -Dexercise-sql=false -Dexercise-auth=false -Dexercise-s3=false \
    -Dexercise-mcp=false
check_symbol 'mcp\.' unused
for probe in memory_cache jobs sql session session_postgres jwt s3 mcp; do
    check_symbol "main\\.${probe}_surface$" unused
done
printf '%s\n' 'Enabled and disabled module symbols and C exports verified'

bin=$output/on/bin
for name in auth_routes cache_fragments cache_idempotency cache_sessions \
    grpc_codec_bench grpc_httparena jobs_postgres jobs_postgres_transaction \
    jobs_scheduled jobs_sqlite mcp_server observability s3_minio s3_presigned_upload \
    sql_httparena sql_postgres sql_sqlite sql_transactions; do
    [ -x "$bin/$name" ] || fail "Missing recipe $name"
done
UWZ_PACKAGE_CONSUMER_MODULES=1 run_binary "$bin/package_consumer"
run_binary "$bin/grpc_codec_bench" 1000
for name in cache_fragments cache_sessions cache_idempotency jobs_sqlite jobs_scheduled; do
    run_binary "$bin/$name"
done
python3 -B scripts/check_module_recipes.py "$bin"
python3 -B scripts/check_mcp.py "$bin/mcp_server"
python3 -B scripts/check_observability.py "$bin/observability" --s3 --mcp
sh scripts/check_package_paths.sh "$@" -Dexercise-observability=otlp
printf '%s\n' 'Module matrix passed'

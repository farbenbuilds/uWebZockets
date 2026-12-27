#!/usr/bin/env sh
set -eu
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$repo_root/zig-pkg}"
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_jobs_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15
cd "$repo_root/tests/package_consumer"

# Reject an unrelated build failure in place of the dependency diagnostic.
if zig build check "$@" -Djobs=true -Dsql=false >"$output/without_sql.log" 2>&1; then
    printf '%s\n' 'Jobs unexpectedly built without SQL' >&2
    exit 1
fi
if ! grep -Eq '(panic|error): -Djobs=true requires -Dsql=true$' "$output/without_sql.log"; then
    cat "$output/without_sql.log" >&2
    exit 1
fi
printf '%s\n' 'Consumer rejected jobs without SQL'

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
    sql=$2
    jobs=$3
    sqlite=$4
    shift 4
    zig build "$@" -Doptimize=debug -Dmetrics=false -Dtrace=false --prefix "$output/$cohort"
    binary=$output/$cohort/bin/package_consumer
    symbols=$output/$cohort.symbols
    nm -a "$binary" >"$symbols"
    # A stripped executable must never pass a negative check.
    check_symbols 'router\.app\..*\.run$' true
    check_symbols 'observability\.(metrics|trace)\.|trace\.(otlp|codec)\.' false
    # Debug builds retain no-op hooks, but they must not retain diagnostics data.
    check_symbols ' [BbDdRrSs] .*(jobs\.observation|observability\.operations)\.' false
    check_symbols 'sql\.db\.Db\.init$' "$sql"
    check_symbols 'jobs\.|main\.jobs_surface' "$jobs"
    check_symbols 'jobs\.service\.Jobs\.init$' "$jobs"
    check_symbols 'jobs\.postgres\.Store\.validate$' "$jobs"
    check_symbols 'jobs\.sqlite\.' "$sqlite"
    check_symbols 'jobs\.sqlite\.Store\.prepare$' "$sqlite"
    check_symbols '[[:space:]]_?sqlite3_[[:alnum:]_]+' "$sqlite"
    export UWZ_PACKAGE_CONSUMER_JOBS=1
    case ${UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER:-} in
        ''|*'*'*) "$binary" ;;
        *) "$UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER" \
            --library-path "$UWEBZOCKETS_RUNTIME_LIBRARY_PATH" "$binary" ;;
    esac
    printf '%s\n' "Consumer $cohort passed with SQL=$sql jobs=$jobs SQLite=$sqlite"
)

probe disabled false false false "$@"
probe sql_only true false false "$@" -Dsql=true
probe sql_unused_jobs true false false "$@" -Dsql=true -Djobs=true -Dexercise-jobs=false
probe unused false false false "$@" -Dsql=true -Djobs=true -Dsqlite=true \
    -Dexercise-sql=false -Dexercise-jobs=false
probe postgres true true false "$@" -Dsql=true -Djobs=true -Dexercise-sql=false
probe sqlite true true true "$@" -Dsql=true -Djobs=true -Dsqlite=true -Dexercise-sql=false

# Compile the guide's Zig blocks with the borrowed inputs described in the text.
guide=$output/jobs_guide.zig
cat >"$guide" <<'ZIG'
const std = @import("std");
const uz = @import("uWebZockets");
const App = uz.ConfiguredAppWithTimeout(1, 1024, 4096, 0);

pub fn main() void {
    std.mem.doNotOptimizeAway(&check);
}

fn check(
    app: *App,
    database: *uz.sql.Sql,
    handlers: [1]uz.jobs.Handler,
    transaction: uz.sql.Tx,
    context: *anyopaque,
    on_insert: uz.jobs.EnqueueCallback,
) !void {
    var operation: uz.jobs.EnqueueOperation = .{};
    var tx = transaction;
ZIG
awk '
    /^```zig$/ { block = 1; count++; next }
    /^```$/ { block = 0; next }
    block { print }
    END { if (block || count != 3) exit 1 }
' "$repo_root/docs/jobs.md" >>"$guide"
printf '%s\n' 'try refresh.validate();' '}' >>"$guide"
zig build check "$@" -Dsql=true -Djobs=true -Djobs-guide="$guide"
printf '%s\n' 'Jobs guide snippets compile against the package'

#!/usr/bin/env sh
set -eu

# A path dependency includes the whole repository, so it cannot catch a file
# omitted from build.zig.zon `.paths`. Fetch the tracked tree as a tarball,
# which applies the manifest filter, and compile the downstream fixture from
# that package instead.
script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
cd "$repo_root"

fail()
{
    printf '%s\n' "$1" >&2
    exit 1
}

# The package stays a minimal Zig and C source set: test sources and the
# retired src/test.zig aggregator must never reach a downstream consumer.
forbidden_paths='^(tests(/|$)|src/tests(/|$)|src/test\.zig$|vendor/h1spec(/|$))'

paths_block=$(awk '
    { sub(/\/\/.*/, "") }
    !inside && /\.paths = \./ { inside = 1 }
    inside { print; if (/\}/) exit }
' build.zig.zon)
[ -n "$paths_block" ] || fail "build.zig.zon has no .paths block"
if printf '%s\n' "$paths_block" |
    tr ',' '\n' |
    sed -n 's/[^"]*"\([^"]*\)".*/\1/p' |
    sed 's|^\./||; s|/*$||' |
    grep -Eq "$forbidden_paths|^(vendor|\.)?$"; then
    fail "build.zig.zon .paths must not ship test sources or include vendor or the repository root"
fi

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/uwebzockets-package.XXXXXX")
trap 'rm -rf "$tmp_dir"' 0 1 2 15

archive=$tmp_dir/uwebzockets.tar.gz
# Let Zig evaluate escaped paths against a synthetic file inside the empty
# gitlink. Never recurse into the checked-out compliance suite.
mkdir -p "$tmp_dir/vendor/h1spec"
touch "$tmp_dir/vendor/h1spec/probe.ts"
git ls-files -z | tar --null --no-recursion -C "$repo_root" -czf "$archive" -T - \
    -C "$tmp_dir" vendor/h1spec/probe.ts
[ -s "$archive" ] || fail "unable to archive the tracked tree"

package_hash=$(zig fetch "$archive" | tail -n 1)
[ -n "$package_hash" ] || fail "zig fetch did not return a package hash"

# `zig fetch` applies the manifest filter before it caches the tarball, so the
# cached membership is exactly what a downstream consumer receives.
global_cache_dir=$(zig env | sed -n 's/^[[:space:]]*\.global_cache_dir = "\(.*\)",$/\1/p')
[ -n "$global_cache_dir" ] ||
    global_cache_dir=${ZIG_GLOBAL_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/zig}
fetched=$global_cache_dir/p/$package_hash.tar.gz
[ -f "$fetched" ] || fail "fetched package archive is missing: $fetched"

members=$(tar -tzf "$fetched" | sed 's|^[^/]*/||')
[ -n "$members" ] || fail "fetched package archive is empty"
printf '%s\n' "$members" | grep -Eq '^src/root\.zig$' ||
    fail "fetched package has no src/root.zig"
printf '%s\n' "$members" | grep -Fxq 'vendor/sqlite/sqlite3.c' ||
    fail "fetched package has no vendor/sqlite/sqlite3.c"
if printf '%s\n' "$members" | grep -Eq "$forbidden_paths"; then
    printf '%s\n' "$members" | grep -E "$forbidden_paths" >&2
    fail "fetched package ships test sources"
fi
for schema in src/jobs/postgres.sql src/jobs/sqlite.sql; do
    printf '%s\n' "$members" | grep -Fxq "$schema" ||
        fail "fetched package has no $schema"
done

consumer_dir=$tmp_dir/consumer
mkdir -p "$consumer_dir"
cp tests/package_consumer/build.zig tests/package_consumer/main.zig \
    tests/package_consumer/proto_only.zig "$consumer_dir/"
cat > "$consumer_dir/build.zig.zon" <<EOF
.{
    .name = .package_paths_probe,
    .version = "0.0.0",
    .fingerprint = 0xf93e5743ca333ffa,
    .minimum_zig_version = "0.17.1",
    .dependencies = .{
        .uwebzockets = .{
            .url = "file://$archive",
            .hash = "$package_hash",
        },
    },
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "main.zig",
        "proto_only.zig",
    },
}
EOF

(
    cd "$consumer_dir"
    zig build check -Doptimize=safe "$@"
)

printf '%s\n' "package .paths covers a clean downstream build"

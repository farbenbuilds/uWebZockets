#!/usr/bin/env sh
set -eu

# Match the nonrecursive archive of a gitlink in a scratch repository.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git init -q "$tmp"
mkdir -p "$tmp/scripts" "$tmp/vendor/h1spec" "$tmp/src" "$tmp/vendor/sqlite"
cp scripts/check_package_paths.sh "$tmp/scripts/"
touch "$tmp/src/root.zig" "$tmp/vendor/sqlite/sqlite3.c"
git -C "$tmp" add src vendor
git -C "$tmp" update-index --add --cacheinfo "160000,$(git rev-parse HEAD:vendor/h1spec),vendor/h1spec"

status=0
for path in vendor vendor/h1spec vendor/h1spec/probe.ts '' . commented_brace; do
    if [ "$path" = commented_brace ]; then
        sed '/"vendor\/sqlite",/a\
        // }\
        "vendor/h1spec",' build.zig.zon > "$tmp/build.zig.zon"
    else
        sed "s@\"vendor/sqlite\",@\"vendor/sqlite\", \"$path\",@" build.zig.zon > "$tmp/build.zig.zon"
    fi
    git -C "$tmp" add build.zig.zon
    if sh "$tmp/scripts/check_package_paths.sh" > "$tmp/log" 2>&1 ||
        ! grep -q 'build.zig.zon .paths must not ship' "$tmp/log"; then
        echo "missing manifest rejection for '$path'" >&2
        cat "$tmp/log" >&2
        status=1
    fi
done
# An escaped path exercises Zig's filter independently of the text check.
sed 's@"vendor/sqlite",@"vendor/sqlite", "vendor/h1\\x73pec",@' build.zig.zon > "$tmp/build.zig.zon"
git -C "$tmp" add build.zig.zon
if sh "$tmp/scripts/check_package_paths.sh" > "$tmp/log" 2>&1 ||
    ! grep -Fxq 'vendor/h1spec/probe.ts' "$tmp/log"; then
    echo "missing archive rejection for escaped h1spec" >&2
    cat "$tmp/log" >&2
    status=1
fi
cp build.zig.zon "$tmp/build.zig.zon"
git -C "$tmp" add build.zig.zon
mkdir -p "$tmp/src/jobs"
for backend in postgres sqlite; do
    schema="src/jobs/$backend.sql"
    if sh "$tmp/scripts/check_package_paths.sh" > "$tmp/log" 2>&1 ||
        ! grep -Fxq "fetched package has no $schema" "$tmp/log"; then
        echo "missing archive rejection for absent $schema" >&2
        cat "$tmp/log" >&2
        status=1
    fi
    touch "$tmp/$schema"
    git -C "$tmp" add "$schema"
done
exit "$status"

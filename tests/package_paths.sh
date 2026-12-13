#!/usr/bin/env sh
set -eu

# A tracked stand-in makes accidental recursive inclusion observable even
# when the real gitlink is uninitialized.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git init -q "$tmp"
mkdir -p "$tmp/scripts" "$tmp/vendor/h1spec" "$tmp/src" "$tmp/vendor/sqlite"
cp scripts/check_package_paths.sh "$tmp/scripts/"
touch "$tmp/vendor/h1spec/probe.ts" "$tmp/src/root.zig" "$tmp/vendor/sqlite/sqlite3.c"
git -C "$tmp" add src vendor

status=0
for path in vendor vendor/h1spec vendor/h1spec/probe.ts '' .; do
    sed "s@\"vendor/sqlite\",@\"vendor/sqlite\", \"$path\",@" build.zig.zon > "$tmp/build.zig.zon"
    git -C "$tmp" add build.zig.zon
    if sh "$tmp/scripts/check_package_paths.sh" > "$tmp/log" 2>&1 ||
        ! grep -q 'build.zig.zon .paths must not ship' "$tmp/log"; then
        echo "missing manifest rejection for '$path'" >&2
        cat "$tmp/log" >&2
        status=1
    fi
done
exit "$status"

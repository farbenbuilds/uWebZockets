#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
# Transitive package lists include Tachyon's parser. Only the
# root package and module imports must be independent of the staged parser.
if grep -nE '\.zslay[[:space:]]*=|"zslay"' build.zig.zon build.zig \
    $(find builds src tests fuzz -name zig-pkg -prune -o -name .zig-cache -prune -o -name '*.zig' -print); then
    exit 1
fi
grep -q 'dependency("tachyon"' builds/targets/native.zig

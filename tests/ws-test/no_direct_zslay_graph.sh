#!/bin/sh
set -eu
if grep -nE '\.zslay =|@import\("zslay"\)|dependency\("zslay"' build.zig.zon $(find builds src tests fuzz -name '*.zig'); then
    exit 1
fi
grep -q 'dependency("tachyon"' builds/targets/native.zig

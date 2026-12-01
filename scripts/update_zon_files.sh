#!/usr/bin/env sh

set -eu

if command -v zon2nix >/dev/null 2>&1; then
    zon2nix --17 \
        --nix=build.zig.zon.nix \
        --json=build.zig.zon.json \
        --txt=build.zig.zon.txt \
        build.zig.zon
elif command -v nix >/dev/null 2>&1; then
    nix develop -c zon2nix --17 \
        --nix=build.zig.zon.nix \
        --json=build.zig.zon.json \
        --txt=build.zig.zon.txt \
        build.zig.zon
else
    echo "zon2nix and nix not found, skipping generation"
    exit 0
fi

grep -Fq 'zig_0_17' build.zig.zon.nix
grep -Fq 'tar -xzf "$ZIG_GLOBAL_CACHE_DIR/p/$1.tar.gz"' build.zig.zon.nix

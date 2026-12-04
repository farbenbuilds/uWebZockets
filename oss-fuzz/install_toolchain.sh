#!/bin/bash
set -euo pipefail

apt-get update
apt-get install -y --no-install-recommends \
    binutils ca-certificates curl git xz-utils zip
rm -rf /var/lib/apt/lists/*

zig_version=0.17.1
zig_archive=/tmp/zig.tar.xz
curl -fsSL -o "$zig_archive" \
    "https://ziglang.org/download/${zig_version}/zig-x86_64-linux-${zig_version}.tar.xz"
printf '%s  %s\n' \
    "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a" \
    "$zig_archive" | sha256sum -c -
tar -xJf "$zig_archive" -C /opt
rm "$zig_archive"
ln -s "/opt/zig-x86_64-linux-${zig_version}/zig" /usr/local/bin/zig

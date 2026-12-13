#!/usr/bin/env bash
# Run --local DIR against retained bare mirrors, then supply archive_sha256
# to the manual Dependency Mirrors run. Only object IDs leave either host.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ $# == 2 && $1 == --local ]]; then
    archives=$2
elif [[ $# == 1 && $1 =~ ^[a-f0-9]{64}$ ]]; then
    archives=$tmp
else
    echo "usage: $0 --local DIR | EXPECTED_SHA256" >&2
    exit 1
fi

record() {
    local name=$1 url=$2 rev=$3 branch=$4 repo="$archives/$1.git"
    [[ $rev =~ ^[0-9a-f]{40}$ ]] || { echo "invalid pin for $name" >&2; exit 1; }
    if [[ $archives == "$tmp" ]]; then
        git init -q --bare "$repo"
        local ref=$rev
        if [[ -n $branch ]]; then ref="refs/heads/$branch:refs/heads/$branch"; fi
        git -C "$repo" fetch -q --no-tags "$url" "$ref"
    fi
    git -C "$repo" fsck --full --no-dangling "$rev"
    if [[ -n $branch ]]; then
        git -C "$repo" merge-base --is-ancestor "$rev" "refs/heads/$branch"
    fi
    git -C "$repo" cat-file -e "$rev^{commit}"
    local tree
    tree=$(git -C "$repo" rev-parse "$rev^{tree}")
    printf '%s %s %s\n' "$name" "$rev" "$tree" | tee -a "$tmp/records"
}

declare -A pins
for spec in tachyon:main libxev:uwz/zig-0.17 lsquic:uwz/main ls-hpack: ls-qpack:; do
    name=${spec%:*}
    url=$(jq -er --arg name "${name/-/}" '.[] | select(.name == $name) | .url' build.zig.zon.json)
    pins[$name]=${url##*#}
    repo=${url#git+}
    record "$name" "${repo%#*}" "${pins[$name]}" "${spec#*:}"
done
git ls-files --stage vendor/h1spec > "$tmp/link"
read -r mode rev stage path < "$tmp/link"
[[ $mode == 160000 && $stage == 0 && $path == vendor/h1spec && $(wc -l < "$tmp/link") == 1 ]]
record h1spec https://github.com/farbenbuilds/h1spec "$rev" uwz/main

git -C "$archives/lsquic.git" ls-tree -r "${pins[lsquic]}" | awk '$1 == "160000"' > "$tmp/links"
printf '160000 commit %s\tsrc/liblsquic/ls-qpack\n160000 commit %s\tsrc/lshpack\n' \
    "${pins[ls-qpack]}" "${pins[ls-hpack]}" | diff -u - "$tmp/links"

digest=$(sha256sum "$tmp/records" | cut -d' ' -f1)
echo "archive_sha256=$digest"
[[ $1 == --local ]] && exit 0
[[ $digest == "$1" ]] || { echo "archive digest mismatch" >&2; exit 1; }

# Regenerate independently, including Tachyon's transitive zslay dependency.
export ZIG_GLOBAL_CACHE_DIR="$tmp/cache"
[[ $(zig version) == 0.17.1 ]]
zon2nix --17 --jobs=2 --json="$tmp/json" --txt="$tmp/txt" --nix="$tmp/nix" build.zig.zon
for view in json txt nix; do
    diff -u "build.zig.zon.$view" "$tmp/$view"
done
jq -r 'to_entries[] | [.key, .value.url, .value.hash] | @tsv' build.zig.zon.json > "$tmp/packages"
while read -r key url sri; do
    echo "$url $key $sri"
    actual=$(zig fetch "$url")
    [[ $actual == "$key" ]] || { echo "unexpected Zig key $actual" >&2; exit 1; }
done < "$tmp/packages"

# Build only the fixed-output sources and Zig package set.
nix build --no-link --print-out-paths --impure --expr '
  let
    inputs = (builtins.getFlake (toString ./.)).inputs;
    system = builtins.currentSystem;
    pkgs = builtins.getAttr system inputs.nixpkgs.legacyPackages;
  in pkgs.callPackage ./build.zig.zon.nix {
    zig_0_17 = (builtins.getAttr system inputs.zig-overlay.packages)."0.17.1";
  }'

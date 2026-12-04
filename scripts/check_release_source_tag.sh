#!/usr/bin/env sh
set -eu

fail()
{
    printf '%s\n' "$1" >&2
    exit 1
}

[ "$#" -eq 1 ] || fail "usage: $0 git+https://<host>/<owner>/<repo>#<tag>"
tag_url=$1

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."
checkout_commit=$(git rev-parse --verify 'HEAD^{commit}')

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/uwebzockets-source-tag.XXXXXX")
trap 'rm -rf "$tmp_dir"' 0 1 2 15

git archive --format=tar.gz --output="$tmp_dir/checkout.tar.gz" "$checkout_commit"
checkout_hash=$(
    cd "$tmp_dir"
    zig fetch checkout.tar.gz
)
[ -n "$checkout_hash" ] || fail "Zig did not return a package hash for checkout $checkout_commit"

probe=$tmp_dir/consumer
mkdir "$probe"
# Give --save its own build root so it cannot edit the checked-out manifest.
: > "$probe/build.zig"
(
    cd "$probe"
    zig fetch --save=source_tag "$tag_url"
)

manifest=$probe/build.zig.zon
resolved_url=$(sed -n 's/^[[:space:]]*\.url = "\([^"]*\)",$/\1/p' "$manifest")
case "$resolved_url" in
    (*"#$checkout_commit") ;;
    (*) fail "Zig did not resolve $tag_url to checkout commit $checkout_commit (saved $resolved_url)" ;;
esac

tag_hash=$(sed -n 's/^[[:space:]]*\.hash = "\([^"]*\)",$/\1/p' "$manifest")
[ "$tag_hash" = "$checkout_hash" ] ||
    fail "Zig package hash differs for $tag_url ($tag_hash) and checkout $checkout_commit ($checkout_hash)"

printf '%s\n' "Source tag resolves to $checkout_commit and package $checkout_hash"

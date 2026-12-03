#!/usr/bin/env bash
#
# package.sh VERSION OUTDIR: build the release package:
#   OUTDIR/mirror-all-VERSION.tar.gz   mirror-all, README.md, LICENSE
#                                      (with VERSION injected into the script)
#   OUTDIR/SHA256SUMS.txt              checksum of the archive
# Used by the release workflow and by the tests of `mirror-all update`.

set -Eeuo pipefail

version=${1:?Usage: package.sh VERSION OUTDIR}
outdir=${2:?Usage: package.sh VERSION OUTDIR}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] \
    || { echo "Invalid version: '$version' (expected X.Y.Z or X.Y.Z-suffix)" >&2; exit 1; }

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
name="mirror-all-$version"
mkdir -p "$outdir"
outdir=$(cd "$outdir" && pwd -P)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

mkdir -p "$stage/$name"
script=mirror-all
grep -q '^readonly VERSION="dev"' "$root/$script" \
    || { echo "$script: line 'readonly VERSION=\"dev\"' not found" >&2; exit 1; }
sed "s/^readonly VERSION=\"dev\"/readonly VERSION=\"$version\"/" "$root/$script" > "$stage/$name/$script"
chmod 755 "$stage/$name/$script"
cp "$root/README.md" "$root/LICENSE" "$stage/$name/"

tar -C "$stage" -czf "$outdir/$name.tar.gz" "$name"
(
    cd "$outdir"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$name.tar.gz" > SHA256SUMS.txt
    else
        shasum -a 256 "$name.tar.gz" > SHA256SUMS.txt
    fi
)
echo "$outdir/$name.tar.gz"

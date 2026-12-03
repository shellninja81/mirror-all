#!/usr/bin/env bash
#
# package.sh VERSION OUTDIR — crea il pacchetto di release:
#   OUTDIR/mirror-all-VERSION.tar.gz   mirror-all, README.md, LICENSE
#                                      (con VERSION inserita nello script)
#   OUTDIR/SHA256SUMS.txt              checksum dell'archivio
# Usato dal workflow di release e dai test di `mirror-all update`.

set -Eeuo pipefail

version=${1:?Uso: package.sh VERSION OUTDIR}
outdir=${2:?Uso: package.sh VERSION OUTDIR}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] \
    || { echo "Versione non valida: '$version' (atteso X.Y.Z o X.Y.Z-suffisso)" >&2; exit 1; }

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
name="mirror-all-$version"
mkdir -p "$outdir"
outdir=$(cd "$outdir" && pwd -P)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

mkdir -p "$stage/$name"
script=mirror-all
grep -q '^readonly VERSION="dev"' "$root/$script" \
    || { echo "$script: riga 'readonly VERSION=\"dev\"' non trovata" >&2; exit 1; }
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

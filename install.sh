#!/usr/bin/env bash
#
# install.sh: install a released mirror-all into ~/.local/bin (or
# $XDG_BIN_HOME, or --bin-dir) and create the 'mall' alias next to it.
#
#   curl -fsSL https://github.com/shellninja81/mirror-all/releases/latest/download/install.sh | bash
#   curl -fsSL .../install.sh | bash -s -- --version 1.0.0 --bin-dir /usr/local/bin
#
# The archive is checked against the SHA256SUMS.txt of the same release.
# Needs bash, curl, tar and sha256sum (or shasum on macOS).

set -Eeuo pipefail

REPO="shellninja81/mirror-all"
BASE_URL="${MIRROR_ALL_BASE_URL:-https://github.com/$REPO/releases}"   # overridable for tests (file://)
VERSION="${MIRROR_ALL_VERSION:-}"
BIN_DIR="${MIRROR_ALL_BIN_DIR:-${XDG_BIN_HOME:-$HOME/.local/bin}}"
DRY_RUN=false

usage() {
    cat <<EOF
Usage: install.sh [options]

Install mirror-all and the 'mall' alias.

Options:
  --version X.Y.Z   Release to install (default: the latest release)
  --bin-dir DIR     Install folder (default: \$XDG_BIN_HOME or ~/.local/bin)
  -n, --dry-run     Show what would be installed, change nothing
  -h, --help        Show this help

Environment: MIRROR_ALL_VERSION, MIRROR_ALL_BIN_DIR, MIRROR_ALL_BASE_URL.
EOF
}

say()  { printf '%s\n' "$*"; }
die()  { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

while (( $# > 0 )); do
    case $1 in
        --version)   VERSION=${2:?"--version requires an argument"}; shift ;;
        --bin-dir)   BIN_DIR=${2:?"--bin-dir requires an argument"}; shift ;;
        -n|--dry-run) DRY_RUN=true ;;
        -h|--help)   usage; exit 0 ;;
        *)           usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

for bin in curl tar; do
    command -v "$bin" >/dev/null 2>&1 || die "'$bin' not found in PATH."
done
if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
else
    die "neither sha256sum nor shasum found in PATH."
fi

# Latest release: GitHub redirects .../releases/latest to .../releases/tag/vX.Y.Z
VERSION=${VERSION#v}
if [[ -z $VERSION ]]; then
    url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$BASE_URL/latest") \
        || die "cannot resolve the latest release from $BASE_URL/latest (use --version X.Y.Z)."
    VERSION=${url##*/tag/v}
    [[ $VERSION != "$url" ]] || die "cannot resolve the latest release from $url (use --version X.Y.Z)."
fi
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || die "invalid version: '$VERSION'."

archive="mirror-all-$VERSION.tar.gz"
download="$BASE_URL/download/v$VERSION"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

say "mirror-all $VERSION → $BIN_DIR"
curl -fsSL -o "$tmp/$archive" "$download/$archive" || die "download failed: $download/$archive"
curl -fsSL -o "$tmp/SHA256SUMS.txt" "$download/SHA256SUMS.txt" || die "download failed: $download/SHA256SUMS.txt"

expected=$(awk -v f="$archive" '$2 == f || $2 == "*"f {print $1}' "$tmp/SHA256SUMS.txt")
actual=$(sha256 "$tmp/$archive")
[[ -n $expected && $expected == "$actual" ]] \
    || die "invalid checksum for $archive: expected '${expected:-?}', got '$actual'."
say "SHA256 checksum verified."

tar -xzf "$tmp/$archive" -C "$tmp"
[[ -f "$tmp/mirror-all-$VERSION/mirror-all" ]] || die "the archive does not contain mirror-all."

if $DRY_RUN; then
    say "Dry-run: would install $BIN_DIR/mirror-all and the alias $BIN_DIR/mall -> mirror-all."
    exit 0
fi

mkdir -p "$BIN_DIR"
# Atomic replacement: copy next to the target, then rename.
cp "$tmp/mirror-all-$VERSION/mirror-all" "$BIN_DIR/.mirror-all.new"
chmod 755 "$BIN_DIR/.mirror-all.new"
mv -f "$BIN_DIR/.mirror-all.new" "$BIN_DIR/mirror-all"
ln -sfn mirror-all "$BIN_DIR/mall"

say "Installed: $("$BIN_DIR/mirror-all" --version) ($BIN_DIR/mirror-all, alias: mall)"
case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) say "Note: $BIN_DIR is not in your PATH. Add it, e.g.: export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac

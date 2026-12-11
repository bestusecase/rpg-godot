#!/usr/bin/env bash
# Build the versioned, reproducible Linux launcher package.
#
# Usage:
#   scripts/release/package-linux-launcher.sh \
#     --binary <player-launcher built with -tags fyne> \
#     --version <x.y.z> --out <dir>
#
# Writes <dir>/RpgGodotLauncher-linux-x86_64-<version>.tar.gz containing the
# launcher, install.sh, the desktop entry template, the icon, INSTALL.txt and
# SHA256SUMS. The same inputs give the same bytes: files are added in sorted
# order with fixed owner, modes and timestamp (SOURCE_DATE_EPOCH, default
# 1980-01-01) and gzip omits its own timestamp.
#
# The package is refused (and removed) unless the executable is the Fyne window
# build and reports <version>; see check-linux-package.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SOURCE="$ROOT/player-launcher/packaging/linux"

fail() {
  printf 'package-linux-launcher: %s\n' "$*" >&2
  exit 1
}

binary=""
version=""
out=""
while (($# > 0)); do
  case "$1" in
    --binary | --version | --out)
      (($# >= 2)) || fail "$1 needs a value"
      case "$1" in
        --binary) binary="$2" ;;
        --version) version="$2" ;;
        --out) out="$2" ;;
      esac
      shift 2
      ;;
    -h | --help)
      sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) fail "unknown argument: $1" ;;
  esac
done
[[ -n "$binary" && -n "$version" && -n "$out" ]] \
  || fail "usage: $0 --binary <file> --version <x.y.z> --out <dir>"
[[ -f "$binary" && -x "$binary" ]] || fail "launcher executable not found: $binary"
[[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ ]] || fail "unsafe version: $version"

epoch="${SOURCE_DATE_EPOCH:-315532800}"
name="RpgGodotLauncher-linux-x86_64-$version"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
tarball="$out/$name.tar.gz"

stage="$(mktemp -d)"
trap 'rm -rf -- "$stage"' EXIT
dir="$stage/$name"
mkdir "$dir"

install -m 0755 "$binary" "$dir/player-launcher"
install -m 0755 "$SOURCE/install.sh" "$dir/install.sh"
install -m 0644 "$SOURCE/fun.ravine.rpg.desktop.in" "$dir/fun.ravine.rpg.desktop.in"
install -m 0644 "$SOURCE/fun.ravine.rpg.svg" "$dir/fun.ravine.rpg.svg"
sed "s/@VERSION@/$version/g" "$SOURCE/INSTALL.txt.in" > "$dir/INSTALL.txt"
chmod 0644 "$dir/INSTALL.txt"
(
  cd "$dir"
  sha256sum player-launcher install.sh fun.ravine.rpg.desktop.in fun.ravine.rpg.svg INSTALL.txt > SHA256SUMS
)
chmod 0644 "$dir/SHA256SUMS"
chmod 0755 "$dir"

"$ROOT/scripts/release/check-linux-package.sh" "$dir" --version "$version" >&2

rm -f -- "$tarball"
tar --sort=name --owner=0 --group=0 --numeric-owner --format=gnu \
  --mtime="@$epoch" -cf - -C "$stage" "$name" | gzip -n -9 > "$tarball"

"$ROOT/scripts/release/check-linux-package.sh" "$tarball" --version "$version" >&2
echo "$tarball"

#!/usr/bin/env bash
# Check a Linux launcher package: a .tar.gz or an extracted directory.
#
# Usage:
#   scripts/release/check-linux-package.sh <package.tar.gz|dir> [--version <x.y.z>]
#
# It requires the layout produced by package-linux-launcher.sh, every file in
# SHA256SUMS to match, and an executable that is the Fyne window build (not the
# headless CLI stub) and reports the expected version. The version defaults to
# the one in the package directory name.
set -euo pipefail

usage() {
  sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

fail() {
  printf 'check-linux-package: %s\n' "$*" >&2
  exit 1
}

target=""
version=""
while (($# > 0)); do
  case "$1" in
    --version)
      (($# >= 2)) || fail "--version needs a value"
      version="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) fail "unknown argument: $1" ;;
    *)
      [[ -z "$target" ]] || fail "only one package may be checked"
      target="$1"
      shift
      ;;
  esac
done
[[ -n "$target" ]] || { usage >&2; exit 2; }

work=""
cleanup() { [[ -z "$work" ]] || rm -rf -- "$work"; }
trap cleanup EXIT

if [[ -d "$target" ]]; then
  dir="$(cd "$target" && pwd)"
else
  [[ -f "$target" ]] || fail "not found: $target"
  work="$(mktemp -d)"
  tar -xzf "$target" -C "$work" --no-same-owner || fail "cannot extract $target"
  entries=("$work"/*)
  ((${#entries[@]} == 1)) && [[ -d "${entries[0]}" ]] \
    || fail "$target must contain exactly one top-level directory"
  dir="${entries[0]}"
fi

name="$(basename "$dir")"
[[ "$name" == RpgGodotLauncher-linux-x86_64-* ]] \
  || fail "unexpected package directory name: $name"
dir_version="${name#RpgGodotLauncher-linux-x86_64-}"
version="${version:-$dir_version}"
[[ "$dir_version" == "$version" ]] \
  || fail "package is for version $dir_version, expected $version"

required=(player-launcher install.sh fun.ravine.rpg.desktop.in fun.ravine.rpg.svg INSTALL.txt SHA256SUMS)
for file in "${required[@]}"; do
  [[ -f "$dir/$file" ]] || fail "package is missing $file"
done
[[ -x "$dir/player-launcher" ]] || fail "player-launcher is not executable"
[[ -x "$dir/install.sh" ]] || fail "install.sh is not executable"

(cd "$dir" && sha256sum --quiet -c SHA256SUMS) \
  || fail "SHA256SUMS does not match the package contents"
for file in "${required[@]}"; do
  [[ "$file" == SHA256SUMS ]] && continue
  grep -q -- "  $file\$" "$dir/SHA256SUMS" || fail "SHA256SUMS does not list $file"
done

# The CLI stub rejects `gui`; the window build parses -h and exits 0 without
# opening a display.
if ! gui_output="$("$dir/player-launcher" gui -h 2>&1)"; then
  if [[ "$gui_output" == *"no launcher window"* ]]; then
    fail "player-launcher is the CLI stub, not the window build (built without -tags fyne): no launcher window"
  fi
  fail "player-launcher gui -h failed: $gui_output"
fi

reported="$("$dir/player-launcher" --version | awk '{print $2}')"
[[ "$reported" == "$version" ]] \
  || fail "player-launcher reports version $reported, expected $version"

echo "check-linux-package: OK $name (window build, version $version)"

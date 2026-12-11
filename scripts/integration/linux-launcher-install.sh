#!/usr/bin/env bash
# Integration scenario: the packaged Linux launcher installs into a throwaway
# home, runs, and uninstalls cleanly.
#
# Builds the Fyne launcher (cgo, X11/OpenGL development packages), packages it
# with scripts/release/package-linux-launcher.sh, extracts the tarball, and
# drives install.sh through its single canonical mechanism: --prefix. HOME and
# every XDG variable also point at an empty throwaway home, which must stay
# untouched, proving nothing is written outside the prefix.
#
# Usage: scripts/integration/linux-launcher-install.sh
# Needs: go with cgo, gcc, X11/OpenGL development packages, tar, gzip.
set -euo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rpg-launcher-install.XXXXXX")"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf -- "$WORK"' EXIT

pass() { printf 'PASS %s\n' "$*"; }
fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}
expect() { # description, command...
  local description="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass "$description"; else fail "$description"; fi
}

# Keep Go's caches where they are: HOME is about to point at an empty directory.
GOCACHE="$(go env GOCACHE)"
GOMODCACHE="$(go env GOMODCACHE)"
export GOCACHE GOMODCACHE

HOME_DIR="$WORK/home"
PREFIX="$WORK/prefix"
mkdir -p "$HOME_DIR/.config" "$HOME_DIR/.local" "$PREFIX"
export HOME="$HOME_DIR"
export XDG_DATA_HOME="$HOME_DIR/.local/share"
export XDG_CONFIG_HOME="$HOME_DIR/.config"
export XDG_CACHE_HOME="$HOME_DIR/.cache"
export XDG_STATE_HOME="$HOME_DIR/.local/state"

# --- build and package -------------------------------------------------------
BIN="$WORK/player-launcher"
(cd "$ROOT/player-launcher" && CGO_ENABLED=1 go build -tags fyne -trimpath -ldflags "-s -w" -o "$BIN" ./cmd/player-launcher)
version="$("$BIN" --version | awk '{print $2}')"
[[ -n "$version" ]] || fail "launcher did not report a version"
pass "built the Fyne launcher $version"

export SOURCE_DATE_EPOCH=315532800
"$ROOT/scripts/release/package-linux-launcher.sh" --binary "$BIN" --version "$version" --out "$WORK/pkg" >/dev/null
TARBALL="$WORK/pkg/RpgGodotLauncher-linux-x86_64-$version.tar.gz"
"$ROOT/scripts/release/check-linux-package.sh" "$TARBALL" --version "$version" >/dev/null
pass "packaged launcher is the window build at version $version"

# An executable built without -tags fyne must not be packaged.
(cd "$ROOT/player-launcher" && CGO_ENABLED=0 go build -o "$WORK/stub" ./cmd/player-launcher)
if "$ROOT/scripts/release/package-linux-launcher.sh" --binary "$WORK/stub" --version "$version" --out "$WORK/stubpkg" >/dev/null 2>&1; then
  fail "the CLI stub was packaged"
fi
pass "the CLI stub is refused"

tar -xzf "$TARBALL" -C "$WORK"
PKG="$WORK/RpgGodotLauncher-linux-x86_64-$version"

# --- install -----------------------------------------------------------------
# Taken after the Go toolchain ran, which keeps its own telemetry under HOME.
home_before="$(cd "$HOME_DIR" && find . | sort)"
# User files that no install or uninstall may touch.
mkdir -p "$PREFIX/share/applications" "$PREFIX/share/godot/app_userdata/rpg" "$PREFIX/bin"
echo other >"$PREFIX/share/applications/other.desktop"
echo save >"$PREFIX/share/godot/app_userdata/rpg/hero.save"
echo tool >"$PREFIX/bin/other-tool"
unrelated_sum() { (cd "$PREFIX" && sha256sum share/applications/other.desktop share/godot/app_userdata/rpg/hero.save bin/other-tool); }
unrelated_before="$(unrelated_sum)"

"$PKG/install.sh" --prefix "$PREFIX" --command-link >"$WORK/install.log"
pass "installer succeeded"

MANAGED="$PREFIX/share/rpg-godot/launcher"
EXE="$MANAGED/player-launcher"
DESKTOP="$PREFIX/share/applications/fun.ravine.rpg.desktop"
ICON="$PREFIX/share/icons/hicolor/scalable/apps/fun.ravine.rpg.svg"
LINK="$PREFIX/bin/player-launcher"

expect "installed launcher is executable" test -x "$EXE"
self_test="$("$EXE" --self-test)" || fail "installed launcher failed its headless self-test"
grep -q 'PASS' <<<"$self_test" || fail "self-test printed no PASS lines"
pass "installed launcher passes its headless self-test"
"$LINK" --version | grep -q "player-launcher $version" || fail "command link does not run the installed launcher"
pass "command link runs the installed launcher"

key() { sed -n "s/^$1=//p" "$DESKTOP" | head -1; }
for required in Type Name Comment Exec TryExec Icon Terminal Categories StartupNotify StartupWMClass; do
  [[ -n "$(key "$required")" ]] || fail "desktop entry is missing $required"
done
pass "desktop entry has every required key"
[[ "$(key Terminal)" == false && "$(key StartupNotify)" == true ]] || fail "Terminal/StartupNotify wrong"
[[ "$(key Categories)" == *Game* ]] || fail "desktop entry is not in the Game category"
[[ "$(key Icon)" == fun.ravine.rpg && "$(key StartupWMClass)" == fun.ravine.rpg ]] || fail "icon/class do not match the app ID"
exec_line="$(key Exec)"
exec_path="${exec_line#\"}"
exec_path="${exec_path%%\"*}"
[[ "$exec_path" == /* ]] || fail "Exec is not absolute: $exec_line"
[[ "$exec_path" -ef "$EXE" && -x "$exec_path" ]] || fail "Exec does not resolve to the installed launcher: $exec_line"
[[ "$(key TryExec)" -ef "$EXE" ]] || fail "TryExec does not resolve to the installed launcher"
[[ "$exec_line" == *' gui' ]] || fail "Exec does not start the window: $exec_line"
pass "desktop entry resolves to the installed launcher"
if command -v desktop-file-validate >/dev/null 2>&1; then
  desktop-file-validate "$DESKTOP" || fail "desktop-file-validate rejected the entry"
  pass "desktop-file-validate accepts the entry"
fi
[[ -s "$ICON" ]] && cmp -s "$ICON" "$PKG/fun.ravine.rpg.svg" || fail "installed icon is missing or differs from the packaged icon"
pass "icon is installed in the hicolor theme"

# The installed set, ignoring generated desktop/icon caches.
installed() { (cd "$PREFIX" && find . ! -name mimeinfo.cache ! -name icon-theme.cache -printf '%p %y\n' | sort); }
expected_new="$(installed)"
for path in ./share/rpg-godot/launcher/player-launcher ./share/rpg-godot/launcher/install.sh \
  ./share/applications/fun.ravine.rpg.desktop ./share/icons/hicolor/scalable/apps/fun.ravine.rpg.svg ./bin/player-launcher; do
  grep -q "^$path " <<<"$expected_new" || fail "installer did not place $path"
done
[[ "$(unrelated_sum)" == "$unrelated_before" ]] || fail "install modified unrelated user files"
[[ "$(cd "$HOME_DIR" && find . | sort)" == "$home_before" ]] \
  || fail "install wrote into the throwaway HOME instead of the prefix: $(diff <(echo "$home_before") <(cd "$HOME_DIR" && find . | sort) | tr '\n' ' ')"
pass "install placed only the owned files under the prefix"

# --- reinstall: idempotent ---------------------------------------------------
desktop_before="$(sha256sum "$DESKTOP")"
exe_before="$(sha256sum "$EXE")"
"$PKG/install.sh" --prefix "$PREFIX" --command-link >"$WORK/reinstall.log"
[[ "$(installed)" == "$expected_new" ]] || fail "reinstall changed the file set"
[[ "$(sha256sum "$DESKTOP")" == "$desktop_before" && "$(sha256sum "$EXE")" == "$exe_before" ]] || fail "reinstall changed the entry or launcher"
[[ "$(find "$PREFIX/share/applications" -name 'fun.ravine.rpg*.desktop' | wc -l)" == 1 ]] || fail "reinstall duplicated the menu entry"
pass "reinstall is idempotent (no duplicate files or menu entries)"

# --- upgrade: same paths, managed state kept ---------------------------------
mkdir -p "$MANAGED/.rpg-update"
echo '{"current":"kept"}' >"$MANAGED/.rpg-update/state.json"
echo client >"$MANAGED/RpgGodot-linux-x86_64"
cp "$BIN" "$WORK/player-launcher-next"
printf 'next' >>"$WORK/player-launcher-next" # same version, different bytes
"$ROOT/scripts/release/package-linux-launcher.sh" --binary "$WORK/player-launcher-next" --version "$version" --out "$WORK/pkg2" >/dev/null
tar -xzf "$WORK/pkg2/RpgGodotLauncher-linux-x86_64-$version.tar.gz" -C "$WORK/pkg2"
"$WORK/pkg2/RpgGodotLauncher-linux-x86_64-$version/install.sh" --prefix "$PREFIX" --command-link >"$WORK/upgrade.log"
grep -q Upgraded "$WORK/upgrade.log" || fail "upgrade was not reported"
[[ "$(sha256sum "$EXE")" != "$exe_before" ]] || fail "upgrade did not replace the launcher"
[[ "$(sha256sum "$DESKTOP")" == "$desktop_before" ]] || fail "upgrade changed the menu entry (a task-bar pin would break)"
[[ "$(<"$MANAGED/.rpg-update/state.json")" == '{"current":"kept"}' && "$(<"$MANAGED/RpgGodot-linux-x86_64")" == client ]] \
  || fail "upgrade did not keep the managed update state and client"
[[ "$exec_path" -ef "$EXE" ]] || fail "upgrade moved the launcher"
pass "upgrade keeps the executable path, menu entry, and managed state"

# --- uninstall ---------------------------------------------------------------
"$MANAGED/install.sh" --prefix "$PREFIX" --uninstall >"$WORK/uninstall.log"
for gone in "$MANAGED" "$DESKTOP" "$ICON" "$LINK"; do
  [[ ! -e "$gone" && ! -L "$gone" ]] || fail "uninstall left $gone"
done
[[ "$(unrelated_sum)" == "$unrelated_before" ]] || fail "uninstall modified unrelated user files"
[[ "$(cd "$HOME_DIR" && find . | sort)" == "$home_before" ]] || fail "uninstall touched the throwaway HOME"
leftover="$(cd "$PREFIX" && find . ! -name mimeinfo.cache ! -name icon-theme.cache -type f | sort)"
expected_left="$(printf '%s\n' ./bin/other-tool ./share/applications/other.desktop ./share/godot/app_userdata/rpg/hero.save)"
[[ "$leftover" == "$expected_left" ]] || fail "uninstall left unexpected files: $leftover"
grep -q "credential store was not touched" "$WORK/uninstall.log" || fail "uninstall did not mention the credential store"
pass "uninstall removed the owned launcher, icon, entry, and command link and left unrelated files"

echo "LINUX LAUNCHER INSTALL: PASS"

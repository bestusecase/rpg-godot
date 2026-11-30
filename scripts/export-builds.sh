#!/usr/bin/env bash
# Build the three tracked export presets locally.
#
# Requires the pinned Godot 4.7.2 editor and matching export templates:
#   ~/.local/share/godot/export_templates/4.7.2.stable/
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT_BIN="${GODOT_BIN:-$HOME/Applications/godot/godot}"

if [[ ! -x "$GODOT_BIN" ]]; then
  echo "Godot binary not found at $GODOT_BIN" >&2
  echo "Set GODOT_BIN or install the pinned engine." >&2
  exit 1
fi

cd "$ROOT"
mkdir -p build/windows-client build/linux-client build/linux-server

targets="${EXPORT_TARGETS:-all}"
case "$targets" in
  all|linux|windows) ;;
  *)
    echo "EXPORT_TARGETS must be all, linux, or windows (got '$targets')" >&2
    exit 1
    ;;
esac

export_preset() {
  local preset="$1" output="$2"
  echo "==> $preset"
  rm -f "$output"
  "$GODOT_BIN" --headless --path . --export-release "$preset" "$output"
  if [[ ! -s "$output" ]]; then
    echo "Export '$preset' did not produce $output" >&2
    exit 1
  fi
}

if [[ "$targets" == "all" || "$targets" == "windows" ]]; then
  export_preset "Windows Client" build/windows-client/RpgGodot.exe
fi
if [[ "$targets" == "all" || "$targets" == "linux" ]]; then
  export_preset "Linux Client" build/linux-client/RpgGodot.x86_64
  export_preset "Linux Dedicated Server" build/linux-server/rpg-godot-server.x86_64
fi

# The build-info smoke is only meaningful on the host that can execute the
# Linux artifacts. Set EXPORT_ONLY=1 when cross-exporting from macOS/Windows.
if [[ "$(uname -s)" == "Linux" && "${EXPORT_ONLY:-0}" != "1" ]]; then
  echo
  echo "Build info:"
  ./build/linux-client/RpgGodot.x86_64 --headless -- --print-build-info
  ./build/linux-server/rpg-godot-server.x86_64 --headless -- --print-build-info
fi

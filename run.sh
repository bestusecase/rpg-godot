#!/usr/bin/env bash
# Launch the combat prototype. Override GODOT_BIN if your editor lives elsewhere.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GODOT_BIN="${GODOT_BIN:-$HOME/Applications/godot/godot}"

if [[ ! -x "$GODOT_BIN" ]]; then
	echo "Godot not found at $GODOT_BIN" >&2
	echo "Set GODOT_BIN=/path/to/godot or install the portable editor there." >&2
	exit 1
fi

exec "$GODOT_BIN" --path "$ROOT" "$@"

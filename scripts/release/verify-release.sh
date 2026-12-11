#!/usr/bin/env bash
# Verify a signed release directory end to end.
#
# Usage:
#   scripts/release/verify-release.sh <release-dir> [--allow-test-key]
#
# The directory must contain release-manifest.json, release-manifest.json.sig,
# and every artifact named in the manifest. Verification uses the public key
# embedded in the launcher, so a development checkout cannot silently trust an
# arbitrary key. Pass --allow-test-key only for the local rehearsal key.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIR="${1:-}"
if [[ -z "$DIR" ]]; then
  echo "usage: $0 <release-dir> [--allow-test-key]" >&2
  exit 2
fi
DIR="$(realpath "$DIR")"
shift || true

extra=()
for arg in "$@"; do
  case "$arg" in
    --allow-test-key) extra+=("--allow-test-key") ;;
    *)
      echo "unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

cd "$ROOT/player-launcher"
go run ./cmd/release-tool verify \
  --manifest "$DIR/release-manifest.json" \
  --signature "$DIR/release-manifest.json.sig" \
  --artifact-dir "$DIR" \
  ${extra[@]+"${extra[@]}"}

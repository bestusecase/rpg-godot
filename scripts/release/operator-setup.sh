#!/usr/bin/env bash
# Provision the release signing secret and rotate the embedded public key.
#
# This script never generates, creates, or prints a private key. Provide an
# existing ed25519 private key (PEM PKCS#8 is recommended) and the script:
#   1. derives its public key with the release tool,
#   2. uploads the private key to the protected `release` GitHub environment
#      secret RELEASE_SIGNING_KEY (without printing it), and
#   3. optionally rewrites player-launcher/internal/release/trusted_keys.go so
#      the launcher embeds only that public key.
#
# Usage:
#   RELEASE_SIGNING_KEY_FILE=/secure/release-signing-key.pem \
#     scripts/release/operator-setup.sh --key-id release-2026 --write
#
#   RELEASE_SIGNING_KEY_FILE=... scripts/release/operator-setup.sh \
#     --key-id release-2026 --repo bestusecase/rpg-godot --write
#
# Rotating later: keep the old key in DefaultTrustedKeys while launchers that
# trust it are still supported, add the new key with a new --key-id, sign the
# next release with the new private key, then remove the old key after the
# minimum supported launcher has moved on.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KEY_FILE="${RELEASE_SIGNING_KEY_FILE:-}"
KEY_ID=""
REPO=""
WRITE=0

usage() {
  cat >&2 <<'EOF'
usage: RELEASE_SIGNING_KEY_FILE=<path> scripts/release/operator-setup.sh \
         --key-id <id> [--repo owner/name] [--write]

  --key-id  Stable identifier embedded beside the public key (e.g. release-2026)
  --repo    GitHub repository; defaults to the current gh repository
  --write   Rewrite the launcher trust store with this public key
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --key-id) KEY_ID="${2:-}"; shift 2 ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    --write) WRITE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ -z "$KEY_FILE" || ! -f "$KEY_FILE" ]]; then
  echo "RELEASE_SIGNING_KEY_FILE must name an existing private key file." >&2
  echo "This script does not generate keys; create one in protected storage." >&2
  exit 2
fi
if [[ -z "$KEY_ID" ]]; then
  echo "--key-id is required (for example release-2026)." >&2
  exit 2
fi
if [[ ! "$KEY_ID" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "invalid --key-id: use letters, digits, dot, underscore, or hyphen." >&2
  exit 2
fi
if [[ "$(uname -s)" == "Linux" ]]; then
  mode="$(stat -c '%a' "$KEY_FILE")"
  if (( (8#$mode & 8#077) != 0 )); then
    echo "warning: $KEY_FILE is group/world accessible; restrict it to the owner." >&2
  fi
fi

if [[ -z "$REPO" ]]; then
  REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
fi

cd "$ROOT/player-launcher"
PUBLIC_KEY="$(go run ./cmd/release-tool public-key --key-file "$KEY_FILE")"
if [[ -z "$PUBLIC_KEY" ]]; then
  echo "could not derive a public key; is the file an ed25519 private key?" >&2
  exit 1
fi

echo "Repository: $REPO"
echo "Key id:     $KEY_ID"
echo "Public key: $PUBLIC_KEY"
echo

echo "Uploading RELEASE_SIGNING_KEY to the protected 'release' environment..."
gh secret set RELEASE_SIGNING_KEY \
  --repo "$REPO" \
  --env release \
  < "$KEY_FILE"
echo "Secret uploaded. The private key was read from the file and never printed."
echo

if (( WRITE == 1 )); then
  cat > "$ROOT/player-launcher/internal/release/trusted_keys.go" <<EOF
package release

// DefaultTrustedKeys is the trust anchor embedded in the launcher.
//
// Provisioned by scripts/release/operator-setup.sh. The private half of each
// key exists only in the protected RELEASE_SIGNING_KEY secret; this file
// contains public keys only. Keep an older key listed while launchers that
// trust it are still supported, then remove it during the next rotation.
var DefaultTrustedKeys = []TrustedKey{
	{
		ID:        "$KEY_ID",
		PublicKey: "$PUBLIC_KEY",
	},
}
EOF
  echo "Rewrote player-launcher/internal/release/trusted_keys.go."
  echo "Review, commit, and merge it before creating a version tag."
else
  echo "Add this entry to player-launcher/internal/release/trusted_keys.go:"
  echo
  echo "  {ID: \"$KEY_ID\", PublicKey: \"$PUBLIC_KEY\"},"
  echo
  echo "Then commit it, merge to main, and tag a release."
fi

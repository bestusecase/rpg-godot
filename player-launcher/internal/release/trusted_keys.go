package release

// DefaultTrustedKeys is the trust anchor embedded in the launcher.
//
// The placeholder below is the public half of the RFC 8032 ed25519 test
// vector (whose private half is public and therefore worthless). It is marked
// TestOnly so Verify refuses to trust a release signed with it. Before the
// first public release, an operator must rotate in the real public key with
// scripts/release/operator-setup.sh; see docs/RELEASES.md. Rotating replaces
// this entry with a production key whose private half exists only in the
// protected RELEASE_SIGNING_KEY secret.
var DefaultTrustedKeys = []TrustedKey{
	{
		ID:        "dev-placeholder",
		PublicKey: "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
		TestOnly:  true,
	},
}

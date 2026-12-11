package release

// DefaultTrustedKeys is the trust anchor embedded in the launcher.
//
// Provisioned by scripts/release/operator-setup.sh. The private half of each
// key exists only in the protected RELEASE_SIGNING_KEY secret; this file
// contains public keys only. Keep an older key listed while launchers that
// trust it are still supported, then remove it during the next rotation.
var DefaultTrustedKeys = []TrustedKey{
	{
		ID:        "release-2026",
		PublicKey: "Q3y3U3cWUEVsB5Enbe5TF0kGmh8lVMWwQxmaHQsf7Do=",
	},
}

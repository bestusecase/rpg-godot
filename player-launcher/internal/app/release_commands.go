package app

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

// releaseCommand verifies a downloaded release manifest. It is intentionally
// read-only: self-update is a later issue, but the trust model and the embedded
// public key ship now so a future updater cannot invent its own verification.
func releaseCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		printReleaseUsage(stderr)
		return ExitUsage
	}
	switch args[0] {
	case "verify":
		return releaseVerifyCommand(args[1:], stdout, stderr)
	case "help", "-h", "--help":
		printReleaseUsage(stdout)
		return ExitOK
	default:
		fmt.Fprintf(stderr, "player-launcher: unknown release command %q\n", args[0])
		printReleaseUsage(stderr)
		return ExitUsage
	}
}

func releaseVerifyCommand(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher release verify", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() { printReleaseUsage(stderr) }

	manifestPath := flags.String("manifest", "", "path to release-manifest.json")
	signaturePath := flags.String("signature", "", "path to release-manifest.json.sig (default: manifest + .sig)")
	artifactDir := flags.String("artifact-dir", "", "directory containing the downloaded artifacts")
	publicKey := flags.String("public-key", "", "public key file or base64 value (default: embedded trust store)")
	allowTestKey := flags.Bool("allow-test-key", false, "accept the embedded development key (local checks only)")

	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if *manifestPath == "" {
		fmt.Fprintln(stderr, "player-launcher: release verify requires --manifest")
		return ExitUsage
	}
	if *signaturePath == "" {
		*signaturePath = *manifestPath + ".sig"
	}

	manifestBytes, err := os.ReadFile(*manifestPath)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: release verify: read manifest: %v\n", err)
		return ExitError
	}
	signatureBytes, err := os.ReadFile(*signaturePath)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: release verify: read signature: %v\n", err)
		return ExitError
	}

	keys := release.DefaultTrustedKeys
	if *publicKey != "" {
		raw, err := readPublicKeySource(*publicKey)
		if err != nil {
			fmt.Fprintf(stderr, "player-launcher: release verify: %v\n", err)
			return ExitError
		}
		parsed, err := release.ParsePublicKey(raw)
		if err != nil {
			fmt.Fprintf(stderr, "player-launcher: release verify: %v\n", err)
			return ExitError
		}
		signature, err := release.ParseSignature(signatureBytes)
		if err != nil {
			fmt.Fprintf(stderr, "player-launcher: release verify: %v\n", err)
			return ExitError
		}
		keys = []release.TrustedKey{{ID: signature.KeyID, PublicKey: release.PublicKeyBase64(parsed)}}
	} else if *allowTestKey {
		keys = make([]release.TrustedKey, len(release.DefaultTrustedKeys))
		for i, key := range release.DefaultTrustedKeys {
			key.TestOnly = false
			keys[i] = key
		}
	}

	verified, err := release.Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: release verify: %v\n", err)
		return ExitError
	}
	if *artifactDir != "" {
		if err := release.VerifyArtifacts(verified.Manifest, *artifactDir); err != nil {
			fmt.Fprintf(stderr, "player-launcher: release verify: %v\n", err)
			return ExitError
		}
	}

	fmt.Fprintf(stdout, "release verify: OK tag=%s key=%s artifacts=%d\n",
		verified.Manifest.Tag, verified.KeyID, len(verified.Manifest.Artifacts))
	return ExitOK
}

func readPublicKeySource(source string) ([]byte, error) {
	if info, err := os.Stat(source); err == nil && info.Mode().IsRegular() {
		return os.ReadFile(source)
	}
	return []byte(source), nil
}

func printReleaseUsage(w io.Writer) {
	fmt.Fprint(w, `Usage:
  player-launcher release verify --manifest <release-manifest.json> \
      [--signature <release-manifest.json.sig>] [--artifact-dir <dir>] \
      [--public-key <file|base64>] [--allow-test-key]

The default trust store contains only the public verification key embedded in
the launcher. --public-key is for local development and tests; production
verification must use the embedded key.
`)
}

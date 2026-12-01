package app

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/update"
)

const (
	releaseURLEnv  = "RPG_GODOT_RELEASE_URL"
	launcherDirEnv = "RPG_GODOT_LAUNCHER_DIR"
)

// updateCommand downloads, verifies, and installs a newer signed launcher.
func updateCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher update", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() { printUpdateUsage(stderr) }

	releaseURL := flags.String("release-url", os.Getenv(releaseURLEnv),
		"release base URL (env "+releaseURLEnv+"; default: GitHub latest release)")
	installDir := flags.String("install-dir", os.Getenv(launcherDirEnv),
		"managed launcher install directory (env "+launcherDirEnv+"; default: beside the launcher)")
	launcherPath := flags.String("launcher-path", "", "launcher file to replace (default: the running executable; tests only)")
	checkOnly := flags.Bool("check", false, "report whether a newer release exists without installing")
	withClient := flags.Bool("with-client", false, "also download, verify, and install the matching game client")
	requiredProtocol := flags.Int(
		"required-protocol", 0,
		"server-required protocol for a compatibility update (0 = this launcher's)",
	)
	requiredContentSchema := flags.Int(
		"required-content-schema", 0,
		"server-required content schema for a compatibility update (0 = this launcher's)",
	)
	publicKey := flags.String("public-key", "", "public key file or base64 value (default: embedded trust store; local tests only)")
	allowTestKey := flags.Bool("allow-test-key", false, "accept the embedded development key (local checks only)")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintf(stderr, "player-launcher: update does not take positional arguments\n")
		return ExitUsage
	}

	keys, explicitKey, err := updateTrustOptions(*publicKey, *allowTestKey)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: update: %v\n", err)
		return ExitError
	}
	config := update.Config{
		ReleaseBaseURL:        *releaseURL,
		InstallDir:            *installDir,
		Executable:            *launcherPath,
		CurrentVersion:        Version,
		Protocol:              SupportedProtocol,
		ContentSchema:         SupportedContentSchema,
		RequiredProtocol:      *requiredProtocol,
		RequiredContentSchema: *requiredContentSchema,
		TrustedKeys:           keys,
		PublicKey:             explicitKey,
		Progress:              stdout,
		WithClient:            *withClient,
		CheckOnly:             *checkOnly,
	}
	if *checkOnly {
		_, err = update.Check(ctx, config)
	} else {
		_, err = update.Update(ctx, config)
	}
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: update: %v\n", err)
		return ExitError
	}
	return ExitOK
}

// rollbackCommand restores the retained previous build without the network.
func rollbackCommand(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("player-launcher rollback", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() { printRollbackUsage(stderr) }

	installDir := flags.String("install-dir", os.Getenv(launcherDirEnv),
		"managed launcher install directory (env "+launcherDirEnv+"; default: beside the launcher)")
	launcherPath := flags.String("launcher-path", "", "launcher file to restore (default: the running executable; tests only)")
	publicKey := flags.String("public-key", "", "public key file or base64 value for re-verifying the retained manifest (local tests only)")
	allowTestKey := flags.Bool("allow-test-key", false, "accept the embedded development key (local checks only)")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return ExitOK
		}
		return ExitUsage
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "player-launcher: rollback does not take positional arguments")
		return ExitUsage
	}
	keys, explicitKey, err := updateTrustOptions(*publicKey, *allowTestKey)
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: rollback: %v\n", err)
		return ExitError
	}
	_, err = update.Rollback(update.Config{
		InstallDir:     *installDir,
		Executable:     *launcherPath,
		CurrentVersion: Version,
		Protocol:       SupportedProtocol,
		ContentSchema:  SupportedContentSchema,
		TrustedKeys:    keys,
		PublicKey:      explicitKey,
		Progress:       stdout,
	})
	if err != nil {
		fmt.Fprintf(stderr, "player-launcher: rollback: %v\n", err)
		return ExitError
	}
	return ExitOK
}

// updateTrustOptions mirrors `release verify`: the embedded trust store is
// used unless a test/local key is supplied explicitly. An explicit key borrows
// its id from the detached signature inside the update package.
func updateTrustOptions(publicKey string, allowTestKey bool) ([]release.TrustedKey, string, error) {
	if publicKey != "" {
		raw, err := readPublicKeySource(publicKey)
		if err != nil {
			return nil, "", err
		}
		parsed, err := release.ParsePublicKey(raw)
		if err != nil {
			return nil, "", err
		}
		return nil, release.PublicKeyBase64(parsed), nil
	}
	if allowTestKey {
		keys := make([]release.TrustedKey, len(release.DefaultTrustedKeys))
		for index, key := range release.DefaultTrustedKeys {
			key.TestOnly = false
			keys[index] = key
		}
		return keys, "", nil
	}
	return release.DefaultTrustedKeys, "", nil
}

func printUpdateUsage(w io.Writer) {
	fmt.Fprintf(w, `Usage:
  player-launcher update [--check] [--with-client] \
      [--release-url <url>] [--install-dir <dir>] \
      [--required-protocol <n>] [--required-content-schema <n>] \
      [--public-key <file|base64>] [--allow-test-key]

Downloads release-manifest.json and its detached ed25519 signature, verifies
the signature, version, and compatibility, downloads the launcher (%s/%s) and
optionally the matching client, verifies every size and SHA-256, and only then
replaces the launcher atomically. The previous build is retained for
"player-launcher rollback". --required-protocol and --required-content-schema
let a compatibility update install the signed release for the server's contract
instead of this older launcher's built-in versions. --public-key and
--allow-test-key are for local development and tests; a real update uses the
embedded trust store.

The release URL defaults to %s. Plain http is allowed only for loopback test
servers.
`, runtime.GOOS, runtime.GOARCH, update.DefaultReleaseBaseURL)
}

func printRollbackUsage(w io.Writer) {
	fmt.Fprint(w, `Usage:
  player-launcher rollback [--install-dir <dir>] [--launcher-path <file>] \
      [--public-key <file|base64>] [--allow-test-key]

Restores the launcher build retained by the last successful update. The
retained file's recorded size and SHA-256 are checked before anything is
replaced, so a tampered backup is rejected. No network access is used.
`)
}

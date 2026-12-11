// Command release-tool builds, signs, and verifies tagged release manifests.
//
// The private signing key is read only from RELEASE_SIGNING_KEY (or an explicit
// --key-file for local rehearsal). It is never printed. Run `release-tool help`
// for the subcommands.
package main

import (
	"crypto/ed25519"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

const signingKeyEnv = "RELEASE_SIGNING_KEY"

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Stderr); err != nil {
		fmt.Fprintf(os.Stderr, "release-tool: %v\n", err)
		os.Exit(1)
	}
}

func run(args []string, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		printUsage(stderr)
		return errors.New("missing subcommand")
	}
	switch args[0] {
	case "sign":
		return runSign(args[1:], stdout)
	case "verify":
		return runVerify(args[1:], stdout)
	case "public-key":
		return runPublicKey(args[1:], stdout)
	case "check-key":
		return runCheckKey(args[1:], stdout)
	case "trusted-key-id":
		return runTrustedKeyID(args[1:], stdout)
	case "help", "-h", "--help":
		printUsage(stdout)
		return nil
	default:
		printUsage(stderr)
		return fmt.Errorf("unknown subcommand %q", args[0])
	}
}

func printUsage(w io.Writer) {
	fmt.Fprintf(w, `Usage:
  release-tool sign --tag v1.2.3 --version 1.2.3 --game-build 1.2.3 \
      --protocol 1 --content-version 1.8.0 --content-schema 1 \
      --launcher-version 1.2.3 --min-launcher 1.2.3 \
      --artifact name,kind,platform,arch,path [...] --out <dir> --key-id <id>
  release-tool verify --manifest <file> [--signature <file>] [--artifact-dir <dir>]
      [--public-key <file|base64>] [--allow-test-key]
  release-tool public-key [--key-file <file>]
  release-tool check-key [--key-file <file>] [--allow-test-key]
  release-tool trusted-key-id [--key-file <file>]

The signing key comes from %s (set by protected release secret storage) or an
explicit --key-file. The private key is never printed or written.
`, signingKeyEnv)
}

type stringList []string

func (s *stringList) String() string { return strings.Join(*s, ",") }

func (s *stringList) Set(value string) error {
	*s = append(*s, value)
	return nil
}

type artifactFlag struct {
	Name     string
	Kind     string
	Platform string
	Arch     string
	Path     string
}

func (a *artifactFlag) set(value string) error {
	parts := strings.SplitN(value, ",", 5)
	if len(parts) != 5 {
		return fmt.Errorf("artifact %q must be name,kind,platform,arch,path", value)
	}
	a.Name = strings.TrimSpace(parts[0])
	a.Kind = strings.TrimSpace(parts[1])
	a.Platform = strings.TrimSpace(parts[2])
	a.Arch = strings.TrimSpace(parts[3])
	a.Path = strings.TrimSpace(parts[4])
	return nil
}

func runSign(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("release-tool sign", flag.ContinueOnError)
	flags.SetOutput(io.Discard)

	var tag, version, gameBuild, contentVersion, launcherVersion, minLauncher string
	var releasedAt, outDir, keyID, keyFile string
	var portalURL, gameURL string
	var protocol, contentSchema int
	var artifacts stringList
	flags.StringVar(&tag, "tag", "", "release tag such as v1.2.3")
	flags.StringVar(&version, "version", "", "release version")
	flags.StringVar(&gameBuild, "game-build", "", "game build identity")
	flags.IntVar(&protocol, "protocol", 0, "game protocol version")
	flags.StringVar(&contentVersion, "content-version", "", "content version")
	flags.IntVar(&contentSchema, "content-schema", 0, "content schema version")
	flags.StringVar(&launcherVersion, "launcher-version", "", "launcher version")
	flags.StringVar(&minLauncher, "min-launcher", "", "minimum compatible launcher version")
	flags.StringVar(&portalURL, "portal-url", "https://portal.ravine.fun", "signed portal endpoint")
	flags.StringVar(&gameURL, "game-url", "wss://game.ravine.fun", "signed game endpoint")
	flags.StringVar(&releasedAt, "released-at", "", "RFC3339 release time (default: now)")
	flags.StringVar(&outDir, "out", "", "output directory")
	flags.StringVar(&keyID, "key-id", "", "signing key identifier")
	flags.StringVar(&keyFile, "key-file", "", "private key file (default: "+signingKeyEnv+")")
	flags.Var(&artifacts, "artifact", "name,kind,platform,arch,path (repeatable)")

	if err := flags.Parse(args); err != nil {
		return err
	}
	if tag == "" || version == "" || gameBuild == "" || launcherVersion == "" || outDir == "" {
		return errors.New("sign requires --tag, --version, --game-build, --launcher-version, and --out")
	}
	if protocol <= 0 || contentSchema <= 0 {
		return errors.New("sign requires positive --protocol and --content-schema")
	}
	if keyID == "" {
		return errors.New("sign requires --key-id")
	}
	if len(artifacts) == 0 {
		return errors.New("sign requires at least one --artifact")
	}
	if releasedAt == "" {
		releasedAt = time.Now().UTC().Format(time.RFC3339)
	} else if parsed, err := time.Parse(time.RFC3339, releasedAt); err != nil {
		return fmt.Errorf("--released-at must be RFC3339: %w", err)
	} else {
		releasedAt = parsed.UTC().Format(time.RFC3339)
	}

	privateKey, err := loadPrivateKey(keyFile)
	if err != nil {
		return err
	}

	manifestArtifacts := make([]release.Artifact, 0, len(artifacts))
	for _, raw := range artifacts {
		var entry artifactFlag
		if err := entry.set(raw); err != nil {
			return err
		}
		info, err := os.Stat(entry.Path)
		if err != nil {
			return fmt.Errorf("artifact %q: %w", entry.Name, err)
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("artifact %q is not a regular file", entry.Path)
		}
		digest, err := release.SHA256File(entry.Path)
		if err != nil {
			return fmt.Errorf("artifact %q: %w", entry.Name, err)
		}
		manifestArtifacts = append(manifestArtifacts, release.Artifact{
			Name:     entry.Name,
			Kind:     entry.Kind,
			Platform: entry.Platform,
			Arch:     entry.Arch,
			Size:     info.Size(),
			SHA256:   digest,
		})
	}

	manifest := release.Manifest{
		Schema:     release.ManifestSchema,
		Tag:        tag,
		Version:    version,
		ReleasedAt: releasedAt,
		Game: release.GameInfo{
			Build:          gameBuild,
			Protocol:       protocol,
			ContentVersion: contentVersion,
			ContentSchema:  contentSchema,
		},
		Launcher: release.LauncherInfo{
			Version:    launcherVersion,
			MinVersion: minLauncher,
		},
		Compatibility: release.Compatibility{
			MinLauncher:   minLauncher,
			Protocol:      protocol,
			ContentSchema: contentSchema,
		},
		Endpoints: release.Endpoints{
			Portal: portalURL,
			Game:   gameURL,
		},
		Artifacts: manifestArtifacts,
		Signatures: []release.SignatureRef{{
			File:      release.SignatureFileName,
			Algorithm: release.SignatureAlgorithm,
			KeyID:     keyID,
		}},
		SignatureFile: release.SignatureFileName,
	}
	if manifest.Launcher.MinVersion == "" {
		manifest.Launcher.MinVersion = launcherVersion
		manifest.Compatibility.MinLauncher = launcherVersion
	}
	if err := release.ValidateManifest(manifest); err != nil {
		return err
	}

	manifestBytes, err := release.EncodeManifest(manifest)
	if err != nil {
		return err
	}
	_, signatureBytes, err := release.Sign(manifestBytes, privateKey, keyID)
	if err != nil {
		return err
	}

	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return fmt.Errorf("create output directory: %w", err)
	}
	if err := writeAtomic(filepath.Join(outDir, release.ManifestFileName), manifestBytes); err != nil {
		return err
	}
	if err := writeAtomic(filepath.Join(outDir, release.SignatureFileName), signatureBytes); err != nil {
		return err
	}

	publicKey := privateKey.Public().(ed25519.PublicKey)
	fmt.Fprintf(stdout, "release-tool: signed %s with %s\n", tag, keyID)
	fmt.Fprintf(stdout, "release-tool: public key %s\n", release.PublicKeyBase64(publicKey))
	fmt.Fprintf(stdout, "release-tool: artifacts %d\n", len(manifestArtifacts))
	return nil
}

func runVerify(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("release-tool verify", flag.ContinueOnError)
	flags.SetOutput(io.Discard)

	var manifestPath, signaturePath, artifactDir, publicKey string
	var allowTestKey bool
	flags.StringVar(&manifestPath, "manifest", "", "manifest file")
	flags.StringVar(&signaturePath, "signature", "", "detached signature file")
	flags.StringVar(&artifactDir, "artifact-dir", "", "directory holding the artifacts named in the manifest")
	flags.StringVar(&publicKey, "public-key", "", "public key file or base64 value (default: embedded trust store)")
	flags.BoolVar(&allowTestKey, "allow-test-key", false, "allow a test-only embedded key (local checks only)")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if manifestPath == "" {
		return errors.New("verify requires --manifest")
	}
	if signaturePath == "" {
		signaturePath = manifestPath + ".sig"
	}

	manifestBytes, err := os.ReadFile(manifestPath)
	if err != nil {
		return fmt.Errorf("read manifest: %w", err)
	}
	signatureBytes, err := os.ReadFile(signaturePath)
	if err != nil {
		return fmt.Errorf("read signature: %w", err)
	}

	keys := release.DefaultTrustedKeys
	if publicKey != "" {
		raw, err := readKeySource(publicKey)
		if err != nil {
			return err
		}
		parsed, err := release.ParsePublicKey(raw)
		if err != nil {
			return err
		}
		parsedSignature, err := release.ParseSignature(signatureBytes)
		if err != nil {
			return err
		}
		keys = []release.TrustedKey{{ID: parsedSignature.KeyID, PublicKey: release.PublicKeyBase64(parsed)}}
	} else if allowTestKey {
		keys = make([]release.TrustedKey, len(release.DefaultTrustedKeys))
		for i, key := range release.DefaultTrustedKeys {
			key.TestOnly = false
			keys[i] = key
		}
	}

	verified, err := release.Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		return err
	}
	if artifactDir != "" {
		if err := release.VerifyArtifacts(verified.Manifest, artifactDir); err != nil {
			return err
		}
	}
	fmt.Fprintf(stdout, "release-tool: verified %s (key %s, artifacts %d)\n",
		verified.Manifest.Tag, verified.KeyID, len(verified.Manifest.Artifacts))
	return nil
}

func runPublicKey(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("release-tool public-key", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	keyFile := flags.String("key-file", "", "private key file (default: "+signingKeyEnv+")")
	if err := flags.Parse(args); err != nil {
		return err
	}
	privateKey, err := loadPrivateKey(*keyFile)
	if err != nil {
		return err
	}
	fmt.Fprintln(stdout, release.PublicKeyBase64(privateKey.Public().(ed25519.PublicKey)))
	return nil
}

func runCheckKey(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("release-tool check-key", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	keyFile := flags.String("key-file", "", "private key file (default: "+signingKeyEnv+")")
	allowTestKey := flags.Bool("allow-test-key", false, "accept the development placeholder (local checks only)")
	if err := flags.Parse(args); err != nil {
		return err
	}
	privateKey, err := loadPrivateKey(*keyFile)
	if err != nil {
		return err
	}
	publicKey := privateKey.Public().(ed25519.PublicKey)
	key, ok := release.MatchesTrustedKey(publicKey, release.DefaultTrustedKeys)
	if !ok {
		production := release.ProductionTrustedKeys(release.DefaultTrustedKeys)
		if len(production) == 0 {
			return errors.New("no production release public key is embedded; run scripts/release/operator-setup.sh and commit the rotated trust store before tagging a release")
		}
		return errors.New("RELEASE_SIGNING_KEY does not match any embedded release public key; rotate the trust store before tagging")
	}
	if key.TestOnly && !*allowTestKey {
		return fmt.Errorf("RELEASE_SIGNING_KEY matches the test-only placeholder %q; provision a production key before tagging", key.ID)
	}
	fmt.Fprintf(stdout, "release-tool: signing key %s matches the embedded trust anchor\n", key.ID)
	return nil
}

func runTrustedKeyID(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("release-tool trusted-key-id", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	keyFile := flags.String("key-file", "", "private key file (default: "+signingKeyEnv+")")
	if err := flags.Parse(args); err != nil {
		return err
	}
	privateKey, err := loadPrivateKey(*keyFile)
	if err != nil {
		return err
	}
	publicKey := privateKey.Public().(ed25519.PublicKey)
	key, ok := release.MatchesTrustedKey(publicKey, release.DefaultTrustedKeys)
	if !ok {
		return errors.New("signing key does not match any embedded release public key")
	}
	if key.TestOnly {
		return fmt.Errorf("signing key matches the test-only placeholder %q", key.ID)
	}
	fmt.Fprintln(stdout, key.ID)
	return nil
}

func loadPrivateKey(keyFile string) (ed25519.PrivateKey, error) {
	var raw []byte
	if keyFile != "" {
		value, err := os.ReadFile(keyFile)
		if err != nil {
			return nil, fmt.Errorf("read signing key file: %w", err)
		}
		raw = value
	} else {
		value := os.Getenv(signingKeyEnv)
		if strings.TrimSpace(value) == "" {
			return nil, fmt.Errorf("%s is empty; the protected release secret is required to sign", signingKeyEnv)
		}
		raw = []byte(value)
	}
	return release.ParsePrivateKey(raw)
}

func readKeySource(source string) ([]byte, error) {
	if info, err := os.Stat(source); err == nil && info.Mode().IsRegular() {
		return os.ReadFile(source)
	}
	return []byte(source), nil
}

func writeAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	temp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if _, err := temp.Write(data); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Chmod(0o644); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	return os.Rename(tempName, path)
}

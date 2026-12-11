// Package release defines the signed release manifest, its detached
// signature, and the verification rules shared by the launcher and the
// release tooling.
//
// The manifest is the trust root for a published release. It names every
// artifact, its exact size and SHA-256, and the compatibility metadata a
// launcher needs before it downloads or starts a build. The manifest bytes are
// signed with ed25519 and the signature is published as a detached JSON file
// so a manifest can be verified without trusting the server that served it.
package release

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	// ManifestSchema is the current release-manifest schema version.
	ManifestSchema = 1
	// SignatureSchema is the current detached-signature schema version.
	SignatureSchema = 1
	// SignatureAlgorithm is the only signing algorithm this package accepts.
	SignatureAlgorithm = "ed25519"
	// ManifestFileName and SignatureFileName are the published asset names.
	ManifestFileName  = "release-manifest.json"
	SignatureFileName = "release-manifest.json.sig"
)

// GameInfo identifies the game build inside a release.
type GameInfo struct {
	Build          string `json:"build"`
	Protocol       int    `json:"protocol"`
	ContentVersion string `json:"content_version"`
	ContentSchema  int    `json:"content_schema"`
}

// LauncherInfo identifies the launcher build inside a release.
type LauncherInfo struct {
	Version    string `json:"version"`
	MinVersion string `json:"min_version"`
}

// Compatibility is the compact compatibility contract checked before install.
type Compatibility struct {
	MinLauncher   string `json:"min_launcher"`
	Protocol      int    `json:"protocol"`
	ContentSchema int    `json:"content_schema"`
}

// Artifact is one downloadable release asset.
type Artifact struct {
	Name     string `json:"name"`
	Kind     string `json:"kind"`
	Platform string `json:"platform"`
	Arch     string `json:"arch"`
	Size     int64  `json:"size"`
	SHA256   string `json:"sha256"`
}

// SignatureRef describes one detached signature file published beside the
// manifest. The manifest is signed first; these references let a reader find
// the signature and key id without guessing file names.
type SignatureRef struct {
	File      string `json:"file"`
	Algorithm string `json:"algorithm"`
	KeyID     string `json:"key_id"`
}

// Endpoints are the deployment addresses a launcher must use. They are part of
// the signed bytes so changing a domain is a release, not a client rebuild.
type Endpoints struct {
	Portal string `json:"portal"`
	Game   string `json:"game"`
}

// Manifest is the canonical release document. Its exact encoded bytes are
// what the detached signature covers.
type Manifest struct {
	Schema        int            `json:"schema"`
	Tag           string         `json:"tag"`
	Version       string         `json:"version"`
	ReleasedAt    string         `json:"released_at"`
	Game          GameInfo       `json:"game"`
	Launcher      LauncherInfo   `json:"launcher"`
	Compatibility Compatibility  `json:"compatibility"`
	Endpoints     Endpoints      `json:"endpoints"`
	Artifacts     []Artifact     `json:"artifacts"`
	Signatures    []SignatureRef `json:"signatures"`
	SignatureFile string         `json:"signature_file"`
}

// Signature is the detached signature document published beside the manifest.
// It signs the exact manifest bytes and repeats the manifest hash so a
// truncated or replaced manifest fails even before ed25519 verification.
type Signature struct {
	Schema         int    `json:"schema"`
	Algorithm      string `json:"algorithm"`
	KeyID          string `json:"key_id"`
	ManifestSHA256 string `json:"manifest_sha256"`
	Signature      string `json:"signature"`
}

// Verified is the result of a successful signature and structure check.
type Verified struct {
	Manifest  Manifest
	Signature Signature
	KeyID     string
}

var (
	sha256Pattern = regexp.MustCompile(`^[a-f0-9]{64}$`)
	versionTag    = regexp.MustCompile(`^v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?$`)
)

func validateEndpoint(raw, scheme, name string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return fmt.Errorf("release endpoints.%s must not be empty", name)
	}
	parsed, err := url.Parse(trimmed)
	if err != nil || !parsed.IsAbs() || parsed.Host == "" {
		return fmt.Errorf("release endpoints.%s must be an absolute %s URL", name, scheme)
	}
	if parsed.Scheme != scheme {
		return fmt.Errorf("release endpoints.%s must use %s (got %s)", name, scheme, parsed.Scheme)
	}
	if parsed.User != nil || parsed.Fragment != "" {
		return fmt.Errorf("release endpoints.%s must not carry credentials or a fragment", name)
	}
	return nil
}

// EncodeManifest returns the canonical bytes that are signed and published.
func EncodeManifest(manifest Manifest) ([]byte, error) {
	raw, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("encode manifest: %w", err)
	}
	return append(raw, '\n'), nil
}

// EncodeSignature returns the canonical signature file bytes.
func EncodeSignature(signature Signature) ([]byte, error) {
	raw, err := json.MarshalIndent(signature, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("encode signature: %w", err)
	}
	return append(raw, '\n'), nil
}

// ParseManifest decodes and validates a manifest document.
func ParseManifest(raw []byte) (Manifest, error) {
	var manifest Manifest
	decoder := json.NewDecoder(strings.NewReader(string(raw)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&manifest); err != nil {
		return Manifest{}, fmt.Errorf("parse release manifest: %w", err)
	}
	if err := ValidateManifest(manifest); err != nil {
		return Manifest{}, err
	}
	return manifest, nil
}

// ParseSignature decodes a detached signature document.
func ParseSignature(raw []byte) (Signature, error) {
	var signature Signature
	decoder := json.NewDecoder(strings.NewReader(string(raw)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&signature); err != nil {
		return Signature{}, fmt.Errorf("parse release signature: %w", err)
	}
	if signature.Schema != SignatureSchema {
		return Signature{}, fmt.Errorf("unsupported signature schema %d (want %d)", signature.Schema, SignatureSchema)
	}
	if signature.Algorithm != SignatureAlgorithm {
		return Signature{}, fmt.Errorf("unsupported signature algorithm %q (want %q)", signature.Algorithm, SignatureAlgorithm)
	}
	if signature.KeyID == "" {
		return Signature{}, errors.New("release signature has no key_id")
	}
	if !sha256Pattern.MatchString(signature.ManifestSHA256) {
		return Signature{}, errors.New("release signature manifest_sha256 is not a lowercase SHA-256 hex digest")
	}
	if signature.Signature == "" {
		return Signature{}, errors.New("release signature is empty")
	}
	return signature, nil
}

// ValidateManifest enforces the fields a launcher depends on.
func ValidateManifest(manifest Manifest) error {
	if manifest.Schema != ManifestSchema {
		return fmt.Errorf("unsupported release manifest schema %d (want %d)", manifest.Schema, ManifestSchema)
	}
	if !versionTag.MatchString(manifest.Tag) {
		return fmt.Errorf("release tag %q is not a version tag such as v1.2.3", manifest.Tag)
	}
	if strings.TrimSpace(manifest.Version) == "" {
		return errors.New("release version must not be empty")
	}
	if _, err := time.Parse(time.RFC3339, manifest.ReleasedAt); err != nil {
		return fmt.Errorf("release released_at must be RFC3339: %w", err)
	}
	if strings.TrimSpace(manifest.Game.Build) == "" {
		return errors.New("game build must not be empty")
	}
	if manifest.Game.Protocol <= 0 {
		return errors.New("game protocol must be a positive integer")
	}
	if manifest.Game.ContentSchema <= 0 {
		return errors.New("game content_schema must be a positive integer")
	}
	if strings.TrimSpace(manifest.Launcher.Version) == "" {
		return errors.New("launcher version must not be empty")
	}
	if strings.TrimSpace(manifest.Launcher.MinVersion) == "" {
		return errors.New("launcher min_version must not be empty")
	}
	if strings.TrimSpace(manifest.Compatibility.MinLauncher) == "" {
		return errors.New("compatibility min_launcher must not be empty")
	}
	if manifest.Compatibility.Protocol <= 0 {
		return errors.New("compatibility protocol must be a positive integer")
	}
	if manifest.Compatibility.ContentSchema <= 0 {
		return errors.New("compatibility content_schema must be a positive integer")
	}
	if manifest.Compatibility.Protocol != manifest.Game.Protocol {
		return fmt.Errorf("compatibility protocol %d does not match game protocol %d",
			manifest.Compatibility.Protocol, manifest.Game.Protocol)
	}
	if manifest.Compatibility.ContentSchema != manifest.Game.ContentSchema {
		return fmt.Errorf("compatibility content_schema %d does not match game content_schema %d",
			manifest.Compatibility.ContentSchema, manifest.Game.ContentSchema)
	}
	// Endpoints were added after the first signed releases. A manifest that
	// predates them carries neither address, and launchers fall back to their
	// compiled defaults. A manifest that carries only one is always a mistake:
	// the published pair must rotate together, so reject a partial block.
	if manifest.Endpoints.Portal != "" || manifest.Endpoints.Game != "" {
		if err := validateEndpoint(manifest.Endpoints.Portal, "https", "portal"); err != nil {
			return err
		}
		if err := validateEndpoint(manifest.Endpoints.Game, "wss", "game"); err != nil {
			return err
		}
	}
	if manifest.SignatureFile == "" {
		return errors.New("signature_file must not be empty")
	}
	if !isSafeBaseName(manifest.SignatureFile) {
		return fmt.Errorf("signature_file %q must be a plain file name", manifest.SignatureFile)
	}
	if len(manifest.Signatures) == 0 {
		return errors.New("release manifest has no signature references")
	}
	for index, signature := range manifest.Signatures {
		if !isSafeBaseName(signature.File) {
			return fmt.Errorf("signatures[%d]: file %q must be a plain file name", index, signature.File)
		}
		if signature.Algorithm != SignatureAlgorithm {
			return fmt.Errorf("signatures[%d]: algorithm %q must be %q", index, signature.Algorithm, SignatureAlgorithm)
		}
		if strings.TrimSpace(signature.KeyID) == "" {
			return fmt.Errorf("signatures[%d]: key_id must not be empty", index)
		}
	}
	if len(manifest.Artifacts) == 0 {
		return errors.New("release manifest has no artifacts")
	}
	seen := make(map[string]struct{}, len(manifest.Artifacts))
	for index, artifact := range manifest.Artifacts {
		if err := validateArtifact(artifact); err != nil {
			return fmt.Errorf("artifacts[%d]: %w", index, err)
		}
		if _, exists := seen[artifact.Name]; exists {
			return fmt.Errorf("artifacts[%d]: duplicate artifact name %q", index, artifact.Name)
		}
		seen[artifact.Name] = struct{}{}
	}
	return nil
}

func validateArtifact(artifact Artifact) error {
	if !isSafeBaseName(artifact.Name) {
		return fmt.Errorf("name %q must be a plain file name", artifact.Name)
	}
	switch artifact.Kind {
	case "client", "server", "launcher":
	default:
		return fmt.Errorf("kind %q must be client, server, or launcher", artifact.Kind)
	}
	switch artifact.Platform {
	case "windows", "linux", "darwin":
	default:
		return fmt.Errorf("platform %q must be windows, linux, or darwin", artifact.Platform)
	}
	if strings.TrimSpace(artifact.Arch) == "" {
		return errors.New("arch must not be empty")
	}
	if artifact.Size < 0 {
		return errors.New("size must not be negative")
	}
	if !sha256Pattern.MatchString(artifact.SHA256) {
		return errors.New("sha256 must be a lowercase SHA-256 hex digest")
	}
	return nil
}

func isSafeBaseName(name string) bool {
	return name != "" && name != "." && name != ".." &&
		!strings.ContainsAny(name, `/\`) && filepath.Base(name) == name
}

// Sign signs the exact manifest bytes and returns the detached signature.
func Sign(manifestBytes []byte, privateKey ed25519.PrivateKey, keyID string) (Signature, []byte, error) {
	if len(privateKey) != ed25519.PrivateKeySize {
		return Signature{}, nil, fmt.Errorf("private key length %d is not ed25519", len(privateKey))
	}
	if strings.TrimSpace(keyID) == "" {
		return Signature{}, nil, errors.New("signing key id must not be empty")
	}
	hash := sha256.Sum256(manifestBytes)
	signature := Signature{
		Schema:         SignatureSchema,
		Algorithm:      SignatureAlgorithm,
		KeyID:          keyID,
		ManifestSHA256: hex.EncodeToString(hash[:]),
		Signature:      encodeBase64(ed25519.Sign(privateKey, manifestBytes)),
	}
	encoded, err := EncodeSignature(signature)
	if err != nil {
		return Signature{}, nil, err
	}
	return signature, encoded, nil
}

// Verify checks a detached signature against the exact manifest bytes and a
// key from the trusted set. It returns a descriptive error for every failure.
func Verify(manifestBytes, signatureBytes []byte, keys []TrustedKey) (Verified, error) {
	manifest, err := ParseManifest(manifestBytes)
	if err != nil {
		return Verified{}, err
	}
	signature, err := ParseSignature(signatureBytes)
	if err != nil {
		return Verified{}, err
	}
	if !manifestDeclaresSignature(manifest, signature) {
		return Verified{}, errors.New("manifest signature references do not match the detached signature")
	}
	key, err := findTrustedKey(keys, signature.KeyID)
	if err != nil {
		return Verified{}, err
	}

	hash := sha256.Sum256(manifestBytes)
	if signature.ManifestSHA256 != hex.EncodeToString(hash[:]) {
		return Verified{}, errors.New("manifest SHA-256 does not match the detached signature")
	}

	publicKey, err := ParsePublicKey([]byte(key.PublicKey))
	if err != nil {
		return Verified{}, fmt.Errorf("trusted key %q: %w", key.ID, err)
	}
	rawSignature, err := decodeBase64(signature.Signature)
	if err != nil {
		return Verified{}, fmt.Errorf("decode release signature: %w", err)
	}
	if !ed25519.Verify(publicKey, manifestBytes, rawSignature) {
		return Verified{}, fmt.Errorf("release signature does not verify with key %q", key.ID)
	}

	return Verified{Manifest: manifest, Signature: signature, KeyID: key.ID}, nil
}

func manifestDeclaresSignature(manifest Manifest, signature Signature) bool {
	for _, ref := range manifest.Signatures {
		if ref.File == manifest.SignatureFile &&
			ref.Algorithm == signature.Algorithm &&
			ref.KeyID == signature.KeyID {
			return true
		}
	}
	return false
}

func findTrustedKey(keys []TrustedKey, id string) (TrustedKey, error) {
	for _, key := range keys {
		if key.ID == id {
			if key.TestOnly {
				return TrustedKey{}, fmt.Errorf("key %q is a test-only key and cannot verify a release", id)
			}
			return key, nil
		}
	}
	ids := make([]string, 0, len(keys))
	for _, key := range keys {
		ids = append(ids, key.ID)
	}
	return TrustedKey{}, fmt.Errorf("release signed with untrusted key %q (trusted: %s)", id, strings.Join(ids, ", "))
}

// VerifyArtifacts checks every artifact's size and SHA-256 in dir.
func VerifyArtifacts(manifest Manifest, dir string) error {
	for _, artifact := range manifest.Artifacts {
		if err := VerifyArtifact(artifact, dir); err != nil {
			return err
		}
	}
	return nil
}

// VerifyArtifact checks one artifact's size and SHA-256 in dir. An updater
// downloads only the artifacts for its platform, so it verifies a subset of
// the signed manifest.
func VerifyArtifact(artifact Artifact, dir string) error {
	path := filepath.Join(dir, artifact.Name)
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("artifact %q: %w", artifact.Name, err)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("artifact %q is not a regular file", artifact.Name)
	}
	if info.Size() != artifact.Size {
		return fmt.Errorf("artifact %q size is %d, manifest says %d", artifact.Name, info.Size(), artifact.Size)
	}
	digest, err := fileSHA256(path)
	if err != nil {
		return fmt.Errorf("artifact %q: %w", artifact.Name, err)
	}
	if digest != artifact.SHA256 {
		return fmt.Errorf("artifact %q SHA-256 is %s, manifest says %s", artifact.Name, digest, artifact.SHA256)
	}
	return nil
}

func fileSHA256(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	hasher := sha256.New()
	if _, err := io.Copy(hasher, file); err != nil {
		return "", err
	}
	return hex.EncodeToString(hasher.Sum(nil)), nil
}

// SHA256File exposes the same digest helper to the release tool.
func SHA256File(path string) (string, error) { return fileSHA256(path) }

package deploy

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// Manifest is the subset of the signed release manifest the deploy
// orchestrator needs. Signature verification belongs to the release tooling;
// the orchestrator verifies the artifact sizes and hashes it is handed and
// asserts the running build against this identity.
type Manifest struct {
	Schema  int    `json:"schema"`
	Tag     string `json:"tag"`
	Version string `json:"version"`
	Game    struct {
		Build          string `json:"build"`
		Protocol       int    `json:"protocol"`
		ContentVersion string `json:"content_version"`
		ContentSchema  int    `json:"content_schema"`
	} `json:"game"`
	Artifacts []Artifact `json:"artifacts"`
}

// Artifact is one published release file.
type Artifact struct {
	Name     string `json:"name"`
	Kind     string `json:"kind"`
	Platform string `json:"platform"`
	Arch     string `json:"arch"`
	Size     int64  `json:"size"`
	SHA256   string `json:"sha256"`
}

// Expectation is the identity the new build must report after deployment.
type Expectation struct {
	Build          string `json:"build,omitempty"`
	Protocol       int    `json:"protocol,omitempty"`
	ContentVersion string `json:"content_version,omitempty"`
}

// Release names the files installed by a code deploy.
type Release struct {
	Dir            string
	ManifestPath   string
	Manifest       *Manifest
	ServerArtifact string
	AuthArtifact   string
	Expected       Expectation
}

// LoadRelease resolves and verifies one release directory. A manifest is
// optional for tests and manual artifacts, but when present every selected
// artifact must match its recorded size and SHA-256.
func LoadRelease(dir, manifestPath, serverArtifact, authArtifact string) (Release, error) {
	release := Release{
		Dir:            strings.TrimSpace(dir),
		ManifestPath:   strings.TrimSpace(manifestPath),
		ServerArtifact: strings.TrimSpace(serverArtifact),
		AuthArtifact:   strings.TrimSpace(authArtifact),
	}
	if release.Dir != "" {
		absolute, err := filepath.Abs(release.Dir)
		if err != nil {
			return Release{}, fmt.Errorf("resolve release directory: %w", err)
		}
		release.Dir = absolute
	}
	if release.ManifestPath == "" && release.Dir != "" {
		release.ManifestPath = filepath.Join(release.Dir, "release-manifest.json")
	}
	if release.ManifestPath != "" {
		manifest, err := loadManifest(release.ManifestPath)
		if err != nil {
			return Release{}, err
		}
		release.Manifest = manifest
		release.Expected = Expectation{
			Build:          firstNonEmpty(manifest.Game.Build, manifest.Version),
			Protocol:       manifest.Game.Protocol,
			ContentVersion: manifest.Game.ContentVersion,
		}
		if release.ServerArtifact == "" {
			if artifact, ok := findArtifact(manifest.Artifacts, "server", "linux", "amd64"); ok {
				release.ServerArtifact = filepath.Join(release.Dir, artifact.Name)
			}
		}
	}

	if release.ServerArtifact == "" && release.Dir != "" {
		candidate := filepath.Join(release.Dir, "RpgGodotServer-linux-x86_64")
		if _, err := os.Stat(candidate); err == nil {
			release.ServerArtifact = candidate
		}
	}
	if release.AuthArtifact == "" && release.Dir != "" {
		candidate := filepath.Join(release.Dir, "portal")
		if _, err := os.Stat(candidate); err == nil {
			release.AuthArtifact = candidate
		}
	}

	if release.ServerArtifact == "" {
		return Release{}, errors.New("release has no Linux amd64 server artifact")
	}
	if err := verifyArtifact(release, release.ServerArtifact, true); err != nil {
		return Release{}, err
	}
	if release.AuthArtifact != "" {
		if err := verifyArtifact(release, release.AuthArtifact, false); err != nil {
			return Release{}, err
		}
	}
	return release, nil
}

func loadManifest(path string) (*Manifest, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read release manifest: %w", err)
	}
	var manifest Manifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return nil, fmt.Errorf("parse release manifest: %w", err)
	}
	if manifest.Schema != 1 {
		return nil, fmt.Errorf("unsupported release manifest schema %d", manifest.Schema)
	}
	if strings.TrimSpace(manifest.Version) == "" {
		return nil, errors.New("release manifest has no version")
	}
	if strings.TrimSpace(manifest.Game.Build) == "" &&
		strings.TrimSpace(manifest.Version) == "" {
		return nil, errors.New("release manifest has no game build identity")
	}
	if manifest.Game.Protocol <= 0 {
		return nil, errors.New("release manifest has no game protocol")
	}
	if strings.TrimSpace(manifest.Game.ContentVersion) == "" {
		return nil, errors.New("release manifest has no content version")
	}
	return &manifest, nil
}

func findArtifact(artifacts []Artifact, kind, platform, arch string) (Artifact, bool) {
	for _, artifact := range artifacts {
		if artifact.Kind == kind && artifact.Platform == platform && artifact.Arch == arch {
			return artifact, true
		}
	}
	return Artifact{}, false
}

func verifyArtifact(release Release, path string, requireListed bool) error {
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("release artifact %s: %w", path, err)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("release artifact %s is not a regular file", path)
	}
	if release.Manifest == nil {
		return nil
	}
	name := filepath.Base(path)
	for _, artifact := range release.Manifest.Artifacts {
		if artifact.Name != name {
			continue
		}
		if artifact.Size > 0 && info.Size() != artifact.Size {
			return fmt.Errorf(
				"release artifact %s size %d does not match manifest %d",
				name, info.Size(), artifact.Size,
			)
		}
		if artifact.SHA256 != "" {
			sum, err := fileSHA256(path)
			if err != nil {
				return err
			}
			if !strings.EqualFold(sum, artifact.SHA256) {
				return fmt.Errorf(
					"release artifact %s SHA-256 %s does not match manifest %s",
					name, sum, artifact.SHA256,
				)
			}
		}
		return nil
	}
	if requireListed {
		return fmt.Errorf("release artifact %s is not listed in the manifest", name)
	}
	return nil
}

func fileSHA256(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", fmt.Errorf("open release artifact: %w", err)
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return "", fmt.Errorf("hash release artifact: %w", err)
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if trimmed := strings.TrimSpace(value); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

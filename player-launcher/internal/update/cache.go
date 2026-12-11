package update

import (
	"fmt"
	"os"
	"path/filepath"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

const verifiedDirName = "verified"

// Cached is what the last accepted release check left in the install root.
type Cached struct {
	// Endpoints are the signed portal and game addresses, already validated as
	// absolute https and wss.
	Endpoints release.Endpoints
	Tag       string
	Version   string
	// ClientPath is the recorded client file; ClientVerified is true only when
	// that file still matches the size and SHA-256 recorded at install time.
	ClientPath     string
	ClientVerified bool
}

// saveVerified keeps the manifest and detached signature of an accepted release.
// Storing the signed bytes, rather than the addresses alone, means the cache is
// re-verified with the embedded trust store whenever it is read: it adds no new
// trust root and an edited file cannot redirect the launcher.
func saveVerified(root string, candidate *candidate) error {
	dir := filepath.Join(root, updateDirName, verifiedDirName)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if err := writeFileAtomic(filepath.Join(dir, release.SignatureFileName), candidate.signatureBytes); err != nil {
		return err
	}
	// The manifest goes last so a reader never sees a manifest whose signature
	// is still the previous release's.
	return writeFileAtomic(filepath.Join(dir, release.ManifestFileName), candidate.manifestBytes)
}

func writeFileAtomic(path string, data []byte) error {
	temp, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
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

// LoadCached re-verifies the manifest saved by an accepted check and returns its
// endpoints and the recorded client. It fails when nothing was saved, when the
// signature no longer verifies against the trust store, or when the endpoints
// are not absolute https/wss. It never touches the network.
func LoadCached(config Config) (Cached, error) {
	if err := config.normalize(); err != nil {
		return Cached{}, err
	}
	dir := filepath.Join(config.InstallDir, updateDirName, verifiedDirName)
	manifestBytes, err := os.ReadFile(filepath.Join(dir, release.ManifestFileName))
	if err != nil {
		return Cached{}, fmt.Errorf("no verified release is cached: %w", err)
	}
	signatureBytes, err := os.ReadFile(filepath.Join(dir, release.SignatureFileName))
	if err != nil {
		return Cached{}, fmt.Errorf("no verified release is cached: %w", err)
	}
	keys, err := config.verificationKeys(signatureBytes)
	if err != nil {
		return Cached{}, err
	}
	verified, err := release.Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		return Cached{}, fmt.Errorf("%w: cached manifest: %v", ErrManifest, err)
	}
	if err := release.ValidateEndpoints(verified.Manifest.Endpoints); err != nil {
		return Cached{}, fmt.Errorf("%w: cached manifest: %v", ErrManifest, err)
	}
	cached := Cached{
		Endpoints: verified.Manifest.Endpoints,
		Tag:       verified.Manifest.Tag,
		Version:   verified.Manifest.Version,
	}
	cached.ClientPath, cached.ClientVerified = config.recordedClient()
	return cached, nil
}

// recordedClient returns the installed client and whether it still matches the
// size and hash recorded when it was installed from a verified release.
func (c *Config) recordedClient() (string, bool) {
	state, err := loadState(c.InstallDir)
	if err != nil || state.Current == nil {
		return "", false
	}
	for _, component := range state.Current.Components {
		if component.Kind != "client" {
			continue
		}
		path, err := safeJoin(c.InstallDir, component.Entry)
		if err != nil {
			return "", false
		}
		info, err := os.Stat(path)
		if err != nil {
			return path, false
		}
		digest, err := release.SHA256File(path)
		return path, err == nil && info.Size() == component.Size && digest == component.SHA256
	}
	return "", false
}

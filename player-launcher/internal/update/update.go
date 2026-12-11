// Package update implements signed launcher self-update and rollback.
//
// A release is discovered by downloading the detached-signed
// release-manifest.json, verifying it with the launcher's embedded ed25519
// trust store, checking version and compatibility, and only then downloading
// the launcher (and optionally client) artifact. Every artifact is checked
// against the signed size and SHA-256 before the install pointer changes.
//
// Installs are staged under <install>/.rpg-update and published atomically;
// the build that was running before the update is retained so Rollback can
// restore it. On Windows a running .exe cannot be renamed, so the replacement
// is staged and a small PowerShell helper completes it after the launcher
// exits; on Unix the rename is immediate and atomic.
package update

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

const (
	// DefaultProtocol and DefaultContentSchema are the protocol and content
	// schema versions this launcher understands.
	DefaultProtocol      = 1
	DefaultContentSchema = 1
	// DefaultReleaseBaseURL is the GitHub Releases "latest" download base.
	DefaultReleaseBaseURL = "https://github.com/bestusecase/rpg-godot/releases/latest/download"

	updateDirName  = ".rpg-update"
	manifestLimit  = 1 << 20
	signatureLimit = 64 << 10
)

var (
	// ErrManifest reports a manifest that failed signature, schema, or
	// version-consistency checks.
	ErrManifest = errors.New("release manifest rejected")
	// ErrIncompatible reports a release that this launcher/platform cannot use.
	ErrIncompatible = errors.New("release is incompatible with this launcher")
	// ErrNotNewer reports a release older than the installed launcher.
	ErrNotNewer = errors.New("release version is not newer")
	// ErrIntegrity reports a size or SHA-256 mismatch.
	ErrIntegrity = errors.New("artifact integrity check failed")
	// ErrDownload reports a missing response or an interrupted transfer.
	ErrDownload = errors.New("download failed")
	// ErrNoPrevious reports rollback without a retained earlier build.
	ErrNoPrevious = errors.New("no previous installation to roll back to")
	// ErrInstallDir reports an unusable install/entry layout.
	ErrInstallDir = errors.New("invalid install directory")
)

// Config controls discovery, verification, and installation.
type Config struct {
	// ReleaseBaseURL is the directory holding release-manifest.json, its
	// detached signature, and the artifacts. Defaults to
	// DefaultReleaseBaseURL.
	ReleaseBaseURL string
	// InstallDir is the managed installation root. Defaults to the directory
	// containing Executable.
	InstallDir string
	// Executable is the launcher file that an update replaces. Defaults to the
	// running executable.
	Executable string
	// CurrentVersion is the running launcher version (app.Version).
	CurrentVersion string
	// GOOS and GOARCH select the launcher/client artifact. Defaults to the
	// build target.
	GOOS   string
	GOARCH string
	// Protocol and ContentSchema are the versions this launcher supports.
	// Zero selects the defaults.
	Protocol      int
	ContentSchema int
	// RequiredProtocol and RequiredContentSchema override the release contract
	// compared before an install. The compatibility UX sets them to the
	// server's required versions so a launcher that predates a protocol bump
	// can still install the newer signed bridge release. Zero keeps the
	// launcher's own Protocol/ContentSchema.
	RequiredProtocol      int
	RequiredContentSchema int
	// TrustedKeys defaults to release.DefaultTrustedKeys.
	TrustedKeys []release.TrustedKey
	// PublicKey is an explicit ed25519 public key (PEM or base64) for local
	// development and tests. When set it replaces TrustedKeys and borrows the
	// key id from the detached signature. Production never sets it.
	PublicKey string
	// Client defaults to an HTTP client suitable for large downloads.
	Client *http.Client
	// Progress receives download/verify/install progress. Defaults to discard.
	Progress io.Writer
	// WithClient also downloads and installs the matching game client.
	WithClient bool
	// RememberEndpoints stores the verified manifest and signature under
	// <install>/.rpg-update/verified after every accepted check or install, so a
	// later failed check can still use the last verified endpoints (LoadCached).
	// Only the launcher window sets it; CLI checks leave the install untouched.
	RememberEndpoints bool
	// CheckOnly discovers and verifies the manifest but does not download or
	// install artifacts.
	CheckOnly bool
}

// Result reports what an update or rollback did.
type Result struct {
	// UpToDate is true when the latest release is not newer.
	UpToDate bool
	// Available is true when CheckOnly found a newer usable release.
	Available bool
	// Version is the release/launcher version acted on.
	Version string
	// CurrentVersion is the version that was installed before the action.
	CurrentVersion string
	// PreviousVersion is the retained build after an install or rollback.
	PreviousVersion string
	Tag             string
	InstallDir      string
	// Pending is true when a Windows helper will finish the replacement after
	// the launcher exits.
	Pending bool
	// ClientPath is the installed game client, when WithClient was set.
	ClientPath string
	// ClientCurrent reports whether the installed client matches the signed
	// release artifact. ClientInstalled reports whether any client component is
	// recorded, even if stale or missing on disk.
	ClientCurrent   bool
	ClientInstalled bool
	// Endpoints are the signed portal and game addresses from the manifest.
	Endpoints release.Endpoints
	// LauncherNewer is true when the signed launcher is newer than the running
	// one. LauncherStaged is true when that launcher is already on disk (or
	// pending a swap) and only needs a restart. LauncherRequired is true when
	// the running launcher is below the release's minimum launcher, so the
	// restart cannot be put off. Installed is true when this call changed files.
	LauncherNewer    bool
	LauncherStaged   bool
	LauncherRequired bool
	Installed        bool
}

type candidate struct {
	verified       release.Verified
	manifestBytes  []byte
	signatureBytes []byte
	manifestSHA256 string
	baseURL        *url.URL
	launcher       release.Artifact
	client         *release.Artifact
}

// Check discovers the latest release and verifies its signature, version, and
// compatibility without downloading artifacts.
func Check(ctx context.Context, config Config) (Result, error) {
	config.CheckOnly = true
	return Update(ctx, config)
}

// Update discovers a signed release, downloads and verifies the selected
// artifacts, and installs them atomically. Verification always completes
// before the install pointer or any entry file changes.
func Update(ctx context.Context, config Config) (Result, error) {
	if err := config.normalize(); err != nil {
		return Result{}, err
	}
	candidate, err := config.discover(ctx)
	if err != nil {
		return Result{}, err
	}
	upToDate, err := config.checkManifest(candidate.verified.Manifest)
	if err != nil {
		return Result{}, err
	}
	manifest := candidate.verified.Manifest
	if config.RememberEndpoints {
		if err := saveVerified(config.InstallDir, candidate); err != nil {
			progressf(config.Progress, "update: could not remember the verified endpoints: %v\n", err)
		}
	}
	clientCurrent, clientInstalled, clientPath := true, false, ""
	if config.WithClient && candidate.client != nil {
		clientCurrent, clientInstalled, clientPath = config.clientArtifactCurrent(*candidate.client)
	}
	launcherNewer := !upToDate
	launcherStaged, swapPending := false, false
	if launcherNewer {
		launcherStaged, swapPending = config.launcherStaged(candidate)
	}
	launcherRequired := launcherNewer && config.launcherRequired(manifest)
	describe := func(result Result) Result {
		result.LauncherNewer = launcherNewer
		result.LauncherStaged = launcherStaged
		result.LauncherRequired = launcherRequired
		return result
	}
	if launcherStaged && clientCurrent {
		progressf(config.Progress, "update: launcher %s is already installed; restart the launcher to use it\n",
			manifest.Launcher.Version)
		return describe(Result{
			Version:         manifest.Launcher.Version,
			CurrentVersion:  config.CurrentVersion,
			Tag:             manifest.Tag,
			InstallDir:      config.InstallDir,
			ClientPath:      clientPath,
			ClientCurrent:   clientCurrent,
			ClientInstalled: clientInstalled,
			Endpoints:       manifest.Endpoints,
			Pending:         swapPending,
		}), nil
	}
	if upToDate && clientCurrent {
		progressf(config.Progress, "update: launcher %s and client are up to date (latest %s)\n",
			config.CurrentVersion, manifest.Launcher.Version)
		return describe(Result{
			UpToDate:        true,
			Version:         manifest.Launcher.Version,
			CurrentVersion:  config.CurrentVersion,
			Tag:             manifest.Tag,
			InstallDir:      config.InstallDir,
			ClientPath:      clientPath,
			ClientCurrent:   clientCurrent,
			ClientInstalled: clientInstalled,
			Endpoints:       manifest.Endpoints,
		}), nil
	}
	if config.CheckOnly {
		progressf(config.Progress, "update: update available: %s -> %s (tag %s); run 'player-launcher update' to install\n",
			config.CurrentVersion, manifest.Launcher.Version, manifest.Tag)
		return describe(Result{
			Available:       true,
			Version:         manifest.Launcher.Version,
			CurrentVersion:  config.CurrentVersion,
			Tag:             manifest.Tag,
			InstallDir:      config.InstallDir,
			ClientPath:      clientPath,
			ClientCurrent:   clientCurrent,
			ClientInstalled: clientInstalled,
			Endpoints:       manifest.Endpoints,
		}), nil
	}
	result, err := config.install(ctx, candidate, launcherStaged)
	if err != nil {
		return Result{}, err
	}
	// A successful install puts the newer launcher on disk (or pending a swap).
	launcherStaged = launcherNewer
	return describe(result), nil
}

// Rollback restores the retained previous build after verifying its recorded
// hashes. It never touches the network.
func Rollback(config Config) (Result, error) {
	if err := config.normalize(); err != nil {
		return Result{}, err
	}
	root := config.InstallDir
	cancelPendingSwap(root)
	state, err := loadState(root)
	if err != nil {
		return Result{}, err
	}
	if state.Previous == nil {
		return Result{}, ErrNoPrevious
	}
	if err := config.verifyRecord(root, *state.Previous); err != nil {
		return Result{}, fmt.Errorf("%w: retained build failed verification: %v", ErrIntegrity, err)
	}

	swapper := &swapper{root: root}
	for _, component := range state.Previous.Components {
		if err := swapper.replace(component); err != nil {
			return Result{}, fmt.Errorf("rollback: %w", err)
		}
	}
	newState := State{
		Schema:   StateSchema,
		Current:  state.Previous,
		Previous: state.Current,
		Pending:  len(swapper.ops) > 0,
	}
	if err := writeState(root, newState); err != nil {
		return Result{}, fmt.Errorf("record rollback: %w", err)
	}
	if err := swapper.finish(true, config.Progress); err != nil {
		return Result{}, fmt.Errorf("finish rollback: %w", err)
	}
	pruneReleases(root, newState)

	currentVersion := ""
	if state.Current != nil {
		currentVersion = state.Current.Version
	}
	progressf(config.Progress, "rollback: restored launcher %s (replaced %s)\n",
		state.Previous.Version, currentVersion)
	return Result{
		Version:         state.Previous.Version,
		CurrentVersion:  currentVersion,
		PreviousVersion: currentVersion,
		Tag:             state.Previous.Tag,
		InstallDir:      root,
		Pending:         newState.Pending,
	}, nil
}

func (c *Config) normalize() error {
	if c.GOOS == "" {
		c.GOOS = runtime.GOOS
	}
	if c.GOARCH == "" {
		c.GOARCH = runtime.GOARCH
	}
	if c.Protocol == 0 {
		c.Protocol = DefaultProtocol
	}
	if c.ContentSchema == 0 {
		c.ContentSchema = DefaultContentSchema
	}
	if c.TrustedKeys == nil {
		c.TrustedKeys = release.DefaultTrustedKeys
	}
	if c.Client == nil {
		c.Client = defaultHTTPClient()
	}
	if c.Progress == nil {
		c.Progress = io.Discard
	}
	if strings.TrimSpace(c.ReleaseBaseURL) == "" {
		c.ReleaseBaseURL = DefaultReleaseBaseURL
	}
	if strings.TrimSpace(c.CurrentVersion) == "" {
		return errors.New("update: current launcher version is required")
	}
	if c.Executable == "" {
		executable, err := os.Executable()
		if err != nil {
			return fmt.Errorf("%w: locate running launcher: %v", ErrInstallDir, err)
		}
		c.Executable = executable
	}
	executable, err := filepath.Abs(c.Executable)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInstallDir, err)
	}
	c.Executable = executable
	if c.InstallDir == "" {
		c.InstallDir = filepath.Dir(c.Executable)
	}
	installDir, err := filepath.Abs(c.InstallDir)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInstallDir, err)
	}
	c.InstallDir = installDir
	if _, err := relativeToRoot(c.InstallDir, c.Executable); err != nil {
		return fmt.Errorf("%w: %v", ErrInstallDir, err)
	}
	return nil
}

func (c *Config) discover(ctx context.Context) (*candidate, error) {
	base, err := parseBaseURL(c.ReleaseBaseURL)
	if err != nil {
		return nil, err
	}
	manifestURL := joinURL(base, release.ManifestFileName)
	signatureURL := joinURL(base, release.SignatureFileName)
	progressf(c.Progress, "update: fetching %s\n", manifestURL)

	manifestBytes, err := fetchBytes(ctx, c.Client, manifestURL, manifestLimit)
	if err != nil {
		return nil, fmt.Errorf("%w: manifest: %v", ErrDownload, err)
	}
	signatureBytes, err := fetchBytes(ctx, c.Client, signatureURL, signatureLimit)
	if err != nil {
		return nil, fmt.Errorf("%w: signature: %v", ErrDownload, err)
	}
	progressf(c.Progress, "update: verifying release signature\n")
	keys, err := c.verificationKeys(signatureBytes)
	if err != nil {
		return nil, err
	}
	verified, err := release.Verify(manifestBytes, signatureBytes, keys)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrManifest, err)
	}
	manifest := verified.Manifest
	launcher, err := selectArtifact(manifest, "launcher", c.GOOS, c.GOARCH)
	if err != nil {
		return nil, err
	}
	candidate := &candidate{
		verified:       verified,
		manifestBytes:  manifestBytes,
		signatureBytes: signatureBytes,
		manifestSHA256: sha256Hex(manifestBytes),
		baseURL:        base,
		launcher:       launcher,
	}
	if c.WithClient {
		client, err := selectArtifact(manifest, "client", c.GOOS, c.GOARCH)
		if err != nil {
			return nil, err
		}
		candidate.client = &client
	}
	progressf(c.Progress, "update: release %s launcher %s signature verified (key %s)\n",
		manifest.Tag, manifest.Launcher.Version, verified.KeyID)
	return candidate, nil
}

func (c *Config) verificationKeys(signatureBytes []byte) ([]release.TrustedKey, error) {
	if strings.TrimSpace(c.PublicKey) == "" {
		return c.TrustedKeys, nil
	}
	signature, err := release.ParseSignature(signatureBytes)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrManifest, err)
	}
	parsed, err := release.ParsePublicKey([]byte(c.PublicKey))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrManifest, err)
	}
	return []release.TrustedKey{{
		ID:        signature.KeyID,
		PublicKey: release.PublicKeyBase64(parsed),
	}}, nil
}

// clientArtifactCurrent reports whether the recorded client component still
// matches the signed release artifact. A missing state record, missing file, or
// any hash/size mismatch makes the client stale even when the launcher version
// is current; this is the bug that previously skipped client installs.
func (c *Config) clientArtifactCurrent(artifact release.Artifact) (bool, bool, string) {
	state, err := loadState(c.InstallDir)
	if err != nil || state.Current == nil {
		return false, false, ""
	}
	for _, component := range state.Current.Components {
		if component.Kind != "client" {
			continue
		}
		path, err := safeJoin(c.InstallDir, component.Entry)
		if err != nil {
			return false, true, ""
		}
		info, err := os.Stat(path)
		if err != nil {
			return false, true, path
		}
		digest, err := release.SHA256File(path)
		if err != nil {
			return false, true, path
		}
		current := component.SHA256 == artifact.SHA256 &&
			info.Size() == artifact.Size &&
			digest == artifact.SHA256
		return current, true, path
	}
	return false, false, ""
}

// launcherRequired reports whether the running launcher is below the minimum
// the release supports, which makes the restart non-optional.
func (c *Config) launcherRequired(manifest release.Manifest) bool {
	for _, minimum := range []string{manifest.Compatibility.MinLauncher, manifest.Launcher.MinVersion} {
		if comparison, err := compareVersions(c.CurrentVersion, minimum); err == nil && comparison < 0 {
			return true
		}
	}
	return false
}

// launcherStaged reports whether this exact signed launcher is already
// installed (or pending a swap), so the running process only needs a restart.
// pending is true when a Windows helper still has to swap the file in.
func (c *Config) launcherStaged(candidate *candidate) (staged, pending bool) {
	state, err := loadState(c.InstallDir)
	if err != nil || state.Current == nil {
		return false, false
	}
	current := state.Current
	if current.Version != candidate.verified.Manifest.Launcher.Version ||
		current.ManifestSHA256 != candidate.manifestSHA256 {
		return false, false
	}
	if state.Pending {
		return true, true
	}
	for _, component := range current.Components {
		if component.Kind != "launcher" {
			continue
		}
		path, err := safeJoin(c.InstallDir, component.Entry)
		if err != nil {
			return false, false
		}
		digest, err := release.SHA256File(path)
		return err == nil && digest == candidate.launcher.SHA256, false
	}
	return false, false
}

func (c *Config) checkManifest(manifest release.Manifest) (bool, error) {
	if manifest.Tag != "v"+manifest.Version {
		return false, fmt.Errorf("%w: tag %q does not match version %q", ErrManifest, manifest.Tag, manifest.Version)
	}
	if manifest.Launcher.Version != manifest.Version {
		return false, fmt.Errorf("%w: launcher version %q does not match release version %q",
			ErrManifest, manifest.Launcher.Version, manifest.Version)
	}
	target := manifest.Launcher.Version
	comparison, err := compareVersions(target, c.CurrentVersion)
	if err != nil {
		return false, fmt.Errorf("%w: %v", ErrManifest, err)
	}
	if comparison < 0 {
		return false, fmt.Errorf("%w: release %s is older than installed %s; refusing to downgrade",
			ErrNotNewer, target, c.CurrentVersion)
	}
	if comparison == 0 {
		return true, nil
	}
	if minimum, err := compareVersions(target, manifest.Compatibility.MinLauncher); err != nil {
		return false, fmt.Errorf("%w: %v", ErrIncompatible, err)
	} else if minimum < 0 {
		return false, fmt.Errorf("%w: release launcher %s is below its own min_launcher %s",
			ErrIncompatible, target, manifest.Compatibility.MinLauncher)
	}
	if minimum, err := compareVersions(target, manifest.Launcher.MinVersion); err != nil {
		return false, fmt.Errorf("%w: %v", ErrIncompatible, err)
	} else if minimum < 0 {
		return false, fmt.Errorf("%w: release launcher %s is below its own minimum %s",
			ErrIncompatible, target, manifest.Launcher.MinVersion)
	}
	requiredProtocol := c.Protocol
	if c.RequiredProtocol > 0 {
		requiredProtocol = c.RequiredProtocol
	}
	requiredContentSchema := c.ContentSchema
	if c.RequiredContentSchema > 0 {
		requiredContentSchema = c.RequiredContentSchema
	}
	if manifest.Compatibility.Protocol != requiredProtocol {
		return false, fmt.Errorf("%w: release protocol %d, required %d",
			ErrIncompatible, manifest.Compatibility.Protocol, requiredProtocol)
	}
	if manifest.Compatibility.ContentSchema != requiredContentSchema {
		return false, fmt.Errorf("%w: release content schema %d, required %d",
			ErrIncompatible, manifest.Compatibility.ContentSchema, requiredContentSchema)
	}
	return false, nil
}

func (c *Config) install(ctx context.Context, candidate *candidate, launcherStaged bool) (Result, error) {
	root := c.InstallDir
	updateRoot := filepath.Join(root, updateDirName)
	releasesRoot := filepath.Join(updateRoot, "releases")
	stagingRoot := filepath.Join(updateRoot, "staging")
	if err := os.MkdirAll(releasesRoot, 0o755); err != nil {
		return Result{}, fmt.Errorf("create release directory: %w", err)
	}
	if err := os.MkdirAll(stagingRoot, 0o755); err != nil {
		return Result{}, fmt.Errorf("create staging directory: %w", err)
	}
	staging, err := os.MkdirTemp(stagingRoot, "update-")
	if err != nil {
		return Result{}, fmt.Errorf("create staging directory: %w", err)
	}
	defer os.RemoveAll(staging)

	if err := os.WriteFile(filepath.Join(staging, release.ManifestFileName), candidate.manifestBytes, 0o644); err != nil {
		return Result{}, fmt.Errorf("stage manifest: %w", err)
	}
	if err := os.WriteFile(filepath.Join(staging, release.SignatureFileName), candidate.signatureBytes, 0o644); err != nil {
		return Result{}, fmt.Errorf("stage signature: %w", err)
	}

	artifacts := []struct {
		kind     string
		artifact release.Artifact
	}{{"launcher", candidate.launcher}}
	if candidate.client != nil {
		artifacts = append(artifacts, struct {
			kind     string
			artifact release.Artifact
		}{"client", *candidate.client})
	}
	for _, entry := range artifacts {
		destination := filepath.Join(staging, entry.artifact.Name)
		progressf(c.Progress, "update: downloading %s (%s)\n", entry.artifact.Name, formatBytes(entry.artifact.Size))
		if err := downloadArtifact(ctx, c.Client, candidate.baseURL, entry.artifact, destination, c.Progress); err != nil {
			return Result{}, err
		}
		if err := release.VerifyArtifact(entry.artifact, staging); err != nil {
			return Result{}, fmt.Errorf("%w: %v", ErrIntegrity, err)
		}
		progressf(c.Progress, "update: verified %s size=%d sha256=%s\n",
			entry.artifact.Name, entry.artifact.Size, shortDigest(entry.artifact.SHA256))
	}

	// Re-verify the staged copies, not just the in-memory response, so the
	// bytes that are about to be installed are the bytes that were signed.
	stagedManifest, err := os.ReadFile(filepath.Join(staging, release.ManifestFileName))
	if err != nil {
		return Result{}, fmt.Errorf("read staged manifest: %w", err)
	}
	stagedSignature, err := os.ReadFile(filepath.Join(staging, release.SignatureFileName))
	if err != nil {
		return Result{}, fmt.Errorf("read staged signature: %w", err)
	}
	stagedKeys, err := c.verificationKeys(stagedSignature)
	if err != nil {
		return Result{}, err
	}
	reverified, err := release.Verify(stagedManifest, stagedSignature, stagedKeys)
	if err != nil {
		return Result{}, fmt.Errorf("%w: staged manifest: %v", ErrManifest, err)
	}
	if reverified.Manifest.Tag != candidate.verified.Manifest.Tag ||
		sha256Hex(stagedManifest) != candidate.manifestSHA256 {
		return Result{}, fmt.Errorf("%w: staged manifest changed during download", ErrManifest)
	}

	versionDir, err := publishVersionDir(releasesRoot, candidate, staging)
	if err != nil {
		return Result{}, err
	}
	oldState, err := loadState(root)
	if err != nil {
		return Result{}, err
	}
	previous := oldState.Previous
	if !launcherStaged {
		// A launcher that is already staged is the build to roll back from, not
		// to retain; snapshotting it would replace the real previous build.
		previous, err = c.snapshotPrevious(root, oldState, candidate.client)
		if err != nil {
			return Result{}, err
		}
	}
	current, err := c.buildRecord(root, versionDir, candidate)
	if err != nil {
		return Result{}, err
	}

	swapper := &swapper{root: root}
	for _, component := range current.Components {
		if err := swapper.replace(component); err != nil {
			c.restoreRecord(root, previous)
			return Result{}, fmt.Errorf("install: %w", err)
		}
	}
	newState := State{
		Schema:   StateSchema,
		Current:  &current,
		Previous: previous,
		Pending:  len(swapper.ops) > 0,
	}
	if err := writeState(root, newState); err != nil {
		c.restoreRecord(root, previous)
		_ = writeState(root, oldState)
		return Result{}, fmt.Errorf("record install: %w", err)
	}
	if err := swapper.finish(true, c.Progress); err != nil {
		c.restoreRecord(root, previous)
		_ = writeState(root, oldState)
		return Result{}, err
	}
	pruneReleases(root, newState)

	previousVersion := ""
	if previous != nil {
		previousVersion = previous.Version
	}
	result := Result{
		Version:         current.Version,
		CurrentVersion:  c.CurrentVersion,
		PreviousVersion: previousVersion,
		Tag:             current.Tag,
		InstallDir:      root,
		Pending:         newState.Pending,
		Installed:       true,
		ClientCurrent:   true,
		Endpoints:       candidate.verified.Manifest.Endpoints,
	}
	if candidate.client != nil {
		result.ClientPath = filepath.Join(root, candidate.client.Name)
		result.ClientInstalled = true
	}
	if newState.Pending {
		progressf(c.Progress, "update: staged launcher %s; it will replace the running launcher when this process exits\n", current.Version)
	} else {
		progressf(c.Progress, "update: installed launcher %s (previous %s retained); restart the launcher to use it\n",
			current.Version, displayVersion(previousVersion))
	}
	return result, nil
}

func publishVersionDir(releasesRoot string, candidate *candidate, staging string) (string, error) {
	name := fmt.Sprintf("%s-%s-%d",
		sanitizeVersion(candidate.verified.Manifest.Launcher.Version),
		candidate.manifestSHA256[:8],
		time.Now().UTC().UnixNano())
	directory := filepath.Join(releasesRoot, name)
	if err := os.Rename(staging, directory); err != nil {
		return "", fmt.Errorf("publish release directory: %w", err)
	}
	return directory, nil
}

func (c *Config) buildRecord(root, versionDir string, candidate *candidate) (Record, error) {
	relativeDir, err := relativeToRoot(root, versionDir)
	if err != nil {
		return Record{}, fmt.Errorf("%w: %v", ErrInstallDir, err)
	}
	manifestPath := filepath.Join(versionDir, release.ManifestFileName)
	signaturePath := filepath.Join(versionDir, release.SignatureFileName)
	relativeManifest, err := relativeToRoot(root, manifestPath)
	if err != nil {
		return Record{}, err
	}
	relativeSignature, err := relativeToRoot(root, signaturePath)
	if err != nil {
		return Record{}, err
	}
	record := Record{
		Version:        candidate.verified.Manifest.Launcher.Version,
		Tag:            candidate.verified.Manifest.Tag,
		ManifestSHA256: candidate.manifestSHA256,
		InstalledAt:    time.Now().UTC().Format(time.RFC3339),
		Directory:      relativeDir,
		Manifest:       relativeManifest,
		Signature:      relativeSignature,
	}
	appendComponent := func(kind string, artifact release.Artifact, entry string) error {
		relativeEntry, err := relativeToRoot(root, entry)
		if err != nil {
			return fmt.Errorf("%w: %v", ErrInstallDir, err)
		}
		relativeBackup, err := relativeToRoot(root, filepath.Join(versionDir, artifact.Name))
		if err != nil {
			return err
		}
		record.Components = append(record.Components, ComponentRecord{
			Kind:   kind,
			Name:   artifact.Name,
			SHA256: artifact.SHA256,
			Size:   artifact.Size,
			Entry:  relativeEntry,
			Backup: relativeBackup,
		})
		return nil
	}
	if err := appendComponent("launcher", candidate.launcher, c.Executable); err != nil {
		return Record{}, err
	}
	if candidate.client != nil {
		if err := appendComponent("client", *candidate.client, filepath.Join(root, candidate.client.Name)); err != nil {
			return Record{}, err
		}
	}
	return record, nil
}

// snapshotPrevious retains the build that is running before an install. A
// fresh copy is taken from the entry files so rollback restores exactly what
// the player had, even when the previous state file is missing or stale.
func (c *Config) snapshotPrevious(root string, state State, client *release.Artifact) (*Record, error) {
	type entry struct {
		kind string
		name string
		path string
	}
	entries := make([]entry, 0, 2)
	addEntry := func(kind, path string) {
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() {
			return
		}
		for _, existing := range entries {
			if existing.path == path {
				return
			}
		}
		entries = append(entries, entry{kind: kind, name: filepath.Base(path), path: path})
	}
	addEntry("launcher", c.Executable)
	if state.Current != nil {
		for _, component := range state.Current.Components {
			if component.Kind != "client" {
				continue
			}
			path, err := safeJoin(root, component.Entry)
			if err == nil {
				addEntry("client", path)
			}
		}
	}
	if client != nil {
		addEntry("client", filepath.Join(root, client.Name))
	}
	if len(entries) == 0 {
		return nil, nil
	}

	name := fmt.Sprintf("previous-%d", time.Now().UTC().UnixNano())
	directory := filepath.Join(root, updateDirName, "releases", name)
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return nil, fmt.Errorf("create previous release directory: %w", err)
	}
	relativeDir, err := relativeToRoot(root, directory)
	if err != nil {
		return nil, err
	}
	version := c.CurrentVersion
	if state.Current != nil && state.Current.Version != "" {
		version = state.Current.Version
	}
	record := Record{
		Version:     version,
		InstalledAt: time.Now().UTC().Format(time.RFC3339),
		Directory:   relativeDir,
	}
	for _, item := range entries {
		backupPath := filepath.Join(directory, item.name)
		if err := copyFile(item.path, backupPath, 0o755); err != nil {
			os.RemoveAll(directory)
			return nil, fmt.Errorf("retain previous %s: %w", item.kind, err)
		}
		// Keep a stable, human-runnable copy too. If the new build cannot
		// start at all, the player can run this file and then `rollback`.
		recoveryPath := filepath.Join(root, updateDirName, "recovery", item.name)
		if err := copyFile(item.path, recoveryPath, 0o755); err != nil {
			os.RemoveAll(directory)
			return nil, fmt.Errorf("write recovery %s: %w", item.kind, err)
		}
		info, err := os.Stat(backupPath)
		if err != nil {
			os.RemoveAll(directory)
			return nil, fmt.Errorf("retain previous %s: %w", item.kind, err)
		}
		digest, err := release.SHA256File(backupPath)
		if err != nil {
			os.RemoveAll(directory)
			return nil, fmt.Errorf("retain previous %s: %w", item.kind, err)
		}
		relativeEntry, err := relativeToRoot(root, item.path)
		if err != nil {
			os.RemoveAll(directory)
			return nil, fmt.Errorf("%w: %v", ErrInstallDir, err)
		}
		relativeBackup, err := relativeToRoot(root, backupPath)
		if err != nil {
			os.RemoveAll(directory)
			return nil, err
		}
		record.Components = append(record.Components, ComponentRecord{
			Kind:   item.kind,
			Name:   item.name,
			SHA256: digest,
			Size:   info.Size(),
			Entry:  relativeEntry,
			Backup: relativeBackup,
		})
	}
	return &record, nil
}

func (c *Config) verifyRecord(root string, record Record) error {
	if len(record.Components) == 0 {
		return errors.New("record has no components")
	}
	if record.Directory != "" {
		directory, err := safeJoin(root, record.Directory)
		if err != nil {
			return err
		}
		info, err := os.Stat(directory)
		if err != nil {
			return err
		}
		if !info.IsDir() {
			return fmt.Errorf("%s is not a directory", directory)
		}
	}
	for _, component := range record.Components {
		path, err := safeJoin(root, component.Backup)
		if err != nil {
			return err
		}
		info, err := os.Stat(path)
		if err != nil {
			return fmt.Errorf("%s: %w", component.Name, err)
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%s is not a regular file", component.Name)
		}
		if info.Size() != component.Size {
			return fmt.Errorf("%s size is %d, recorded %d", component.Name, info.Size(), component.Size)
		}
		digest, err := release.SHA256File(path)
		if err != nil {
			return err
		}
		if digest != component.SHA256 {
			return fmt.Errorf("%s SHA-256 is %s, recorded %s", component.Name, digest, component.SHA256)
		}
		if component.Entry != "" {
			if _, err := safeJoin(root, component.Entry); err != nil {
				return err
			}
		}
	}
	if record.ManifestSHA256 != "" && record.Manifest != "" {
		manifestPath, err := safeJoin(root, record.Manifest)
		if err != nil {
			return err
		}
		manifestBytes, err := os.ReadFile(manifestPath)
		if err != nil {
			return err
		}
		if sha256Hex(manifestBytes) != record.ManifestSHA256 {
			return errors.New("retained manifest SHA-256 does not match install state")
		}
		if record.Signature != "" {
			signaturePath, err := safeJoin(root, record.Signature)
			if err != nil {
				return err
			}
			signatureBytes, err := os.ReadFile(signaturePath)
			if err != nil {
				return err
			}
			keys, err := c.verificationKeys(signatureBytes)
			if err != nil {
				return err
			}
			if len(keys) > 0 {
				if _, err := release.Verify(manifestBytes, signatureBytes, keys); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (c *Config) restoreRecord(root string, record *Record) {
	if record == nil {
		return
	}
	for _, component := range record.Components {
		source, err := safeJoin(root, component.Backup)
		if err != nil {
			continue
		}
		target, err := safeJoin(root, component.Entry)
		if err != nil {
			continue
		}
		_ = replaceFileAtomic(source, target)
	}
}

func selectArtifact(manifest release.Manifest, kind, goos, goarch string) (release.Artifact, error) {
	for _, artifact := range manifest.Artifacts {
		if artifact.Kind == kind && artifact.Platform == goos && artifact.Arch == goarch {
			return artifact, nil
		}
	}
	return release.Artifact{}, fmt.Errorf("%w: release %s has no %s artifact for %s/%s",
		ErrIncompatible, manifest.Tag, kind, goos, goarch)
}

func pruneReleases(root string, state State) {
	releasesRoot := filepath.Join(root, updateDirName, "releases")
	keep := map[string]bool{}
	for _, record := range []*Record{state.Current, state.Previous} {
		if record == nil || record.Directory == "" {
			continue
		}
		keep[filepath.Base(record.Directory)] = true
	}
	entries, err := os.ReadDir(releasesRoot)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if keep[entry.Name()] {
			continue
		}
		_ = os.RemoveAll(filepath.Join(releasesRoot, entry.Name()))
	}
}

func defaultHTTPClient() *http.Client {
	transport := &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		DialContext:           (&net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
		TLSHandshakeTimeout:   15 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second,
	}
	return &http.Client{Transport: transport}
}

func parseBaseURL(raw string) (*url.URL, error) {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return nil, fmt.Errorf("%w: invalid release URL: %v", ErrDownload, err)
	}
	if parsed.Scheme == "" || parsed.Host == "" {
		return nil, fmt.Errorf("%w: release URL %q must be absolute", ErrDownload, raw)
	}
	if parsed.RawQuery != "" || parsed.Fragment != "" || parsed.User != nil {
		return nil, fmt.Errorf("%w: release URL %q must not carry a query, fragment, or user info", ErrDownload, raw)
	}
	if parsed.Scheme != "https" {
		if parsed.Scheme != "http" || !isLoopbackHost(parsed.Hostname()) {
			return nil, fmt.Errorf("%w: release URL must use https (plain http is allowed only for loopback)", ErrDownload)
		}
	}
	return parsed, nil
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	address := net.ParseIP(host)
	return address != nil && address.IsLoopback()
}

func joinURL(base *url.URL, name string) string {
	copy := *base
	copy.Path = strings.TrimRight(copy.Path, "/") + "/" + name
	return copy.String()
}

func fetchBytes(ctx context.Context, client *http.Client, address string, limit int64) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET %s: %s", address, response.Status)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, limit+1))
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", address, err)
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("%s is larger than the %d-byte limit", address, limit)
	}
	return data, nil
}

func downloadArtifact(ctx context.Context, client *http.Client, base *url.URL, artifact release.Artifact, destination string, progress io.Writer) error {
	address := joinURL(base, artifact.Name)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrDownload, err)
	}
	response, err := client.Do(request)
	if err != nil {
		return fmt.Errorf("%w: %s: %v", ErrDownload, artifact.Name, err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("%w: GET %s: %s", ErrDownload, address, response.Status)
	}
	if response.ContentLength >= 0 && response.ContentLength != artifact.Size {
		return fmt.Errorf("%w: %s Content-Length is %d, manifest says %d",
			ErrIntegrity, artifact.Name, response.ContentLength, artifact.Size)
	}

	file, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return fmt.Errorf("create %s: %w", destination, err)
	}
	hasher := sha256.New()
	tracker := &progressReader{
		reader: io.LimitReader(response.Body, artifact.Size+1),
		total:  artifact.Size,
		name:   artifact.Name,
		output: progress,
	}
	written, copyErr := io.Copy(io.MultiWriter(file, hasher), tracker)
	closeErr := file.Close()
	if copyErr != nil {
		_ = os.Remove(destination)
		return fmt.Errorf("%w: %s interrupted after %d of %d bytes: %v",
			ErrDownload, artifact.Name, written, artifact.Size, copyErr)
	}
	if closeErr != nil {
		_ = os.Remove(destination)
		return fmt.Errorf("%w: %s: %v", ErrDownload, artifact.Name, closeErr)
	}
	if written != artifact.Size {
		_ = os.Remove(destination)
		return fmt.Errorf("%w: %s has %d bytes, manifest says %d",
			ErrIntegrity, artifact.Name, written, artifact.Size)
	}
	digest := hex.EncodeToString(hasher.Sum(nil))
	if digest != artifact.SHA256 {
		_ = os.Remove(destination)
		return fmt.Errorf("%w: %s SHA-256 is %s, manifest says %s",
			ErrIntegrity, artifact.Name, digest, artifact.SHA256)
	}
	return nil
}

type progressReader struct {
	reader   io.Reader
	total    int64
	read     int64
	lastStep int
	name     string
	output   io.Writer
}

func (p *progressReader) Read(buffer []byte) (int, error) {
	count, err := p.reader.Read(buffer)
	p.read += int64(count)
	if p.total > 0 && p.output != nil {
		step := int(p.read * 10 / p.total)
		if step > 10 {
			step = 10
		}
		if step > p.lastStep {
			p.lastStep = step
			progressf(p.output, "update: download %s: %d%% (%s/%s)\n",
				p.name, step*10, formatBytes(p.read), formatBytes(p.total))
		}
	}
	return count, err
}

func progressf(writer io.Writer, format string, arguments ...any) {
	if writer == nil {
		return
	}
	fmt.Fprintf(writer, format, arguments...)
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func shortDigest(digest string) string {
	if len(digest) > 12 {
		return digest[:12]
	}
	return digest
}

func formatBytes(size int64) string {
	const unit = 1024
	if size < unit {
		return fmt.Sprintf("%d B", size)
	}
	value := float64(size)
	for _, suffix := range []string{"KiB", "MiB", "GiB"} {
		value /= unit
		if value < unit {
			return fmt.Sprintf("%.1f %s", value, suffix)
		}
	}
	return fmt.Sprintf("%.1f TiB", value/unit)
}

func sanitizeVersion(value string) string {
	var builder strings.Builder
	for _, character := range value {
		switch {
		case character >= 'a' && character <= 'z',
			character >= 'A' && character <= 'Z',
			character >= '0' && character <= '9',
			character == '.', character == '-', character == '_':
			builder.WriteRune(character)
		default:
			builder.WriteRune('_')
		}
	}
	if builder.Len() == 0 {
		return "unknown"
	}
	return builder.String()
}

func displayVersion(value string) string {
	if value == "" {
		return "none"
	}
	return value
}

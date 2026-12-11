package update

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

const testKeyID = "self-update-test-key"

type fixture struct {
	dir            string
	manifest       release.Manifest
	manifestBytes  []byte
	signatureBytes []byte
	publicKey      ed25519.PublicKey
	launcherBytes  []byte
	clientBytes    []byte
	launcherName   string
	clientName     string
}

func platformNames() (string, string) {
	suffix := ""
	clientSuffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
		clientSuffix = ".exe"
	}
	arch := "amd64"
	if runtime.GOARCH == "arm64" {
		arch = "arm64"
	}
	clientArch := "x86_64"
	if runtime.GOARCH == "arm64" {
		clientArch = "aarch64"
	}
	return "RpgGodotLauncher-" + runtime.GOOS + "-" + arch + suffix,
		"RpgGodot-" + runtime.GOOS + "-" + clientArch + clientSuffix
}

func newFixture(t *testing.T, mutate func(*release.Manifest)) *fixture {
	t.Helper()
	directory := t.TempDir()
	launcherName, clientName := platformNames()
	launcherBytes := []byte("new-launcher-binary-" + strings.Repeat("x", 64))
	clientBytes := []byte("new-client-binary-" + strings.Repeat("y", 64))
	if err := os.WriteFile(filepath.Join(directory, launcherName), launcherBytes, 0o644); err != nil {
		t.Fatalf("write launcher: %v", err)
	}
	if err := os.WriteFile(filepath.Join(directory, clientName), clientBytes, 0o644); err != nil {
		t.Fatalf("write client: %v", err)
	}
	launcherDigest, err := release.SHA256File(filepath.Join(directory, launcherName))
	if err != nil {
		t.Fatalf("hash launcher: %v", err)
	}
	clientDigest, err := release.SHA256File(filepath.Join(directory, clientName))
	if err != nil {
		t.Fatalf("hash client: %v", err)
	}
	manifest := release.Manifest{
		Schema:     release.ManifestSchema,
		Tag:        "v0.2.0",
		Version:    "0.2.0",
		ReleasedAt: "2026-12-01T12:00:00Z",
		Game: release.GameInfo{
			Build: "0.2.0", Protocol: 1, ContentVersion: "1.8.0", ContentSchema: 1,
		},
		Launcher: release.LauncherInfo{Version: "0.2.0", MinVersion: "0.2.0"},
		Compatibility: release.Compatibility{
			MinLauncher: "0.2.0", Protocol: 1, ContentSchema: 1,
		},
		Endpoints: release.Endpoints{
			Portal: "https://portal.ravine.fun", Game: "wss://game.ravine.fun",
		},
		Artifacts: []release.Artifact{
			{
				Name: launcherName, Kind: "launcher", Platform: runtime.GOOS, Arch: runtime.GOARCH,
				Size: int64(len(launcherBytes)), SHA256: launcherDigest,
			},
			{
				Name: clientName, Kind: "client", Platform: runtime.GOOS, Arch: runtime.GOARCH,
				Size: int64(len(clientBytes)), SHA256: clientDigest,
			},
		},
		Signatures: []release.SignatureRef{{
			File: release.SignatureFileName, Algorithm: release.SignatureAlgorithm, KeyID: testKeyID,
		}},
		SignatureFile: release.SignatureFileName,
	}
	if mutate != nil {
		mutate(&manifest)
	}
	manifestBytes, err := release.EncodeManifest(manifest)
	if err != nil {
		t.Fatalf("encode manifest: %v", err)
	}
	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	_, signatureBytes, err := release.Sign(manifestBytes, privateKey, testKeyID)
	if err != nil {
		t.Fatalf("sign manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(directory, release.ManifestFileName), manifestBytes, 0o644); err != nil {
		t.Fatalf("write manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(directory, release.SignatureFileName), signatureBytes, 0o644); err != nil {
		t.Fatalf("write signature: %v", err)
	}
	return &fixture{
		dir:            directory,
		manifest:       manifest,
		manifestBytes:  manifestBytes,
		signatureBytes: signatureBytes,
		publicKey:      publicKey,
		launcherBytes:  launcherBytes,
		clientBytes:    clientBytes,
		launcherName:   launcherName,
		clientName:     clientName,
	}
}

func startReleaseServer(t *testing.T, directory string) (*httptest.Server, *http.Client) {
	t.Helper()
	server := httptest.NewTLSServer(http.FileServer(http.Dir(directory)))
	t.Cleanup(server.Close)
	return server, server.Client()
}

func testConfig(t *testing.T, server *httptest.Server, client *http.Client, installDir, executable string, progress *bytes.Buffer) Config {
	t.Helper()
	return Config{
		ReleaseBaseURL: server.URL,
		InstallDir:     installDir,
		Executable:     executable,
		CurrentVersion: "0.1.0",
		GOOS:           runtime.GOOS,
		GOARCH:         runtime.GOARCH,
		Protocol:       1,
		ContentSchema:  1,
		Client:         client,
		Progress:       progress,
	}
}

func trustedKeys(f *fixture) []release.TrustedKey {
	return []release.TrustedKey{{ID: testKeyID, PublicKey: release.PublicKeyBase64(f.publicKey)}}
}

func installLayout(t *testing.T, oldContent string) (installDir, executable string) {
	t.Helper()
	installDir = t.TempDir()
	executable = filepath.Join(installDir, "player-launcher")
	if err := os.WriteFile(executable, []byte(oldContent), 0o755); err != nil {
		t.Fatalf("write current launcher: %v", err)
	}
	return installDir, executable
}

func statePath(installDir string) string {
	return filepath.Join(installDir, updateDirName, stateFile)
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(raw)
}

func TestUpdateInstallsVerifiedLauncherOverTLS(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	var progress bytes.Buffer

	result, err := Update(context.Background(), func() Config {
		config := testConfig(t, server, client, installDir, executable, &progress)
		config.TrustedKeys = trustedKeys(fixture)
		return config
	}())
	if err != nil {
		t.Fatalf("Update() error = %v\nprogress:\n%s", err, progress.String())
	}
	if result.Version != "0.2.0" || result.PreviousVersion != "0.1.0" {
		t.Fatalf("result = %+v", result)
	}
	if got := readFile(t, executable); got != string(fixture.launcherBytes) {
		t.Fatalf("installed launcher = %q", got)
	}
	state, err := loadState(installDir)
	if err != nil {
		t.Fatalf("load state: %v", err)
	}
	if state.Current == nil || state.Current.Version != "0.2.0" {
		t.Fatalf("current = %+v", state.Current)
	}
	if state.Previous == nil || state.Previous.Version != "0.1.0" {
		t.Fatalf("previous = %+v", state.Previous)
	}
	previousBackup := filepath.Join(installDir, state.Previous.Components[0].Backup)
	if got := readFile(t, previousBackup); got != "old-launcher" {
		t.Fatalf("retained previous = %q", got)
	}
	recovery := filepath.Join(installDir, updateDirName, "recovery", filepath.Base(executable))
	if got := readFile(t, recovery); got != "old-launcher" {
		t.Fatalf("recovery copy = %q", got)
	}
	output := progress.String()
	for _, want := range []string{"fetching", "verifying", "downloading", "verified", "installed launcher 0.2.0", "previous 0.1.0 retained"} {
		if !strings.Contains(output, want) {
			t.Fatalf("progress is missing %q:\n%s", want, output)
		}
	}
	if strings.Contains(output, testKeyID) == false {
		t.Fatalf("progress does not name the verified key:\n%s", output)
	}
}

func TestUpdateRejectsSignatureFailure(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	var progress bytes.Buffer

	_, wrongPrivate, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate other key: %v", err)
	}
	wrongPublic := wrongPrivate.Public().(ed25519.PublicKey)
	config := testConfig(t, server, client, installDir, executable, &progress)
	config.TrustedKeys = []release.TrustedKey{{ID: testKeyID, PublicKey: release.PublicKeyBase64(wrongPublic)}}

	if _, err := Update(context.Background(), config); !errors.Is(err, ErrManifest) {
		t.Fatalf("Update() error = %v, want ErrManifest", err)
	}
	if got := readFile(t, executable); got != "old-launcher" {
		t.Fatalf("launcher changed to %q", got)
	}
	if _, err := os.Stat(statePath(installDir)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("install state exists after a rejected update: %v", err)
	}
}

func TestUpdateRejectsHashAndSizeFailures(t *testing.T) {
	cases := map[string][]byte{
		"hash": []byte(strings.Repeat("z", 64) + strings.Repeat("x", 64)),
		"size": []byte("short"),
	}
	for name, replacement := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newFixture(t, nil)
			if err := os.WriteFile(filepath.Join(fixture.dir, fixture.launcherName), replacement, 0o644); err != nil {
				t.Fatalf("tamper artifact: %v", err)
			}
			server, client := startReleaseServer(t, fixture.dir)
			installDir, executable := installLayout(t, "old-launcher")
			var progress bytes.Buffer
			config := testConfig(t, server, client, installDir, executable, &progress)
			config.TrustedKeys = trustedKeys(fixture)

			if _, err := Update(context.Background(), config); !errors.Is(err, ErrIntegrity) {
				t.Fatalf("Update() error = %v, want ErrIntegrity", err)
			}
			if got := readFile(t, executable); got != "old-launcher" {
				t.Fatalf("launcher changed to %q", got)
			}
			if _, err := os.Stat(statePath(installDir)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("install state exists after a rejected update: %v", err)
			}
		})
	}
}

func TestUpdateRejectsWrongVersions(t *testing.T) {
	t.Run("older release", func(t *testing.T) {
		fixture := newFixture(t, func(manifest *release.Manifest) {
			manifest.Tag = "v0.0.9"
			manifest.Version = "0.0.9"
			manifest.Game.Build = "0.0.9"
			manifest.Launcher.Version = "0.0.9"
			manifest.Launcher.MinVersion = "0.0.9"
			manifest.Compatibility.MinLauncher = "0.0.9"
		})
		server, client := startReleaseServer(t, fixture.dir)
		installDir, executable := installLayout(t, "old-launcher")
		config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
		config.TrustedKeys = trustedKeys(fixture)
		if _, err := Update(context.Background(), config); !errors.Is(err, ErrNotNewer) {
			t.Fatalf("Update() error = %v, want ErrNotNewer", err)
		}
		if got := readFile(t, executable); got != "old-launcher" {
			t.Fatalf("launcher changed to %q", got)
		}
	})

	t.Run("tag version mismatch", func(t *testing.T) {
		fixture := newFixture(t, func(manifest *release.Manifest) {
			manifest.Tag = "v0.2.1"
		})
		server, client := startReleaseServer(t, fixture.dir)
		installDir, executable := installLayout(t, "old-launcher")
		config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
		config.TrustedKeys = trustedKeys(fixture)
		if _, err := Update(context.Background(), config); !errors.Is(err, ErrManifest) {
			t.Fatalf("Update() error = %v, want ErrManifest", err)
		}
	})

	t.Run("launcher version mismatch", func(t *testing.T) {
		fixture := newFixture(t, func(manifest *release.Manifest) {
			manifest.Launcher.Version = "9.9.9"
		})
		server, client := startReleaseServer(t, fixture.dir)
		installDir, executable := installLayout(t, "old-launcher")
		config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
		config.TrustedKeys = trustedKeys(fixture)
		if _, err := Update(context.Background(), config); !errors.Is(err, ErrManifest) {
			t.Fatalf("Update() error = %v, want ErrManifest", err)
		}
	})
}

func TestUpdateRejectsIncompatibleReleases(t *testing.T) {
	cases := map[string]func(*release.Manifest){
		"protocol": func(manifest *release.Manifest) {
			manifest.Game.Protocol = 2
			manifest.Compatibility.Protocol = 2
		},
		"content schema": func(manifest *release.Manifest) {
			manifest.Game.ContentSchema = 2
			manifest.Compatibility.ContentSchema = 2
		},
		"min launcher": func(manifest *release.Manifest) {
			manifest.Compatibility.MinLauncher = "9.9.9"
		},
		"launcher minimum": func(manifest *release.Manifest) {
			manifest.Launcher.MinVersion = "9.9.9"
		},
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			fixture := newFixture(t, mutate)
			server, client := startReleaseServer(t, fixture.dir)
			installDir, executable := installLayout(t, "old-launcher")
			config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
			config.TrustedKeys = trustedKeys(fixture)
			if _, err := Update(context.Background(), config); !errors.Is(err, ErrIncompatible) {
				t.Fatalf("Update() error = %v, want ErrIncompatible", err)
			}
			if got := readFile(t, executable); got != "old-launcher" {
				t.Fatalf("launcher changed to %q", got)
			}
		})
	}
}

func TestUpdateInstallsBridgeReleaseForServerRequiredProtocol(t *testing.T) {
	fixture := newFixture(t, func(manifest *release.Manifest) {
		manifest.Game.Protocol = 2
		manifest.Compatibility.Protocol = 2
	})
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(fixture)
	config.RequiredProtocol = 2
	if _, err := Update(context.Background(), config); err != nil {
		t.Fatalf("bridge update error = %v", err)
	}
	if got := readFile(t, executable); got == "old-launcher" {
		t.Fatal("bridge update did not replace the launcher")
	}
}

func TestUpdateRejectsPlatformWithoutArtifact(t *testing.T) {
	fixture := newFixture(t, func(manifest *release.Manifest) {
		otherPlatform := "linux"
		if runtime.GOOS == "linux" {
			otherPlatform = "windows"
		}
		for index := range manifest.Artifacts {
			manifest.Artifacts[index].Platform = otherPlatform
		}
	})
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(fixture)
	if _, err := Update(context.Background(), config); !errors.Is(err, ErrIncompatible) {
		t.Fatalf("Update() error = %v, want ErrIncompatible", err)
	}
}

func TestUpdateInterruptedDownloadKeepsCurrentInstall(t *testing.T) {
	fixture := newFixture(t, nil)
	mux := http.NewServeMux()
	mux.HandleFunc("/"+fixture.launcherName, func(writer http.ResponseWriter, request *http.Request) {
		writer.Header().Set("Content-Length", strconv.Itoa(len(fixture.launcherBytes)))
		writer.WriteHeader(http.StatusOK)
		_, _ = writer.Write(fixture.launcherBytes[:10])
		if flusher, ok := writer.(http.Flusher); ok {
			flusher.Flush()
		}
		panic(http.ErrAbortHandler)
	})
	mux.Handle("/", http.FileServer(http.Dir(fixture.dir)))
	server := httptest.NewUnstartedServer(mux)
	server.StartTLS()
	t.Cleanup(server.Close)

	installDir, executable := installLayout(t, "old-launcher")
	var progress bytes.Buffer
	config := testConfig(t, server, server.Client(), installDir, executable, &progress)
	config.TrustedKeys = trustedKeys(fixture)

	_, err := Update(context.Background(), config)
	if !errors.Is(err, ErrDownload) {
		t.Fatalf("Update() error = %v, want ErrDownload\nprogress:\n%s", err, progress.String())
	}
	if got := readFile(t, executable); got != "old-launcher" {
		t.Fatalf("launcher changed to %q", got)
	}
	if _, err := os.Stat(statePath(installDir)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("install state exists after an interrupted update: %v", err)
	}
	stagingEntries, err := os.ReadDir(filepath.Join(installDir, updateDirName, "staging"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("read staging: %v", err)
	}
	if len(stagingEntries) != 0 {
		t.Fatalf("staging directory was not cleaned up: %v", stagingEntries)
	}
}

func TestRollbackRestoresPreviousBuild(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	var progress bytes.Buffer
	config := testConfig(t, server, client, installDir, executable, &progress)
	config.TrustedKeys = trustedKeys(fixture)
	if _, err := Update(context.Background(), config); err != nil {
		t.Fatalf("Update() error = %v", err)
	}

	progress.Reset()
	result, err := Rollback(config)
	if err != nil {
		t.Fatalf("Rollback() error = %v\nprogress:\n%s", err, progress.String())
	}
	if result.Version != "0.1.0" {
		t.Fatalf("rollback version = %q", result.Version)
	}
	if got := readFile(t, executable); got != "old-launcher" {
		t.Fatalf("rolled-back launcher = %q", got)
	}
	if !strings.Contains(progress.String(), "rollback: restored launcher 0.1.0") {
		t.Fatalf("progress = %q", progress.String())
	}
	state, err := loadState(installDir)
	if err != nil {
		t.Fatalf("load state: %v", err)
	}
	if state.Current == nil || state.Current.Version != "0.1.0" {
		t.Fatalf("current after rollback = %+v", state.Current)
	}
	if state.Previous == nil || state.Previous.Version != "0.2.0" {
		t.Fatalf("previous after rollback = %+v", state.Previous)
	}

	// The build that was replaced is retained, so a rollback can be undone.
	if _, err := Rollback(config); err != nil {
		t.Fatalf("second Rollback() error = %v", err)
	}
	if got := readFile(t, executable); got != string(fixture.launcherBytes) {
		t.Fatalf("roll-forward launcher = %q", got)
	}
}

func TestRollbackWithoutPreviousBuild(t *testing.T) {
	installDir, executable := installLayout(t, "old-launcher")
	config := Config{
		InstallDir:     installDir,
		Executable:     executable,
		CurrentVersion: "0.1.0",
	}
	if _, err := Rollback(config); !errors.Is(err, ErrNoPrevious) {
		t.Fatalf("Rollback() error = %v, want ErrNoPrevious", err)
	}
}

func TestRollbackRejectsTamperedRetainedBuild(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(fixture)
	if _, err := Update(context.Background(), config); err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	state, err := loadState(installDir)
	if err != nil {
		t.Fatalf("load state: %v", err)
	}
	backup := filepath.Join(installDir, state.Previous.Components[0].Backup)
	if err := os.WriteFile(backup, []byte("tampered-backup"), 0o755); err != nil {
		t.Fatalf("tamper backup: %v", err)
	}
	if _, err := Rollback(config); !errors.Is(err, ErrIntegrity) {
		t.Fatalf("Rollback() error = %v, want ErrIntegrity", err)
	}
	if got := readFile(t, executable); got != string(fixture.launcherBytes) {
		t.Fatalf("launcher changed to %q", got)
	}
}

func TestCheckDoesNotInstall(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	var progress bytes.Buffer
	config := testConfig(t, server, client, installDir, executable, &progress)
	config.TrustedKeys = trustedKeys(fixture)

	result, err := Check(context.Background(), config)
	if err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	if !result.Available || result.UpToDate {
		t.Fatalf("result = %+v", result)
	}
	if !strings.Contains(progress.String(), "update available: 0.1.0 -> 0.2.0") {
		t.Fatalf("progress = %q", progress.String())
	}
	if got := readFile(t, executable); got != "old-launcher" {
		t.Fatalf("check changed launcher to %q", got)
	}
	if _, err := os.Stat(statePath(installDir)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("check wrote install state: %v", err)
	}
}

func TestCheckReportsMissingClientWhenLauncherIsCurrent(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "current-launcher")
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(fixture)
	config.CurrentVersion = fixture.manifest.Launcher.Version
	config.WithClient = true

	result, err := Check(context.Background(), config)
	if err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	if !result.Available || result.UpToDate {
		t.Fatalf("current launcher skipped a missing client: %+v", result)
	}
	if result.ClientCurrent || result.ClientInstalled {
		t.Fatalf("missing client reported current/installed: %+v", result)
	}
}

func TestCheckReportsStaleClientWhenLauncherIsCurrent(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "current-launcher")
	stalePath := filepath.Join(installDir, fixture.clientName)
	if err := os.WriteFile(stalePath, []byte("stale-client"), 0o644); err != nil {
		t.Fatalf("write stale client: %v", err)
	}
	staleDigest, err := release.SHA256File(stalePath)
	if err != nil {
		t.Fatalf("hash stale client: %v", err)
	}
	state := State{
		Schema: StateSchema,
		Current: &Record{
			Version:     fixture.manifest.Version,
			InstalledAt: "2026-12-01T12:00:00Z",
			Directory:   "current",
			Components: []ComponentRecord{{
				Kind: "client", Name: fixture.clientName, Entry: fixture.clientName,
				SHA256: staleDigest, Size: int64(len("stale-client")),
			}},
		},
	}
	if err := writeState(installDir, state); err != nil {
		t.Fatalf("write state: %v", err)
	}
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(fixture)
	config.CurrentVersion = fixture.manifest.Launcher.Version
	config.WithClient = true

	result, err := Check(context.Background(), config)
	if err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	if !result.Available || result.UpToDate {
		t.Fatalf("current launcher skipped a stale client: %+v", result)
	}
	if result.ClientCurrent || !result.ClientInstalled {
		t.Fatalf("stale client report = %+v", result)
	}
}

func TestUpdateWithClientInstallsBothAndRollsBack(t *testing.T) {
	fixture := newFixture(t, nil)
	server, client := startReleaseServer(t, fixture.dir)
	installDir, executable := installLayout(t, "old-launcher")
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(fixture)
	config.WithClient = true

	result, err := Update(context.Background(), config)
	if err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	clientPath := filepath.Join(installDir, fixture.clientName)
	if result.ClientPath != clientPath {
		t.Fatalf("client path = %q, want %q", result.ClientPath, clientPath)
	}
	if got := readFile(t, clientPath); got != string(fixture.clientBytes) {
		t.Fatalf("installed client = %q", got)
	}
	if _, err := Rollback(config); err != nil {
		t.Fatalf("Rollback() error = %v", err)
	}
	if got := readFile(t, executable); got != "old-launcher" {
		t.Fatalf("rolled-back launcher = %q", got)
	}
}

func TestCompareVersions(t *testing.T) {
	cases := []struct {
		left  string
		right string
		want  int
	}{
		{"0.1.0", "0.2.0", -1},
		{"0.2.0", "0.2.0", 0},
		{"1.0.0", "0.9.9", 1},
		{"0.2.0-rc.1", "0.2.0", -1},
		{"0.2.0-rc.2", "0.2.0-rc.1", 1},
		{"0.2.0-rc.1", "0.2.0-rc.1", 0},
	}
	for _, test := range cases {
		got, err := compareVersions(test.left, test.right)
		if err != nil {
			t.Fatalf("compareVersions(%q, %q) error = %v", test.left, test.right, err)
		}
		if got != test.want {
			t.Fatalf("compareVersions(%q, %q) = %d, want %d", test.left, test.right, got, test.want)
		}
	}
	for _, invalid := range []string{"", "1.2", "1.2.x", "v"} {
		if _, err := parseVersion(invalid); err == nil {
			t.Fatalf("parseVersion(%q) accepted invalid input", invalid)
		}
	}
}

func TestReleaseURLMustUseHTTPS(t *testing.T) {
	if _, err := parseBaseURL("http://example.com/releases"); err == nil {
		t.Fatal("plain http non-loopback release URL was accepted")
	}
	for _, allowed := range []string{"https://example.com/releases", "http://127.0.0.1:8080", "http://localhost:8080"} {
		if _, err := parseBaseURL(allowed); err != nil {
			t.Fatalf("parseBaseURL(%q) error = %v", allowed, err)
		}
	}
	if _, err := parseBaseURL("https://example.com/releases?token=1"); err == nil {
		t.Fatal("release URL with a query was accepted")
	}
}

func TestSwapHelperScriptReplacesAndRestarts(t *testing.T) {
	for _, want := range []string{"Get-Process", "Get-FileHash", "Move-Item", "Start-Process", "SHA256"} {
		if !strings.Contains(swapHelperScript, want) {
			t.Fatalf("swap helper is missing %q", want)
		}
	}
}

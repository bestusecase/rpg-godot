package update

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

func rememberConfig(t *testing.T, f *fixture, installDir, executable string) Config {
	t.Helper()
	config := stateConfig(t, f, installDir, executable)
	config.RememberEndpoints = true
	return config
}

func TestVerifiedEndpointsAreCachedInTheInstallRoot(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := rememberConfig(t, f, installDir, executable)

	if _, err := Check(context.Background(), config); err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	cached, err := LoadCached(config)
	if err != nil {
		t.Fatalf("LoadCached() error = %v", err)
	}
	if cached.Endpoints != f.manifest.Endpoints || cached.Tag != "v0.2.0" {
		t.Fatalf("cached = %+v", cached)
	}
	if _, err := os.Stat(filepath.Join(installDir, updateDirName, verifiedDirName)); err != nil {
		t.Fatalf("the verified manifest is not in the install root: %v", err)
	}
}

func TestCheckWithoutRememberEndpointsLeavesTheInstallRootAlone(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := stateConfig(t, f, installDir, executable)
	if _, err := Check(context.Background(), config); err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	if _, err := LoadCached(config); err == nil {
		t.Fatal("a cache was written without being asked to")
	}
	if _, err := os.Stat(filepath.Join(installDir, updateDirName)); !os.IsNotExist(err) {
		t.Fatalf("check touched the install root: %v", err)
	}
}

func TestCachedEndpointsAreReverifiedAndTamperingIsRejected(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := rememberConfig(t, f, installDir, executable)
	if _, err := Check(context.Background(), config); err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	manifestPath := filepath.Join(installDir, updateDirName, verifiedDirName, release.ManifestFileName)
	raw, err := os.ReadFile(manifestPath)
	if err != nil {
		t.Fatal(err)
	}
	tampered := bytes.Replace(raw, []byte("wss://game.ravine.fun"), []byte("wss://evil.example.test"), 1)
	if bytes.Equal(raw, tampered) {
		t.Fatal("test fixture did not contain the game endpoint")
	}
	if err := os.WriteFile(manifestPath, tampered, 0o644); err != nil {
		t.Fatal(err)
	}
	if cached, err := LoadCached(config); err == nil {
		t.Fatalf("a tampered cache was trusted: %+v", cached)
	}
}

func TestCachedEndpointsFromAnUntrustedKeyAreRejected(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := rememberConfig(t, f, installDir, executable)
	if _, err := Check(context.Background(), config); err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	other := newFixture(t, nil) // a different signing key
	config.TrustedKeys = trustedKeys(other)
	if _, err := LoadCached(config); err == nil {
		t.Fatal("endpoints signed by a key that is no longer trusted were accepted")
	}
}

func TestNothingIsCachedForARejectedRelease(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := rememberConfig(t, f, installDir, executable)
	config.CurrentVersion = "9.9.9" // the feed is older than the installed launcher
	if _, err := Check(context.Background(), config); err == nil {
		t.Fatal("an older release was accepted")
	}
	if _, err := LoadCached(config); err == nil {
		t.Fatal("endpoints from a rejected release were cached")
	}

	f = newFixture(t, nil)
	config = rememberConfig(t, f, installDir, executable)
	config.TrustedKeys = trustedKeys(newFixture(t, nil)) // signature does not verify
	if _, err := Check(context.Background(), config); err == nil {
		t.Fatal("an unverified manifest was accepted")
	}
	if _, err := LoadCached(config); err == nil {
		t.Fatal("endpoints from an unverified manifest were cached")
	}
}

func TestCachedClientIsVerifiedAgainstTheRecordedHash(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := rememberConfig(t, f, installDir, executable)
	if _, err := Update(context.Background(), config); err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	cached, err := LoadCached(config)
	if err != nil {
		t.Fatalf("LoadCached() error = %v", err)
	}
	clientPath := filepath.Join(installDir, f.clientName)
	if !cached.ClientVerified || cached.ClientPath != clientPath {
		t.Fatalf("cached = %+v", cached)
	}

	if err := os.WriteFile(clientPath, []byte("corrupted"), 0o755); err != nil {
		t.Fatal(err)
	}
	cached, err = LoadCached(config)
	if err != nil {
		t.Fatalf("LoadCached() error = %v", err)
	}
	if cached.ClientVerified {
		t.Fatal("a modified client was reported as verified")
	}
}

package app

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

type cliUpdateRelease struct {
	dir           string
	launcherName  string
	launcherBytes []byte
	publicKey     string
}

func writeCLIUpdateRelease(t *testing.T) cliUpdateRelease {
	t.Helper()
	directory := t.TempDir()
	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	launcherName := "RpgGodotLauncher-" + runtime.GOOS + "-" + runtime.GOARCH + suffix
	launcherBytes := []byte("cli-updated-launcher-" + strings.Repeat("u", 32))
	if err := os.WriteFile(filepath.Join(directory, launcherName), launcherBytes, 0o644); err != nil {
		t.Fatalf("write launcher: %v", err)
	}
	digest, err := release.SHA256File(filepath.Join(directory, launcherName))
	if err != nil {
		t.Fatalf("hash launcher: %v", err)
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
		Artifacts: []release.Artifact{{
			Name: launcherName, Kind: "launcher", Platform: runtime.GOOS, Arch: runtime.GOARCH,
			Size: int64(len(launcherBytes)), SHA256: digest,
		}},
		Signatures: []release.SignatureRef{{
			File: release.SignatureFileName, Algorithm: release.SignatureAlgorithm, KeyID: "cli-test-key",
		}},
		SignatureFile: release.SignatureFileName,
	}
	manifestBytes, err := release.EncodeManifest(manifest)
	if err != nil {
		t.Fatalf("encode manifest: %v", err)
	}
	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	_, signatureBytes, err := release.Sign(manifestBytes, privateKey, "cli-test-key")
	if err != nil {
		t.Fatalf("sign manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(directory, release.ManifestFileName), manifestBytes, 0o644); err != nil {
		t.Fatalf("write manifest: %v", err)
	}
	if err := os.WriteFile(filepath.Join(directory, release.SignatureFileName), signatureBytes, 0o644); err != nil {
		t.Fatalf("write signature: %v", err)
	}
	return cliUpdateRelease{
		dir:           directory,
		launcherName:  launcherName,
		launcherBytes: launcherBytes,
		publicKey:     release.PublicKeyBase64(publicKey),
	}
}

func startCLIReleaseServer(t *testing.T, directory string) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.FileServer(http.Dir(directory)))
	t.Cleanup(server.Close)
	return server
}

func cliInstallLayout(t *testing.T) (string, string) {
	t.Helper()
	installDir := t.TempDir()
	executable := filepath.Join(installDir, "player-launcher")
	if err := os.WriteFile(executable, []byte("cli-old-launcher"), 0o755); err != nil {
		t.Fatalf("write current launcher: %v", err)
	}
	return installDir, executable
}

func readFile(t *testing.T, path string) string {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(raw)
}

func TestUpdateCommandInstallsAndRollsBack(t *testing.T) {
	fixture := writeCLIUpdateRelease(t)
	server := startCLIReleaseServer(t, fixture.dir)
	installDir, executable := cliInstallLayout(t)

	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"update",
		"--release-url", server.URL,
		"--install-dir", installDir,
		"--launcher-path", executable,
		"--public-key", fixture.publicKey,
	}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("update exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	for _, want := range []string{"verifying release signature", "downloading", "installed launcher 0.2.0"} {
		if !strings.Contains(stdout.String(), want) {
			t.Fatalf("update output is missing %q:\n%s", want, stdout.String())
		}
	}
	if got := readFile(t, executable); got != string(fixture.launcherBytes) {
		t.Fatalf("installed launcher = %q", got)
	}

	stdout.Reset()
	stderr.Reset()
	code = Main([]string{
		"rollback",
		"--install-dir", installDir,
		"--launcher-path", executable,
		"--public-key", fixture.publicKey,
	}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("rollback exit = %d\nstdout:\n%s\nstderr:\n%s", code, stdout.String(), stderr.String())
	}
	if !strings.Contains(stdout.String(), "rollback: restored launcher "+Version) {
		t.Fatalf("rollback output = %q", stdout.String())
	}
	if got := readFile(t, executable); got != "cli-old-launcher" {
		t.Fatalf("rolled-back launcher = %q", got)
	}
}

func TestUpdateCheckDoesNotTouchTheLauncher(t *testing.T) {
	fixture := writeCLIUpdateRelease(t)
	server := startCLIReleaseServer(t, fixture.dir)
	installDir, executable := cliInstallLayout(t)

	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"update", "--check",
		"--release-url", server.URL,
		"--install-dir", installDir,
		"--launcher-path", executable,
		"--public-key", fixture.publicKey,
	}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), "update available: "+Version+" -> 0.2.0") {
		t.Fatalf("output = %q", stdout.String())
	}
	if got := readFile(t, executable); got != "cli-old-launcher" {
		t.Fatalf("check changed launcher to %q", got)
	}
}

func TestUpdateCommandRejectsTamperedArtifact(t *testing.T) {
	fixture := writeCLIUpdateRelease(t)
	if err := os.WriteFile(filepath.Join(fixture.dir, fixture.launcherName), []byte("tampered"), 0o644); err != nil {
		t.Fatalf("tamper artifact: %v", err)
	}
	server := startCLIReleaseServer(t, fixture.dir)
	installDir, executable := cliInstallLayout(t)

	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"update",
		"--release-url", server.URL,
		"--install-dir", installDir,
		"--launcher-path", executable,
		"--public-key", fixture.publicKey,
	}, &stdout, &stderr)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr.String(), "artifact integrity check failed") {
		t.Fatalf("stderr = %q", stderr.String())
	}
	if got := readFile(t, executable); got != "cli-old-launcher" {
		t.Fatalf("tampered update changed launcher to %q", got)
	}
}

func TestRollbackCommandWithoutPreviousBuild(t *testing.T) {
	installDir, executable := cliInstallLayout(t)
	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"rollback", "--install-dir", installDir, "--launcher-path", executable,
	}, &stdout, &stderr)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr.String(), "no previous installation") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestUpdateAndRollbackUsage(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := Main([]string{"update", "--not-a-flag"}, &stdout, &stderr); code != ExitUsage {
		t.Fatalf("update unknown flag exit = %d, want %d", code, ExitUsage)
	}
	stdout.Reset()
	stderr.Reset()
	if code := Main([]string{"rollback", "unexpected"}, &stdout, &stderr); code != ExitUsage {
		t.Fatalf("rollback positional exit = %d, want %d", code, ExitUsage)
	}
}

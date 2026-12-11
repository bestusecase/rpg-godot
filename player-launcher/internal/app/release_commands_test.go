package app

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

func writeCLIRelease(t *testing.T) (dir, manifestPath, signaturePath, publicKeyBase64 string) {
	t.Helper()
	dir = t.TempDir()
	artifactName := "RpgGodot-linux-x86_64"
	content := []byte("fake linux client")
	if err := os.WriteFile(filepath.Join(dir, artifactName), content, 0o644); err != nil {
		t.Fatalf("write artifact: %v", err)
	}
	digest, err := release.SHA256File(filepath.Join(dir, artifactName))
	if err != nil {
		t.Fatalf("hash artifact: %v", err)
	}

	manifest := release.Manifest{
		Schema:     release.ManifestSchema,
		Tag:        "v0.3.0",
		Version:    "0.3.0",
		ReleasedAt: "2026-12-01T12:00:00Z",
		Game: release.GameInfo{
			Build: "0.3.0", Protocol: 1, ContentVersion: "1.8.0", ContentSchema: 1,
		},
		Launcher: release.LauncherInfo{Version: "0.3.0", MinVersion: "0.3.0"},
		Compatibility: release.Compatibility{
			MinLauncher: "0.3.0", Protocol: 1, ContentSchema: 1,
		},
		Endpoints: release.Endpoints{
			Portal: "https://portal.ravine.fun", Game: "wss://game.ravine.fun",
		},
		Artifacts: []release.Artifact{{
			Name: artifactName, Kind: "client", Platform: "linux", Arch: "amd64",
			Size: int64(len(content)), SHA256: digest,
		}},
		Signatures: []release.SignatureRef{{
			File:      release.SignatureFileName,
			Algorithm: release.SignatureAlgorithm,
			KeyID:     "test-key",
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
	_, signatureBytes, err := release.Sign(manifestBytes, privateKey, "test-key")
	if err != nil {
		t.Fatalf("sign: %v", err)
	}
	manifestPath = filepath.Join(dir, release.ManifestFileName)
	signaturePath = filepath.Join(dir, release.SignatureFileName)
	if err := os.WriteFile(manifestPath, manifestBytes, 0o644); err != nil {
		t.Fatalf("write manifest: %v", err)
	}
	if err := os.WriteFile(signaturePath, signatureBytes, 0o644); err != nil {
		t.Fatalf("write signature: %v", err)
	}
	return dir, manifestPath, signaturePath, release.PublicKeyBase64(publicKey)
}

func TestReleaseVerifyCommand(t *testing.T) {
	dir, manifestPath, signaturePath, publicKey := writeCLIRelease(t)

	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"release", "verify",
		"--manifest", manifestPath,
		"--signature", signaturePath,
		"--artifact-dir", dir,
		"--public-key", publicKey,
	}, &stdout, &stderr)
	if code != ExitOK {
		t.Fatalf("exit = %d, stderr = %s", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), "release verify: OK tag=v0.3.0") {
		t.Fatalf("stdout = %q", stdout.String())
	}
	if strings.Contains(stdout.String(), "PRIVATE") {
		t.Fatalf("output leaked key material: %q", stdout.String())
	}
}

func TestReleaseVerifyCommandRejectsTamperedArtifact(t *testing.T) {
	dir, manifestPath, signaturePath, publicKey := writeCLIRelease(t)
	if err := os.WriteFile(filepath.Join(dir, "RpgGodot-linux-x86_64"), []byte("tampered-content!"), 0o644); err != nil {
		t.Fatalf("tamper: %v", err)
	}

	var stdout, stderr bytes.Buffer
	code := Main([]string{
		"release", "verify",
		"--manifest", manifestPath,
		"--signature", signaturePath,
		"--artifact-dir", dir,
		"--public-key", publicKey,
	}, &stdout, &stderr)
	if code != ExitError {
		t.Fatalf("exit = %d, want %d", code, ExitError)
	}
	if !strings.Contains(stderr.String(), "SHA-256") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestReleaseVerifyCommandRequiresManifest(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := Main([]string{"release", "verify"}, &stdout, &stderr)
	if code != ExitUsage {
		t.Fatalf("exit = %d, want %d", code, ExitUsage)
	}
}

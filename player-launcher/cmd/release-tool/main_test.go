package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

func TestReleaseToolSignAndVerify(t *testing.T) {
	dir := t.TempDir()
	artifact := filepath.Join(dir, "RpgGodot-linux-x86_64")
	if err := os.WriteFile(artifact, []byte("artifact-bytes"), 0o644); err != nil {
		t.Fatalf("write artifact: %v", err)
	}

	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	pkcs8, err := x509.MarshalPKCS8PrivateKey(privateKey)
	if err != nil {
		t.Fatalf("marshal key: %v", err)
	}
	keyFile := filepath.Join(dir, "key.pem")
	if err := os.WriteFile(keyFile, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pkcs8}), 0o600); err != nil {
		t.Fatalf("write key: %v", err)
	}

	out := filepath.Join(dir, "out")
	var stdout bytes.Buffer
	if err := run([]string{
		"sign",
		"--tag", "v0.5.0",
		"--version", "0.5.0",
		"--game-build", "0.5.0",
		"--protocol", "1",
		"--content-version", "1.8.0",
		"--content-schema", "1",
		"--launcher-version", "0.5.0",
		"--min-launcher", "0.5.0",
		"--artifact", "RpgGodot-linux-x86_64,client,linux,amd64," + artifact,
		"--out", out,
		"--key-file", keyFile,
		"--key-id", "test-key",
	}, &stdout, &bytes.Buffer{}); err != nil {
		t.Fatalf("sign: %v", err)
	}
	if strings.Contains(stdout.String(), "PRIVATE") {
		t.Fatalf("sign output leaked key material: %q", stdout.String())
	}
	if _, err := os.Stat(filepath.Join(out, release.ManifestFileName)); err != nil {
		t.Fatalf("manifest missing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(out, release.SignatureFileName)); err != nil {
		t.Fatalf("signature missing: %v", err)
	}

	stdout.Reset()
	if err := run([]string{
		"verify",
		"--manifest", filepath.Join(out, release.ManifestFileName),
		"--signature", filepath.Join(out, release.SignatureFileName),
		"--artifact-dir", dir,
		"--public-key", release.PublicKeyBase64(publicKey),
	}, &stdout, &bytes.Buffer{}); err != nil {
		t.Fatalf("verify: %v", err)
	}
	if !strings.Contains(stdout.String(), "verified v0.5.0") {
		t.Fatalf("verify output = %q", stdout.String())
	}

	if err := os.WriteFile(artifact, []byte("tampered-bytes"), 0o644); err != nil {
		t.Fatalf("tamper artifact: %v", err)
	}
	if err := run([]string{
		"verify",
		"--manifest", filepath.Join(out, release.ManifestFileName),
		"--signature", filepath.Join(out, release.SignatureFileName),
		"--artifact-dir", dir,
		"--public-key", release.PublicKeyBase64(publicKey),
	}, &bytes.Buffer{}, &bytes.Buffer{}); err == nil {
		t.Fatal("tampered artifact passed CLI verification")
	}
}

func TestReleaseToolRefusesMissingSigningKey(t *testing.T) {
	t.Setenv(signingKeyEnv, "")
	err := run([]string{
		"sign",
		"--tag", "v0.1.0",
		"--version", "0.1.0",
		"--game-build", "0.1.0",
		"--protocol", "1",
		"--content-schema", "1",
		"--launcher-version", "0.1.0",
		"--artifact", "x,client,linux,amd64,missing",
		"--out", t.TempDir(),
		"--key-id", "test",
	}, &bytes.Buffer{}, &bytes.Buffer{})
	if err == nil || !strings.Contains(err.Error(), signingKeyEnv) {
		t.Fatalf("error = %v, want a clear missing %s message", err, signingKeyEnv)
	}
}

func TestReleaseToolRejectsWrongProjectionKey(t *testing.T) {
	_, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	t.Setenv(signingKeyEnv, release.PublicKeyBase64(privateKey.Public().(ed25519.PublicKey)))
	if err := run([]string{"check-key"}, &bytes.Buffer{}, &bytes.Buffer{}); err == nil {
		t.Fatal("check-key accepted a key that is not in the embedded trust store")
	}
}

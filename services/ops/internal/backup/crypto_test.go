package backup

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"os"
	"path/filepath"
	"testing"
)

func TestLoadKeyFormats(t *testing.T) {
	material := []byte(" 1234567890abcdef1234567890abcd ")
	if len(material) != 32 {
		t.Fatalf("test material length = %d", len(material))
	}
	want, err := keyFromMaterial(material)
	if err != nil {
		t.Fatal(err)
	}

	dir := t.TempDir()
	rawPath := filepath.Join(dir, "raw.key")
	if err := os.WriteFile(rawPath, material, 0o600); err != nil {
		t.Fatal(err)
	}
	fromFile, err := LoadKey(rawPath, "", nil)
	if err != nil {
		t.Fatalf("raw key file: %v", err)
	}
	if fromFile.KeyID() != want.KeyID() {
		t.Fatalf("raw key id = %s, want %s", fromFile.KeyID(), want.KeyID())
	}

	withNewline := filepath.Join(dir, "newline.key")
	if err := os.WriteFile(withNewline, append(append([]byte(nil), material...), '\n'), 0o600); err != nil {
		t.Fatal(err)
	}
	fromNewline, err := LoadKey(withNewline, "", nil)
	if err != nil {
		t.Fatalf("raw key with newline: %v", err)
	}
	if fromNewline.KeyID() != want.KeyID() {
		t.Fatalf("newline key id = %s, want %s", fromNewline.KeyID(), want.KeyID())
	}

	hexPath := filepath.Join(dir, "hex.key")
	if err := os.WriteFile(hexPath, []byte(hex.EncodeToString(material)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	fromHex, err := LoadKey(hexPath, "", nil)
	if err != nil {
		t.Fatalf("hex key: %v", err)
	}
	if fromHex.KeyID() != want.KeyID() {
		t.Fatalf("hex key id = %s, want %s", fromHex.KeyID(), want.KeyID())
	}

	encoded := base64.StdEncoding.EncodeToString(material)
	fromBase64, err := parseKey(encoded)
	if err != nil {
		t.Fatalf("base64 key: %v", err)
	}
	if fromBase64.KeyID() != want.KeyID() {
		t.Fatalf("base64 key id = %s, want %s", fromBase64.KeyID(), want.KeyID())
	}
	if got := fromBase64.String(); bytes.Contains([]byte(got), material) {
		t.Fatalf("key string leaked material: %q", got)
	}
}

func TestLoadKeyRejectsBadLength(t *testing.T) {
	if _, err := parseKey("short"); err == nil {
		t.Fatal("short key accepted")
	}
}

func TestLoadKeyEnvFileOverridesConfiguredPath(t *testing.T) {
	dir := t.TempDir()
	configured := filepath.Join(dir, "configured.key")
	override := filepath.Join(dir, "override.key")
	configuredValue := generateTestKey(t)
	overrideValue := generateTestKey(t)
	if err := os.WriteFile(configured, []byte(configuredValue), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(override, []byte(overrideValue), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv(DefaultKeyEnv, "")
	t.Setenv(KeyFileEnv, override)
	key, err := LoadKey(configured, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	want, err := parseKey(overrideValue)
	if err != nil {
		t.Fatal(err)
	}
	if key.KeyID() != want.KeyID() {
		t.Fatal("environment key file did not override the configured path")
	}
}

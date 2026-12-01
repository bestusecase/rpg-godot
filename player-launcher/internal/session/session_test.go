package session

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestSaveLoadRoundTripIsPrivateAndContainsNoPassword(t *testing.T) {
	path := filepath.Join(t.TempDir(), "private", "session.json")
	value := Session{
		Version:   Version,
		AuthURL:   "https://auth.example.com",
		Token:     "opaque-session-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
		AccountID: 42,
		Email:     "player@example.com",
	}
	if err := Save(path, value); err != nil {
		t.Fatalf("Save() error = %v", err)
	}

	loaded, err := Load(path)
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if loaded != value {
		t.Fatalf("loaded = %+v, want %+v", loaded, value)
	}
	if loaded.Expired(time.Now()) {
		t.Fatal("fresh session reported expired")
	}
	if !loaded.Expired(time.Unix(value.ExpiresAt, 0)) {
		t.Fatal("session should be expired exactly at its expiry")
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read session file: %v", err)
	}
	if strings.Contains(strings.ToLower(string(raw)), "password") {
		t.Fatalf("session file mentions a password: %s", raw)
	}
	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("session file is not JSON: %v", err)
	}
	if decoded["token"] != value.Token {
		t.Fatalf("session file token = %v", decoded["token"])
	}

	if runtime.GOOS != "windows" {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatalf("stat session file: %v", err)
		}
		if got := info.Mode().Perm(); got != 0o600 {
			t.Fatalf("session file mode = %04o, want 0600", got)
		}
		dirInfo, err := os.Stat(filepath.Dir(path))
		if err != nil {
			t.Fatalf("stat session directory: %v", err)
		}
		if got := dirInfo.Mode().Perm(); got != 0o700 {
			t.Fatalf("session directory mode = %04o, want 0700", got)
		}
	}
}

func TestLoadReportsMissingAndMalformedFiles(t *testing.T) {
	dir := t.TempDir()
	if _, err := Load(filepath.Join(dir, "missing.json")); !errors.Is(err, ErrNoSession) {
		t.Fatalf("Load(missing) error = %v, want ErrNoSession", err)
	}

	malformed := filepath.Join(dir, "malformed.json")
	if err := os.WriteFile(malformed, []byte("{not json"), 0o600); err != nil {
		t.Fatalf("write malformed session: %v", err)
	}
	if _, err := Load(malformed); !errors.Is(err, ErrInvalidSessionFile) {
		t.Fatalf("Load(malformed) error = %v, want ErrInvalidSessionFile", err)
	}

	missingToken := filepath.Join(dir, "missing-token.json")
	if err := os.WriteFile(missingToken, []byte(`{"version":1,"auth_url":"https://auth.example.com","expires_at":1}`), 0o600); err != nil {
		t.Fatalf("write tokenless session: %v", err)
	}
	if _, err := Load(missingToken); !errors.Is(err, ErrInvalidSessionFile) {
		t.Fatalf("Load(tokenless) error = %v, want ErrInvalidSessionFile", err)
	}
}

func TestRemoveIsIdempotent(t *testing.T) {
	path := filepath.Join(t.TempDir(), "session.json")
	if err := Remove(path); err != nil {
		t.Fatalf("Remove(missing) error = %v", err)
	}
	if err := Save(path, Session{
		Version:   Version,
		AuthURL:   "http://127.0.0.1:8091",
		Token:     "token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}); err != nil {
		t.Fatalf("Save() error = %v", err)
	}
	if err := Remove(path); err != nil {
		t.Fatalf("Remove() error = %v", err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("session file still exists: %v", err)
	}
}

func TestDefaultPathHonorsTheEnvironmentOverride(t *testing.T) {
	override := filepath.Join(t.TempDir(), "override.json")
	t.Setenv(FileEnv, override)
	got, err := DefaultPath()
	if err != nil {
		t.Fatalf("DefaultPath() error = %v", err)
	}
	if got != override {
		t.Fatalf("DefaultPath() = %q, want %q", got, override)
	}

	t.Setenv(FileEnv, "")
	got, err = DefaultPath()
	if err != nil {
		t.Fatalf("DefaultPath() without override error = %v", err)
	}
	if got == "" || !strings.Contains(got, "rpg-godot") {
		t.Fatalf("DefaultPath() = %q, want a per-user rpg-godot path", got)
	}
}
